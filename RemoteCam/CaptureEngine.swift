//
//  CaptureEngine.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union. All rights reserved.
//

import Atomics
import UIKit
import AVFoundation
import CoreImage

/// Classifies capture-session runtime errors by recency. One error is
/// transient (media services reset — resume and move on); a repeat inside the
/// window is the graph saying the current device cannot run, ever — the
/// signal to mark it failed instead of retrying into a start-fail loop.
/// Pure so the rule is unit-testable without capture hardware.
enum CaptureErrorStrikes {
    static let window: TimeInterval = 3

    static func record(_ strikes: [TimeInterval], now: TimeInterval)
        -> (strikes: [TimeInterval], deterministic: Bool) {
        let recent = strikes.filter { now - $0 < window } + [now]
        return (recent, recent.count >= 2)
    }
}

/// Owns the `AVCaptureSession` and every still-photo / configuration concern for
/// the camera device: device selection, zoom, lens switching, torch, flash,
/// video/photo quality, aspect ratio and photo capture. It knows nothing about
/// views, layers or the actor system — the `CameraRig` wires the recording
/// pipeline and frame streaming around it and forwards captured photos to the
/// session actor via the `onPicture` callback.
final class CaptureEngine: NSObject, AVCapturePhotoCaptureDelegate {

    /// The single owner of all session/device configuration and engine control
    /// state. Synchronous accessors hop here re-entrantly (`syncOnSessionQueue`);
    /// async commands hop via continuations; nothing on this queue ever `.sync`s
    /// back out, so no cycle can form.
    let sessionQueue = DispatchQueue(label: "camera session queue", attributes: [], target: nil)

    private static let sessionQueueKey = DispatchSpecificKey<Void>()

    override init() {
        super.init()
        sessionQueue.setSpecific(key: Self.sessionQueueKey, value: ())
        observeDeviceConnections()
    }

    deinit {
        deviceConnectionObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Runs `body` on the session queue, inline when already there — so
    /// callbacks fired from inside the queue (e.g. `onStatusChanged`) can
    /// safely read state without deadlocking on a nested `.sync`.
    private func syncOnSessionQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.sessionQueueKey) != nil {
            return body()
        }
        return sessionQueue.sync(execute: body)
    }

    /// Non-blocking hop for the async command surface.
    private func onSessionQueue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            sessionQueue.async { continuation.resume(returning: body()) }
        }
    }

    private func onSessionQueueThrowing<T>(_ body: @escaping () throws -> T) async throws -> T {
        let result: Result<T, Error> = await withCheckedContinuation { continuation in
            sessionQueue.async { continuation.resume(returning: Result { try body() }) }
        }
        return try result.get()
    }

    let captureSession: AVCaptureSession = AVCaptureSession()

    /// Whether the session is supposed to be running (between setup and
    /// stopSession) — the reference for runtime-error recovery, per Apple's
    /// AVCam resume pattern. sessionQueue-confined.
    private var isExpectedToRun = false

    let audioDataOutput = AVCaptureAudioDataOutput()

    let videoDataOutput = AVCaptureVideoDataOutput()
    /// Second output, scaled to the preview size by the camera itself (iOS 16,
    /// WWDC22 110429), so the preview never touches a full-size frame. While
    /// not attached (`reconcilePreviewOutputLocked`), the preview reads
    /// `videoDataOutput` as before.
    let previewDataOutput = AVCaptureVideoDataOutput()
    let previewOutputQueue = DispatchQueue(
        label: "camera preview output queue", attributes: [], target: nil)
    private let previewOutputAttached = ManagedAtomic(false)
    var isPreviewOutputAttached: Bool { previewOutputAttached.load(ordering: .acquiring) }
    var previewLongEdge = Int(StreamingConfig.default.maxLongEdge)
    /// Delivery queue for BOTH the video and audio sample-buffer delegates —
    /// one queue so `processFrame` is naturally serialized — and the home of
    /// all recording state in `RecordingPipeline`.
    let dataOutputQueue = DispatchQueue(
        label: "camera data output queue", attributes: [], target: nil)
    let photoOutput = AVCapturePhotoOutput()
    let cameraSettings = AVCapturePhotoSettings()
    var videoConnection: AVCaptureConnection?
    var audioConnection: AVCaptureConnection?
    var videoDeviceInput: AVCaptureDeviceInput!

    /// The active camera position, mirrored for the frame streamer's per-frame
    /// reads (everything else about the device is sessionQueue-confined).
    let currentPositionShared = ManagedAtomic(AVCaptureDevice.Position.back)

    /// Orientation the engine last applied to the output/photo connections.
    /// The `CameraRig` keeps its own `orientation` for the preview and
    /// passes it in via `rotateOutputs`.
    var orientation: UIInterfaceOrientation = UIInterfaceOrientation.portrait
    var currentVideoResolution: VideoResolution = .hd1080p
    var currentVideoFrameRate: VideoFrameRate = .fps30
    var currentPhotoFormat: PhotoFormat = .jpeg
    var currentHDRMode: HDRMode = .off
    /// What the session is configured FOR — mirrors the rig's
    /// `currentCameraMode` (the rig's setter forwards every change here).
    /// Photo runs the session on the full-sensor `.photo` preset; Video and
    /// Shorts run the selected video format. sessionQueue-confined.
    private var captureMode: RecordingMode = .Photo

    /// Whether this platform's cameras take the `.photo` preset. Mac cameras
    /// do not — their photo ceiling IS the video format's, and the preset
    /// throws an uncatchable NSInvalidArgumentException there (pinned by
    /// CaptureIntegrationTests on Catalyst) — so Mac photo mode keeps the
    /// video format and `maxPhotoDimensions` carries the full quality.
    #if targetEnvironment(macCatalyst)
    private static let photoPresetSupported = false
    #else
    private static let photoPresetSupported = true
    #endif

    // MARK: - Zoom and Lens Properties
    private var currentZoomFactor: CGFloat = 1.0
    private var currentLensType: CameraLensType = .wideAngle
    private var availableLensTypes: [CameraLensType] = []
    private var zoomStops: [CGFloat] = [1.0]

    // MARK: - Camera Capabilities
    private var frontCameraInfo: RemoteCmd.CameraInfo?
    private var backCameraInfo: RemoteCmd.CameraInfo?

    // MARK: - Aspect Ratio
    var currentAspectRatio: AspectRatio = .sixteenNine

    // MARK: - Callbacks to the view controller
    /// Forwards a finished photo capture. `(data, nil)` on success, `(nil, error)`
    /// on failure. The VC relays this to the session actor exactly as before.
    var onPicture: ((Data?, Error?) -> Void)?
    /// Fired whenever camera status (resolution/frame rate/format/HDR) changes so
    /// the VC can refresh its status overlay.
    var onStatusChanged: (() -> Void)?
    /// The capture device was swapped underneath the running outputs — a flip, a
    /// device pick, or a lens switch. The scene cuts completely, but the preview
    /// encoder is not recreated unless the *scaled* dimensions happen to change
    /// (they don't on a flip: both cameras land on the same long edge), so it
    /// would otherwise encode a delta frame across the cut. Fires on `sessionQueue`.
    var onDeviceSwapped: (() -> Void)?
    /// The system interrupted the capture session (lock, backgrounding, phone
    /// call, camera claimed by another app) — capture has factually stopped.
    /// The rig uses this to finalize + save any rolling recording. Fires on
    /// the notification's delivery thread.
    var onSessionInterrupted: (() -> Void)?

    // MARK: - Setup

    /// Configures the capture session on `sessionQueue` and starts it, then
    /// calls `completion` on main with whether a camera device was available
    /// (the caller skips preview publishing when it wasn't). Runs off the main
    /// thread, so the caller's busy spinner can actually render during setup.
    func setupCamera(sampleBufferDelegate: AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate,
                     completion: @escaping (Bool) -> Void) {
        sessionQueue.async {
            let hasCamera = self.setupCameraLocked(sampleBufferDelegate: sampleBufferDelegate)
            DispatchQueue.main.async {
                completion(hasCamera)
            }
        }
    }

    private func setupCameraLocked(sampleBufferDelegate: AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate) -> Bool {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        self.cameraSettings.isHighResolutionPhotoEnabled = true
        self.videoDataOutput.setSampleBufferDelegate(sampleBufferDelegate, queue: self.dataOutputQueue)
        self.videoDataOutput.alwaysDiscardsLateVideoFrames = true
        self.previewDataOutput.setSampleBufferDelegate(sampleBufferDelegate, queue: self.previewOutputQueue)
        self.previewDataOutput.automaticallyConfiguresOutputBufferDimensions = false
        self.previewDataOutput.alwaysDiscardsLateVideoFrames = true
        clearPreviewOutputSizeLocked()
        if self.captureSession.isRunning {
            self.captureSession.stopRunning()
        }
        self.captureSession.beginConfiguration()
        self.captureSession.sessionPreset =
            (self.captureMode.isStill && Self.photoPresetSupported
             && self.captureSession.canSetSessionPreset(.photo))
            ? .photo : .high

        guard let videoDevice = initialCameraLocked() else {
            self.captureSession.commitConfiguration()
            return false
        }
        refreshSuspensionObserversLocked()
        lastNotifiedDevices = selectableDevicesLocked().map { self.descriptorLocked($0) }
        debugLog("🔍 SETUP CAMERA: using device=\(videoDevice.localizedName) type=\(videoDevice.deviceType.rawValue) isVirtual=\(!videoDevice.virtualDeviceSwitchOverVideoZoomFactors.isEmpty)")

        do {
            self.videoDeviceInput = try AVCaptureDeviceInput(device: videoDevice)
            self.captureSession.addInput(self.videoDeviceInput)
            self.captureSession.addOutput(self.videoDataOutput)

            try self.setFrameRate(framerate: fpsSetting.load(ordering: .relaxed), videoDevice: videoDevice)

            // Initialize current state
            self.updateAvailableLensTypes(for: videoDevice.position)
            self.zoomStops = self.discoverZoomStops(for: videoDevice)
            self.currentPositionShared.store(videoDevice.position, ordering: .relaxed)

            // Start at the wide-angle zoom factor (matches native Camera app "1x")
            let wideZoom = self.wideAngleZoomFactor(for: videoDevice)
            if wideZoom > 1.0 {
                try videoDevice.lockForConfiguration()
                videoDevice.videoZoomFactor = wideZoom
                videoDevice.unlockForConfiguration()
            }
            self.currentZoomFactor = videoDevice.videoZoomFactor

            // Audio setup will be done only when starting video recording
            // This prevents requesting microphone permission upfront
            self.configSessionOutput()
            self.captureSession.commitConfiguration()
            self.reconcilePreviewOutputLocked()
            self.applyDepthDeliveryLocked()
            self.applyDepthPreviewOutputLocked()
            self.updateMaxPhotoDimensionsLocked()
            self.currentPhotoFormat = Self.defaultPhotoFormat(
                hevcAvailable: self.photoOutput.availablePhotoCodecTypes.contains(.hevc))
            self.applyDesiredTorchLocked()   // commitConfiguration can reset the torch
            self.captureSession.startRunning()
            self.isExpectedToRun = true

            // Capability probing AFTER the session is live (AVCam configures
            // minimally and probes nothing at setup): on a Mac this walks
            // every attached camera's formats — including a wireless
            // Continuity iPhone — and must never delay the first frame.
            self.gatherAllCameraCapabilitiesLocked()
        } catch let error as NSError {
            logWarning("error \(error)")
        }
        return true
    }

    /// Adds the audio input/output for video recording — the config half of
    /// record-start, kept on `sessionQueue` (the pipeline's data-queue work
    /// syncs in here once, then continues on its own queue).
    func configureAudioForRecording(delegate: AVCaptureAudioDataOutputSampleBufferDelegate) -> Bool {
        syncOnSessionQueue {
            // Already wired from a previous take: re-adding inside a live
            // begin/commitConfiguration is pure thrash on the record hot
            // path (a commit can stall for seconds right after a wake).
            // Configure once; later takes just re-point the delegate.
            if self.captureSession.outputs.contains(self.audioDataOutput),
               self.audioConnection != nil {
                self.audioDataOutput.setSampleBufferDelegate(delegate, queue: self.dataOutputQueue)
                return true
            }
            do {
                guard let audioDevice = AVCaptureDevice.default(for: .audio) else {
                    return false
                }
                let audioDeviceInput = try AVCaptureDeviceInput(device: audioDevice)

                captureSession.beginConfiguration()
                if captureSession.canAddInput(audioDeviceInput) {
                    captureSession.addInput(audioDeviceInput)
                } else {
                    logWarning("Could not add audio device input to the session")
                }
                if captureSession.canAddOutput(audioDataOutput) {
                    captureSession.addOutput(audioDataOutput)
                    audioDataOutput.setSampleBufferDelegate(delegate, queue: dataOutputQueue)
                }
                captureSession.commitConfiguration()

                // Restore the user's torch preference — iOS resets the torch on commitConfiguration.
                applyDesiredTorchLocked()

                audioConnection = audioDataOutput.connection(with: .audio)
                return true
            } catch {
                logWarning("Error setting up audio for video recording: \(error)")
                return false
            }
        }
    }

    /// Stops the capture session (screen teardown).
    func stopSession() {
        syncOnSessionQueue {
            // The AVCaptureDevice outlives this session: leave it in auto so
            // the next session (or the system Camera app) starts clean.
            exposureIntent = .auto(bias: 0)
            manualExposureRestoreDeviceID = nil
            applyExposureIntentLocked()
        }
        sessionQueue.async {
            self.isExpectedToRun = false
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
        }
    }

    func toggleCamera(orientation: UIInterfaceOrientation) async throws -> (AVCaptureDevice.FlashMode?, AVCaptureDevice.Position) {
        try await onSessionQueueThrowing {
            guard let newDevice = self.nextToggleDeviceLocked() else {
                throw NSError(domain: "Unable to find camera position", code: 0, userInfo: nil)
            }
            let result = try self.selectLogicalDeviceLocked(newDevice, orientation: orientation)
            return (result.flashMode, result.device.position)
        }
    }

    /// The camera a fresh session starts on. iOS: the preferred (virtual)
    /// back device. Mac: the system's preferred camera when healthy — it
    /// tracks the user's choice across apps — else the first non-suspended
    /// device (a clamshell MacBook's built-in camera is connected but
    /// delivers no frames).
    private func initialCameraLocked() -> AVCaptureDevice? {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        #if targetEnvironment(macCatalyst)
        var candidates: [AVCaptureDevice] = []
        if #available(macCatalyst 17.0, *), let system = AVCaptureDevice.systemPreferredCamera {
            candidates.append(system)
        }
        if let systemDefault = AVCaptureDevice.default(for: .video) {
            candidates.append(systemDefault)
        }
        candidates += selectableDevicesLocked()
        return candidates.first { !$0.isSuspended }
        #else
        return preferredCamera(for: .back) ?? AVCaptureDevice.default(for: .video)
        #endif
    }

    /// The device the front/back flip lands on. The decision is the pure
    /// `CameraDeviceDescriptor.nextToggleSelection` (unit-tested): iOS flips
    /// position, a Mac cycles the attached cameras skipping suspended ones —
    /// an old-protocol monitor's flip button still does something sensible
    /// against a Mac camera.
    private func nextToggleDeviceLocked() -> AVCaptureDevice? {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        #if targetEnvironment(macCatalyst)
        let flipPosition = false
        #else
        let flipPosition = true
        #endif
        let available = selectableDevicesLocked()
        guard let next = CameraDeviceDescriptor.nextToggleSelection(
                currentID: videoDeviceInput?.device.uniqueID,
                available: available.map { self.descriptorLocked($0) },
                flipPosition: flipPosition) else { return nil }
        return available.first { $0.uniqueID == next.uniqueID }
    }

    /// Swaps the session input to `newDevice`, reapplying frame rate, lens
    /// state, orientation and torch — the shared core of `toggleCamera` and
    /// `selectCameraDevice`.
    private func swapToDeviceLocked(_ newDevice: AVCaptureDevice,
                                    orientation: UIInterfaceOrientation) throws -> CameraSelectionResult {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let newInput = try AVCaptureDeviceInput(device: newDevice)
        captureSession.beginConfiguration()
        suspendPreviewOutputSizeLocked()
        let previousInput = videoDeviceInput
        if let previousInput {
            captureSession.removeInput(previousInput)
        }
        guard captureSession.canAddInput(newInput) else {
            // AVCam pattern: restore the previous input and report, instead
            // of letting addInput raise an uncatchable ObjC exception (a
            // device can reject the session's current preset).
            if let previousInput, captureSession.canAddInput(previousInput) {
                captureSession.addInput(previousInput)
            }
            captureSession.commitConfiguration()
            throw NSError(
                domain: "\(newDevice.localizedName) is not compatible with the current session",
                code: 0, userInfo: nil)
        }
        captureSession.addInput(newInput)
        videoDeviceInput = newInput
        // AVCam's changeCamera keeps the outputs in place across an input
        // swap — connections re-form automatically; only the cached refs
        // need refreshing. (Removing/re-adding outputs here is gratuitous
        // session churn and diverges from Apple's reference.)
        videoConnection = videoDataOutput.connection(with: .video)
        audioConnection = audioDataOutput.connection(with: .audio)
        try setFrameRate(framerate: fpsSetting.load(ordering: .relaxed), videoDevice: newDevice)

        updateAvailableLensTypes(for: newDevice)
        zoomStops = discoverZoomStops(for: newDevice)
        currentPositionShared.store(newDevice.position, ordering: .relaxed)
        currentZoomFactor = newDevice.videoZoomFactor
        currentLensType = lensTypeForZoomFactor(currentZoomFactor, device: newDevice)

        rotateOutputsLocked(orientation: orientation)
        let newFlashMode: AVCaptureDevice.FlashMode? = newDevice.hasFlash ? cameraSettings.flashMode : nil
        captureSession.commitConfiguration()
        applyDepthDeliveryLocked()   // the new device may or may not deliver depth
        applyDepthPreviewOutputLocked()
        reconcilePreviewOutputLocked()
        updateMaxPhotoDimensionsLocked()
        applyDesiredTorchLocked()   // restore torch onto the new camera (no-op if it has none)
        resetFocusExposureToAutoLocked()   // a stale focus point must not carry across a device change
        applyExposureIntentLocked()   // the new device must match the director's exposure intent
        // Swapping away from a dead device must also revive a session that a
        // runtime error stopped — otherwise the new camera never delivers.
        if isExpectedToRun && !captureSession.isRunning {
            captureSession.startRunning()
        }
        // Every device swap funnels through here — toggle, device pick and lens
        // switch alike — so this is the one place that has to announce the cut.
        onDeviceSwapped?()

        return CameraSelectionResult(
            device: descriptorLocked(newDevice),
            flashMode: newFlashMode,
            availableLensTypes: availableLensTypes,
            zoomRange: RemoteCmd.ZoomRange(
                minZoom: newDevice.minAvailableVideoZoomFactor,
                maxZoom: newDevice.maxAvailableVideoZoomFactor),
            currentZoom: currentZoomFactor)
    }

    private func configSessionOutput() {
        self.captureSession.beginConfiguration()
        captureSession.removeOutput(videoDataOutput)
        if captureSession.canAddOutput(videoDataOutput) {
            captureSession.addOutput(videoDataOutput)
        } else {
            logWarning("Could not add still image output to the session")
            return
        }

        captureSession.removeOutput(photoOutput)
        if captureSession.canAddOutput(photoOutput) {
            photoOutput.isHighResolutionCaptureEnabled = true
            photoOutput.maxPhotoQualityPrioritization = .quality
            captureSession.addOutput(photoOutput)
        } else {
            logWarning("Could not add movie file output to the session")
            return
        }
        videoConnection = videoDataOutput.connection(with: .video)
        audioConnection = audioDataOutput.connection(with: .audio)
        self.captureSession.commitConfiguration()
    }

    func toggleFlash() async throws -> AVCaptureDevice.FlashMode {
        try await onSessionQueueThrowing {
            let genericDevice = self.videoDeviceInput
            let device = genericDevice?.device
            guard let hasFlash = device?.hasFlash, hasFlash else {
                throw NSError(domain: "Current camera does not support flash.", code: 0, userInfo: nil)
            }
            let newFlashMode = self.cameraSettings.flashMode.next()
            self.cameraSettings.flashMode = newFlashMode
            return newFlashMode
        }
    }

    // MARK: - Torch Methods for Video Recording
    func toggleTorch() async throws -> AVCaptureDevice.TorchMode {
        try await onSessionQueueThrowing {
            let device = self.videoDeviceInput?.device
            guard let hasTorch = device?.hasTorch, hasTorch else {
                throw NSError(domain: "Current camera does not support torch.", code: 0, userInfo: nil)
            }
            try device?.lockForConfiguration()
            let currentTorchMode = device?.torchMode ?? .off
            let newTorchMode: AVCaptureDevice.TorchMode

            switch currentTorchMode {
            case .off:
                newTorchMode = .on
            case .on:
                newTorchMode = .off
            case .auto:
                newTorchMode = .off
            @unknown default:
                newTorchMode = .off
            }

            device?.torchMode = newTorchMode
            device?.unlockForConfiguration()
            self.desiredTorchOnStorage = newTorchMode == .on
            return newTorchMode
        }
    }

    // MARK: - Torch Intent

    /// The single source of truth for whether the user wants the torch on. Set only by the
    /// user-facing torch control (`toggleTorch`); the countdown strobe
    /// drives the hardware directly and never touches this, so it survives a countdown.
    /// sessionQueue-confined storage; the public getter hops for outside readers.
    // MARK: - Exposure intent

    /// What the director asked for. The device is made to match it by exactly
    /// one function, `applyExposureIntentLocked()`, which every path that
    /// disturbs the device (swap, format change) calls again. sessionQueue-confined.
    private var exposureIntent: ExposureIntent = .auto(bias: 0)
    /// Recording truth lives in the rig's pipeline; the policy needs it to cap
    /// a long shutter at the frame duration while a clip is rolling.
    var isRecordingProvider: () -> Bool = { false }
    /// While Manual is active on a virtual multi-lens device the engine runs
    /// the physical constituent (virtual devices refuse `.custom`); this
    /// remembers the virtual device to restore when exposure returns to Auto.
    private var manualExposureRestoreDeviceID: String?

    private var desiredTorchOnStorage = false
    var desiredTorchOn: Bool {
        syncOnSessionQueue { desiredTorchOnStorage }
    }

    /// Clears the user's torch intent (screen teardown). Called by the rig's `ensureTorchOff`.
    func clearTorchIntent() {
        syncOnSessionQueue { desiredTorchOnStorage = false }
    }

    /// Applies `desiredTorchOn` to the hardware. Reused to restore the torch after any
    /// event that resets it (rotation, session reconfiguration, timer countdown).
    func applyDesiredTorch() {
        syncOnSessionQueue { applyDesiredTorchLocked() }
    }

    private func applyDesiredTorchLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let device = videoDeviceInput?.device, device.hasTorch else { return }
        let mode: AVCaptureDevice.TorchMode = desiredTorchOnStorage ? .on : .off
        guard device.torchMode != mode else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = mode
            device.unlockForConfiguration()
        } catch {}
    }

    /// The active capture device, for callers outside the session queue (the
    /// rig's countdown torch). The device object itself is thread-safe to hold.
    func currentDevice() -> AVCaptureDevice? {
        syncOnSessionQueue { videoDeviceInput?.device }
    }

    /// Whether the torch is currently lit (protocol surface for the states).
    func isTorchActive() async -> Bool {
        await onSessionQueue { self.videoDeviceInput?.device.isTorchActive ?? false }
    }

    /// The flash mode the next photo will use (protocol surface for the states).
    func currentFlashModeValue() async -> AVCaptureDevice.FlashMode {
        await onSessionQueue { self.cameraSettings.flashMode }
    }

    /// Snapshot of the status-overlay fields, for the rig's view-model update
    /// from any thread.
    func statusSnapshot() -> (VideoResolution, VideoFrameRate, PhotoFormat, HDRMode) {
        syncOnSessionQueue {
            (currentVideoResolution, currentVideoFrameRate, currentPhotoFormat, currentHDRMode)
        }
    }

    // MARK: - Virtual Device Preference

    /// Returns the best camera device for the given position, preferring virtual devices.
    /// Virtual devices automatically switch between physical cameras at appropriate zoom factors.
    func preferredCamera(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: position) {
            return triple
        }
        if let dualWide = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: position) {
            return dualWide
        }
        if let dual = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: position) {
            return dual
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
    }

    /// Discovers hardware zoom stop factors from a virtual device's switchOverVideoZoomFactors.
    ///
    /// For builtInTripleCamera: base (1.0) = ultra-wide, switchovers e.g. [2.0, 6.0]
    /// - Hardware 1.0 = ultra-wide (displayed as "0.5x" by dividing by wideAngleZoomFactor)
    /// - Hardware 2.0 = wide-angle (displayed as "1x")
    /// - Hardware 6.0 = telephoto (displayed as "3x")
    func discoverZoomStops(for device: AVCaptureDevice) -> [CGFloat] {
        if device.position == .front {
            return [1.0]
        }

        let switchOverFactors = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        debugLog("🔍 ZOOM STOPS: device=\(device.localizedName) switchOverFactors=\(switchOverFactors) minZoom=\(device.minAvailableVideoZoomFactor) maxZoom=\(device.maxAvailableVideoZoomFactor)")

        // Start with the base (1.0) which is the widest constituent camera
        var stops: [CGFloat] = [device.minAvailableVideoZoomFactor]

        // Add each switchover factor
        for f in switchOverFactors {
            if !stops.contains(f) {
                stops.append(f)
            }
        }

        // If no switchover factors, this is a single camera — just return [1.0]
        if switchOverFactors.isEmpty && stops == [1.0] {
            return [1.0]
        }

        let result = stops.sorted()
        debugLog("🔍 ZOOM STOPS: final=\(result)")
        return result
    }

    /// Returns the hardware zoom factor that corresponds to the wide-angle camera.
    /// For virtual devices with ultra-wide base, this is the first switchover factor.
    /// For single cameras or dual (wide+telephoto), this is 1.0.
    func wideAngleZoomFactor(for device: AVCaptureDevice) -> CGFloat {
        let switchOverFactors = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        // If there are switchover factors and the base zoom < 1.5 (i.e., ultra-wide is base),
        // the first switchover is where the wide-angle starts
        if let first = switchOverFactors.first, device.minAvailableVideoZoomFactor < 1.5 {
            return first
        }
        return 1.0
    }

    func cameraForPosition(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        return preferredCamera(for: position)
    }

    // MARK: - Device Selection (uniqueID-based; a Mac has N cameras)

    /// Every camera the user can select on this platform, in stable discovery
    /// order. Catalyst enumerates all attached cameras (built-in, Continuity,
    /// Desk View, external); iOS offers the preferred (virtual) device per
    /// position — lens choice within a position stays the zoom/lens
    /// machinery's job.
    private func selectableDevicesLocked() -> [AVCaptureDevice] {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        #if targetEnvironment(macCatalyst)
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macCatalyst 17.0, *) {
            // Desk View has no Catalyst API; its feed arrives as a regular
            // Continuity Camera device.
            types += [.continuityCamera, .external]
        }
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: .unspecified).devices
        #else
        return [preferredCamera(for: .back), preferredCamera(for: .front)].compactMap { $0 }
        #endif
    }

    func availableCameraDevices() async -> [CameraDeviceDescriptor] {
        await onSessionQueue {
            self.selectableDevicesLocked().map { self.descriptorLocked($0) }
        }
    }

    func currentCameraDevice() async -> CameraDeviceDescriptor? {
        await onSessionQueue {
            (self.videoDeviceInput?.device).map { self.descriptorLocked($0) }
        }
    }

    func selectCameraDevice(uniqueID: String, orientation: UIInterfaceOrientation) async throws -> CameraSelectionResult {
        try await onSessionQueueThrowing {
            let available = self.selectableDevicesLocked()
            let descriptors = available.map { self.descriptorLocked($0) }
            // Explicitly requesting a suspended camera is an error, not a
            // silent switch to some other device (pickers gray these out;
            // an old-protocol peer can still ask).
            if let requested = descriptors.first(where: { $0.uniqueID == uniqueID }),
               requested.isSuspended {
                throw NSError(
                    domain: "\(requested.localizedName) is unavailable (suspended)",
                    code: 0, userInfo: nil)
            }
            let fallbackPosition = self.videoDeviceInput?.device.position ?? .unspecified
            guard let resolved = CameraDeviceDescriptor.resolveSelection(
                    requestedID: uniqueID, available: descriptors, fallbackPosition: fallbackPosition),
                  let device = available.first(where: { $0.uniqueID == resolved.uniqueID }) else {
                throw NSError(domain: "No camera device available", code: 0, userInfo: nil)
            }
            let result = try self.selectLogicalDeviceLocked(device, orientation: orientation)
            #if targetEnvironment(macCatalyst)
            if #available(macCatalyst 17.0, *) {
                // Apple's "manual mode": feed the system-wide preference so
                // other apps and future launches respect the user's pick.
                AVCaptureDevice.userPreferredCamera = device
            }
            #endif
            return result
        }
    }

    /// Platform-aware lens refresh: iOS keeps its position-based discovery;
    /// Mac cameras have a single lens.
    private func updateAvailableLensTypes(for device: AVCaptureDevice) {
        #if targetEnvironment(macCatalyst)
        availableLensTypes = [.wideAngle]
        #else
        updateAvailableLensTypes(for: device.position)
        #endif
    }

    // MARK: - Device state (hot-plug, suspension, runtime errors)

    /// Fired on the session queue whenever the set or health of attached
    /// cameras changes: hot-plug, lid open/close (suspension), or a session
    /// runtime error. Built-in iOS cameras never fire this.
    var onCameraDevicesChanged: (() -> Void)?

    private var deviceConnectionObservers: [NSObjectProtocol] = []
    /// KVO on `isSuspended` per discovered device — there is no notification
    /// for suspension; Apple documents key-value observing this property.
    private var suspensionObservations: [NSKeyValueObservation] = []

    /// Devices whose capture graph deterministically fails to run this launch
    /// (repeated session runtime errors — e.g. a virtual camera with no sensor).
    /// Folded into every descriptor's `isSuspended`, so pickers gray them,
    /// toggles and fallbacks skip them, and capabilities advertise them
    /// unavailable. Cleared per device when it disconnects, so a replug gets a
    /// fresh chance. sessionQueue-confined.
    private var failedDeviceIDs: Set<String> = []
    /// Recent runtime-error timestamps for `CaptureErrorStrikes`. sessionQueue-confined.
    private var errorStrikes: [TimeInterval] = []

    fileprivate func observeDeviceConnections() {
        let center = NotificationCenter.default
        let handle = { [weak self] (note: Notification, disconnected: Bool) in
            guard let device = note.object as? AVCaptureDevice, device.hasMediaType(.video) else { return }
            self?.handleDeviceStateChange(disconnectedID: disconnected ? device.uniqueID : nil)
        }
        deviceConnectionObservers = [
            center.addObserver(forName: AVCaptureDevice.wasConnectedNotification,
                               object: nil, queue: nil) { handle($0, false) },
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
                               object: nil, queue: nil) { handle($0, true) },
            center.addObserver(forName: .AVCaptureSessionRuntimeError,
                               object: captureSession, queue: nil) { [weak self] note in
                self?.handleSessionRuntimeError(note.userInfo?[AVCaptureSessionErrorKey] as? NSError)
            },
            center.addObserver(forName: .AVCaptureSessionWasInterrupted,
                               object: captureSession, queue: nil) { [weak self] note in
                debugLog("CaptureEngine: session interrupted (reason \(String(describing: note.userInfo?[AVCaptureSessionInterruptionReasonKey])))")
                // The rig finalizes any rolling recording here: an interrupted
                // session cannot capture, so the take is factually over.
                self?.onSessionInterrupted?()
                self?.handleDeviceStateChange()
            },
            center.addObserver(forName: .AVCaptureSessionInterruptionEnded,
                               object: captureSession, queue: nil) { [weak self] _ in
                debugLog("CaptureEngine: session interruption ended")
                self?.resumeSessionIfNeeded()
            }
        ]
    }

    /// Stops the session and returns once it has stopped, leaving everything
    /// configured for `resumeSession`. For lending the cameras to another
    /// session (both cameras at once), which cannot start while this one runs.
    func suspendSession() {
        syncOnSessionQueue {
            isExpectedToRun = false
            if captureSession.isRunning { captureSession.stopRunning() }
        }
    }

    /// Starts the session `suspendSession` stopped, as it was configured.
    func resumeSession() {
        sessionQueue.async {
            self.isExpectedToRun = true
            if !self.captureSession.isRunning { self.captureSession.startRunning() }
            self.applyDesiredTorchLocked()
        }
    }

    /// Full stop/start bounce. A session that begins on a source which never
    /// produces a frame (sandboxed-out virtual camera) can stay wedged —
    /// isRunning true, valid graph, zero buffers — even after the input is
    /// swapped to a good device; only a restart revives delivery. Used by the
    /// rig's first-frame watchdog after a stall-triggered fallback.
    func restartSession() {
        sessionQueue.async {
            guard self.isExpectedToRun else { return }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
            self.captureSession.startRunning()
        }
    }

    /// A session runtime error is the graph's own verdict, delivered within
    /// milliseconds — long before any frame-absence timeout notices. A lone
    /// error is transient (media services reset) and gets AVCam's resume; a
    /// second error inside the strike window means the current device
    /// deterministically cannot run, so it is marked failed and the session
    /// moves to a healthy device immediately, sparing the ~10s the frame
    /// watchdog would otherwise take to conclude the same thing. The three
    /// session-queue blocks run FIFO: classify → move off → restart.
    private func handleSessionRuntimeError(_ error: NSError?) {
        sessionQueue.async {
            let verdict = CaptureErrorStrikes.record(self.errorStrikes,
                                                     now: Date().timeIntervalSinceReferenceDate)
            self.errorStrikes = verdict.strikes
            if verdict.deterministic, let dead = self.videoDeviceInput?.device {
                self.errorStrikes = []
                self.failedDeviceIDs.insert(dead.uniqueID)
                logWarning("CaptureEngine: \(dead.localizedName) cannot run"
                    + " (\(error?.localizedDescription ?? "unknown error"))"
                    + " — marked unavailable, moving off")
            } else {
                debugLog("CaptureEngine: session runtime error: \(error?.localizedDescription ?? "unknown")")
            }
        }
        handleDeviceStateChange()
        sessionQueue.async {
            if self.isExpectedToRun && !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    /// AVCam's resume pattern, shared by the interruption-ended observer:
    /// an interruption can leave the session stopped; restart when it is
    /// supposed to be running, then run the normal device-state refresh so
    /// both ends re-sync.
    private func resumeSessionIfNeeded() {
        sessionQueue.async {
            if self.isExpectedToRun && !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
        handleDeviceStateChange()
    }

    /// The device set as of the last state-change notification, so flapping
    /// sources (a Continuity iPhone connects/disconnects as it locks and
    /// idles) don't re-notify the rig — and rebuild both picker menus — for
    /// an unchanged list. sessionQueue-confined.
    private var lastNotifiedDevices: [CameraDeviceDescriptor] = []

    /// One event path for every "the cameras changed" trigger: refresh the
    /// suspension observers, move off a dead active device, and tell the rig
    /// — but only when something observable actually changed.
    private func handleDeviceStateChange(disconnectedID: String? = nil) {
        sessionQueue.async {
            // A failed device that unplugs gets amnesty — replugging retries it.
            if let disconnectedID { self.failedDeviceIDs.remove(disconnectedID) }
            let active = self.videoDeviceInput?.device
            let activeIsGone = (disconnectedID != nil && active?.uniqueID == disconnectedID)
                || active.map { self.descriptorLocked($0).isSuspended } ?? false
            if activeIsGone {
                self.fallBackToHealthyDeviceLocked()
            }
            let devices = self.selectableDevicesLocked().map { self.descriptorLocked($0) }
            guard activeIsGone || devices != self.lastNotifiedDevices else { return }
            self.lastNotifiedDevices = devices
            // The device set actually changed — the cached hardware matrix is
            // stale; the next capabilities ask re-scans.
            self.cameraInfoCacheValid = false
            self.refreshSuspensionObserversLocked()
            self.onCameraDevicesChanged?()
        }
    }

    private func refreshSuspensionObserversLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        suspensionObservations = selectableDevicesLocked().map { device in
            device.observe(\.isSuspended) { [weak self] _, _ in
                self?.handleDeviceStateChange()
            }
        }
    }

    /// Every descriptor the engine hands out is built here: a device on the
    /// per-launch failed list reads as suspended, so pickers gray it, toggles
    /// and fallbacks skip it, explicit selection refuses it, and capabilities
    /// advertise it unavailable — all derived from the one set, no other state.
    private func descriptorLocked(_ device: AVCaptureDevice) -> CameraDeviceDescriptor {
        var descriptor = CameraDeviceDescriptor(device: device)
        if failedDeviceIDs.contains(device.uniqueID) { descriptor.isSuspended = true }
        return descriptor
    }

    /// The active camera was unplugged or suspended: land on the best healthy
    /// device (same position first, then first available) instead of
    /// freezing on a source that will never deliver a frame.
    private func fallBackToHealthyDeviceLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let available = selectableDevicesLocked().filter { $0.isConnected }
        let descriptors = available.map { self.descriptorLocked($0) }
        guard let resolved = CameraDeviceDescriptor.resolveSelection(
                requestedID: "", available: descriptors,
                fallbackPosition: currentPositionShared.load(ordering: .relaxed)),
              let device = available.first(where: { $0.uniqueID == resolved.uniqueID }) else { return }
        _ = try? swapToDeviceLocked(device, orientation: orientation)
    }

    func getAllDeviceTypes() -> [AVCaptureDevice.DeviceType] {
        var deviceTypes: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .builtInDualCamera,
            .builtInTelephotoCamera
        ]

        if #available(iOS 13.0, *) {
            deviceTypes.append(.builtInUltraWideCamera)
            deviceTypes.append(.builtInTripleCamera)
        }

        return deviceTypes
    }

    func updateAvailableLensTypes(for position: AVCaptureDevice.Position) {
        let deviceTypes = getAllDeviceTypes()
        let videoDevices = AVCaptureDevice.DiscoverySession.init(
                deviceTypes: deviceTypes,
                mediaType: .video, position: position).devices

        availableLensTypes = CameraLensType.allCases.filter { lensType in
            return videoDevices.contains { $0.deviceType == lensType.deviceType }
        }
    }

    // MARK: - Camera Capabilities Gathering
    func gatherAllCameraCapabilities() async {
        await onSessionQueue { self.gatherAllCameraCapabilitiesLocked() }
    }

    /// The heavy hardware matrix (per-lens, per-format probing across both
    /// positions) changes only when the DEVICE SET changes — and the engine
    /// is the one who observes that (`handleDeviceStateChange`). So the
    /// engine owns the decision: scan when the cache is stale, serve from
    /// memory otherwise. Callers never trigger hardware work by asking.
    /// sessionQueue-confined.
    private var cameraInfoCacheValid = false

    private func gatherAllCameraCapabilitiesLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        // Session-dependent answers (`canSetSessionPreset`, the output's codec
        // list) are only valid once the session has a video input.
        guard videoDeviceInput != nil else {
            debugLog("🔍 DEBUG: gatherAllCameraCapabilities skipped — session has no input yet")
            return
        }
        if cameraInfoCacheValid {
            debugLog("🔍 DEBUG: gatherAllCameraCapabilities served from cache")
            return
        }
        defer { cameraInfoCacheValid = true }
        debugLog("🔍 DEBUG: gatherAllCameraCapabilities called")

        // Gather front camera capabilities
        frontCameraInfo = gatherCameraInfo(for: .front)
        debugLog("🔍 DEBUG: Front camera info: \(frontCameraInfo != nil ? "available" : "nil")")

        // Gather back camera capabilities
        backCameraInfo = gatherCameraInfo(for: .back)
        debugLog("🔍 DEBUG: Back camera info: \(backCameraInfo != nil ? "available" : "nil")")

        if let backInfo = backCameraInfo {
            debugLog("🔍 DEBUG: - Back camera available lenses: \(backInfo.availableLenses)")
            debugLog("🔍 DEBUG: - Back camera has flash: \(backInfo.hasFlash)")
        }

        if let frontInfo = frontCameraInfo {
            debugLog("🔍 DEBUG: - Front camera available lenses: \(frontInfo.availableLenses)")
            debugLog("🔍 DEBUG: - Front camera has flash: \(frontInfo.hasFlash)")
        }
    }

    func gatherCameraInfo(for position: AVCaptureDevice.Position) -> RemoteCmd.CameraInfo? {
        let positionName = position == .front ? "Front" : "Back"
        debugLog("🔍 DEBUG: gatherCameraInfo for \(positionName) camera")

        let deviceTypes = getAllDeviceTypes()
        let videoDevices = AVCaptureDevice.DiscoverySession.init(
                deviceTypes: deviceTypes,
                mediaType: .video, position: position).devices

        debugLog("🔍 DEBUG: - Found \(videoDevices.count) devices for \(positionName) position")
        for device in videoDevices {
            debugLog("🔍 DEBUG: - \(device.localizedName) (\(device.deviceType.rawValue))")
        }

        guard !videoDevices.isEmpty else {
            debugLog("🔍 DEBUG: - No devices found for \(positionName) position")
            return nil
        }

        // Find available lens types for this position
        let availableLenses = CameraLensType.allCases.filter { lensType in
            return videoDevices.contains { $0.deviceType == lensType.deviceType }
        }

        debugLog("🔍 DEBUG: - Final available lenses: \(availableLenses.map { $0.displayName })")

        // Check if any camera on this position has flash
        let hasFlash = videoDevices.contains { $0.hasFlash }

        // Check if any camera on this position has torch
        let hasTorch = videoDevices.contains { $0.hasTorch }

        // Gather zoom capabilities for each lens type
        var zoomCapabilities: [CameraLensType: RemoteCmd.ZoomRange] = [:]

        for lensType in availableLenses {
            if let device = videoDevices.first(where: { $0.deviceType == lensType.deviceType }) {
                let zoomRange = RemoteCmd.ZoomRange(
                    minZoom: device.minAvailableVideoZoomFactor,
                    maxZoom: device.maxAvailableVideoZoomFactor
                )
                zoomCapabilities[lensType] = zoomRange
            }
        }

        // Gather quality capabilities — probe each resolution's actual FPS limits
        let supportedResolutions = VideoResolution.selectableCases.filter { r in
            captureSession.canSetSessionPreset(r.sessionPreset)
        }

        var resolutionFrameRates: [VideoResolution: [VideoFrameRate]] = [:]
        var allSupportedFrameRates: Set<VideoFrameRate> = []

        if let dev = videoDevices.first {
            for res in supportedResolutions {
                let maxFPS = maxFPSAcrossFormats(for: dev, resolution: res)
                let rates = VideoFrameRate.selectableCases.filter { $0.value <= Int(maxFPS) }
                resolutionFrameRates[res] = rates
                rates.forEach { allSupportedFrameRates.insert($0) }
            }
        }

        let supportedFrameRates = VideoFrameRate.selectableCases.filter { allSupportedFrameRates.contains($0) }

        // Discover zoom stops from the preferred (virtual) device
        let preferredDevice = preferredCamera(for: position)
        if let device = preferredDevice {
            // Exposure hardware probe (Docs/pro-controls.md): which devices can
            // do custom exposure, and what the active format allows.
            let format = device.activeFormat
            let lenses = device.constituentDevices
                .map { "\($0.localizedName):custom=\($0.isExposureModeSupported(.custom))" }
                .joined(separator: ", ")
            debugLog("🌗 EXPOSURE PROBE: \(device.localizedName) custom=\(device.isExposureModeSupported(.custom)) "
                     + "virtual=\(device.isVirtualDevice) lenses=[\(lenses)] "
                     + "shutter \(CMTimeGetSeconds(format.minExposureDuration))–\(CMTimeGetSeconds(format.maxExposureDuration))s "
                     + "ISO \(format.minISO)–\(format.maxISO) bias \(device.minExposureTargetBias)…\(device.maxExposureTargetBias)")
        }
        let discoveredZoomStops = preferredDevice.map { discoverZoomStops(for: $0) } ?? [1.0]
        let wideAngle = preferredDevice.map { wideAngleZoomFactor(for: $0) } ?? 1.0

        return RemoteCmd.CameraInfo(
            availableLenses: availableLenses,
            hasFlash: hasFlash,
            hasTorch: hasTorch,
            zoomCapabilities: zoomCapabilities,
            supportedResolutions: supportedResolutions,
            supportedFrameRates: supportedFrameRates,
            resolutionFrameRates: resolutionFrameRates,
            zoomStops: discoveredZoomStops,
            wideAngleZoomFactor: wideAngle
        )
    }

    // MARK: - Current Camera Capabilities for Toggle Response
    func gatherCurrentCameraCapabilities() async -> RemoteCmd.CameraCapabilitiesResp? {
        await onSessionQueue { self.gatherCurrentCameraCapabilitiesLocked() }
    }

    private func gatherCurrentCameraCapabilitiesLocked() -> RemoteCmd.CameraCapabilitiesResp? {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        debugLog("🔍 DEBUG: gatherCurrentCameraCapabilities called")

        guard let currentDevice = self.videoDeviceInput?.device else {
            debugLog("❌ DEBUG: No videoDeviceInput.device available")
            debugLog("❌ DEBUG: videoDeviceInput is \(self.videoDeviceInput != nil ? "not nil" : "nil")")
            return nil
        }

        debugLog("🔍 DEBUG: Current device: \(currentDevice.localizedName)")
        debugLog("🔍 DEBUG: frontCameraInfo: \(frontCameraInfo != nil ? "available" : "nil")")
        debugLog("🔍 DEBUG: backCameraInfo: \(backCameraInfo != nil ? "available" : "nil")")

        let (deviceEntries, activeDeviceID) = cameraDeviceEntriesLocked()
        let photo = livePhotoSupportLocked()
        let portrait = portraitStateLocked(currentDevice)
        let capabilities = RemoteCmd.CameraCapabilitiesResp(
            frontCamera: frontCameraInfo?.withPhotoSupport(heif: photo.heif, hdr: photo.hdr),
            backCamera: backCameraInfo?.withPhotoSupport(heif: photo.heif, hdr: photo.hdr),
            currentCamera: currentDevice.position,
            currentLens: currentLensType,
            currentZoom: currentZoomFactor,
            currentVideoResolution: currentVideoResolution,
            currentVideoFrameRate: currentVideoFrameRate,
            currentPhotoFormat: currentPhotoFormat,
            currentHDRMode: currentHDRMode,
            cameraDevices: deviceEntries,
            activeDeviceID: activeDeviceID,
            // Matches setFocusExposurePointLocked's apply predicate: a device that
            // supports only exposure POI still benefits from a tap.
            supportsFocusPoint: currentDevice.isFocusPointOfInterestSupported
                || currentDevice.isExposurePointOfInterestSupported,
            // This build understands SetCameraPreviewMode; advertise the current
            // persisted mode so the monitor reflects it from the first exchange.
            supportsPreviewMode: true,
            // Every remote is a director now, so every camera takes synced shots.
            supportsMulticam: true,
            previewMode: CameraPreviewModeStore().load(),
            torchOn: currentDevice.hasTorch && currentDevice.torchMode == .on,
            flashMode: cameraSettings.flashMode,
            aspectRatio: currentAspectRatio,
            exposure: exposureStateLocked(currentDevice),
            cameraMode: captureMode,
            portrait: portrait,
            error: nil
        )

        debugLog("🔍 DEBUG: Created capabilities response successfully")
        return capabilities
    }

    /// The selectable-device list advertised in capabilities — the feature
    /// gate that lets a monitor remote-select this device's cameras.
    private func cameraDeviceEntriesLocked() -> ([RemoteCmd.CameraDeviceEntry], String?) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let activeID = logicalDeviceIDLocked()
        let entries = selectableDevicesLocked().map { device in
            RemoteCmd.CameraDeviceEntry(
                uniqueID: device.uniqueID,
                localizedName: device.localizedName,
                positionRaw: device.position.rawValue,
                isActive: device.uniqueID == activeID,
                isSuspended: descriptorLocked(device).isSuspended,
                info: deviceInfoLocked(for: device))
        }
        return (entries, activeID)
    }

    /// Per-device CameraInfo for the advertised list. iOS reuses the cached
    /// position-based info; Mac cameras get a minimal single-lens profile.
    private func deviceInfoLocked(for device: AVCaptureDevice) -> RemoteCmd.CameraInfo? {
        let photo = livePhotoSupportLocked()
        #if targetEnvironment(macCatalyst)
        return RemoteCmd.CameraInfo(
            availableLenses: [.wideAngle],
            hasFlash: device.hasFlash,
            hasTorch: device.hasTorch,
            zoomCapabilities: [.wideAngle: RemoteCmd.ZoomRange(
                minZoom: device.minAvailableVideoZoomFactor,
                maxZoom: device.maxAvailableVideoZoomFactor)])
            .withPhotoSupport(heif: photo.heif, hdr: photo.hdr)
        #else
        switch device.position {
        case .front: return frontCameraInfo?.withPhotoSupport(heif: photo.heif, hdr: photo.hdr)
        case .back: return backCameraInfo?.withPhotoSupport(heif: photo.heif, hdr: photo.hdr)
        default: return nil
        }
        #endif
    }

    /// The photo formats this camera can produce, read from the live photo
    /// output on `sessionQueue` — the same read the shutter makes in
    /// `cloneCameraSettings`. `AVCapturePhotoOutput.h`: "If you've not yet
    /// added your receiver to an AVCaptureSession with a video source, no
    /// codec types are available."
    private func livePhotoSupportLocked() -> (heif: Bool, hdr: Bool) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        // Every iOS 15+ device can do .quality prioritization (HDR).
        return (photoOutput.availablePhotoCodecTypes.contains(.hevc), true)
    }

    // MARK: - Focus / Exposure Point

    /// Sets the focus and exposure point of interest from a monitor tap. `point`
    /// is normalized (0..1) in the upright display image (origin top-left). No-op
    /// if the active device supports neither point of interest.
    func setFocusExposurePoint(displayNormalized point: CGPoint) async throws {
        try await onSessionQueueThrowing { try self.setFocusExposurePointLocked(displayNormalized: point) }
    }

    private func setFocusExposurePointLocked(displayNormalized point: CGPoint) throws {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let device = self.videoDeviceInput?.device else {
            throw NSError(domain: "No camera device available", code: 0, userInfo: nil)
        }

        guard device.isFocusPointOfInterestSupported || device.isExposurePointOfInterestSupported else {
            debugLog("🎯 DEBUG: focus/exposure POI unsupported on \(device.localizedName) — ignoring tap")
            return
        }

        // The buffer the monitor tapped was rotated into this orientation before
        // it left the camera; front preview is shown mirrored. Invert both.
        let videoOrientation: AVCaptureVideoOrientation =
            OrientationUtils.appliesInterfaceRotation
            ? OrientationUtils.transform(o: self.orientation)
            : .landscapeRight
        let poi = FocusPointMapping.devicePoint(displayNormalized: point,
                                                videoOrientation: videoOrientation,
                                                mirrored: device.position == .front)

        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }

        if device.isFocusPointOfInterestSupported {
            device.focusPointOfInterest = poi
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            } else if device.isFocusModeSupported(.autoFocus) {
                device.focusMode = .autoFocus
            }
        }
        // In manual exposure a tap moves only focus: re-enabling auto exposure
        // here would silently throw away the director's shutter/ISO.
        if device.isExposurePointOfInterestSupported, case .auto = exposureIntent {
            device.exposurePointOfInterest = poi
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            } else if device.isExposureModeSupported(.autoExpose) {
                device.exposureMode = .autoExpose
            }
        }
        debugLog("🎯 DEBUG: focus/exposure POI set to \(poi) (orientation \(videoOrientation.rawValue))")
    }

    /// Restores continuous auto focus/exposure at the center. Called when the
    /// active camera changes so a stale point of interest does not persist.
    func resetFocusExposureToAutoLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let device = self.videoDeviceInput?.device,
              device.isFocusPointOfInterestSupported || device.isExposurePointOfInterestSupported,
              (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let center = CGPoint(x: 0.5, y: 0.5)
        if device.isFocusPointOfInterestSupported {
            device.focusPointOfInterest = center
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        }
        if device.isExposurePointOfInterestSupported {
            device.exposurePointOfInterest = center
            if case .auto = exposureIntent,
               device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        }
    }

    // MARK: - Exposure (EV bias in Auto; shutter + ISO in Manual)

    /// Stores the director's intent and makes the device match it. The
    /// state reply that follows carries the applied truth.
    func setExposure(_ intent: ExposureIntent) async throws {
        // AVFoundation applies exposure settings asynchronously and reports
        // when through the completion handler; the state reply that follows
        // this call must carry the APPLIED value, not the one from a frame
        // ago — so wait for that handler, bounded so a driver that never
        // calls it (some Mac cameras) cannot hang the inbox.
        let applied = ManagedAtomic(false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resume: () -> Void = {
                if applied.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged {
                    continuation.resume()
                }
            }
            sessionQueue.async {
                guard let device = self.videoDeviceInput?.device else {
                    applied.store(true, ordering: .releasing)
                    return continuation.resume(throwing: NSError(domain: "No camera device available", code: 0, userInfo: nil))
                }
                if case .manual = intent, self.exposureStateLocked(device)?.supportsManual != true {
                    applied.store(true, ordering: .releasing)
                    return continuation.resume(throwing: NSError(
                        domain: NSLocalizedString("This camera can't do manual exposure", comment: "manual exposure refused"),
                        code: 0, userInfo: nil))
                }
                self.exposureIntent = intent
                self.reconcileExposureDeviceLocked()
                self.applyExposureIntentLocked(completion: resume)
                self.sessionQueue.asyncAfter(deadline: .now() + 0.5, execute: resume)
            }
        }
        // A driver can accept the call and change nothing (measured on Mac
        // cameras for the bias). The reply must not claim otherwise.
        let honored = await onSessionQueue { () -> Bool in
            guard let device = self.videoDeviceInput?.device else { return false }
            switch intent {
            case let .auto(bias):
                let expected = min(max(bias, device.minExposureTargetBias), device.maxExposureTargetBias)
                return device.exposureMode != .custom && abs(device.exposureTargetBias - expected) < 0.05
            case .manual:
                return device.exposureMode == .custom
            }
        }
        guard honored else {
            throw NSError(domain: NSLocalizedString("The camera ignored that exposure setting",
                                                    comment: "exposure refused: device did not apply it"),
                          code: 0, userInfo: nil)
        }
    }

    /// The ranges and booleans the policy decides on, read from the active device.
    private func exposureFactsLocked(_ device: AVCaptureDevice) -> ExposureFacts {
        let format = device.activeFormat
        return ExposureFacts(
            supportsCustom: Self.runsManual(device),
            minDurationSeconds: CMTimeGetSeconds(format.minExposureDuration),
            maxDurationSeconds: CMTimeGetSeconds(format.maxExposureDuration),
            minISO: format.minISO,
            maxISO: format.maxISO,
            maxFrameDurationSeconds: CMTimeGetSeconds(device.activeVideoMaxFrameDuration),
            currentDurationSeconds: CMTimeGetSeconds(device.exposureDuration),
            currentISO: device.iso,
            minBias: device.minExposureTargetBias,
            maxBias: device.maxExposureTargetBias)
    }

    /// The exposure block of the state reply, or nil when this device offers
    /// neither EV bias nor manual exposure (capability is presence). Manual
    /// support is judged on the LOGICAL device: a virtual camera counts when
    /// one of its physical lenses accepts `.custom`, since Manual hops there.
    private func exposureStateLocked(_ device: AVCaptureDevice) -> ExposureState? {
        let facts = exposureFactsLocked(device)
        let supportsManual = manualExposureLensLocked(for: logicalDeviceLocked() ?? device) != nil
        // A bias moves an AUTO exposure's target, so it is only real on a
        // device that supports an auto exposure mode. The range alone lies:
        // measured 2026-09-22 (CaptureIntegrationTests.testExposureProbe…), a
        // MacBook Pro camera advertises ±8 while supporting no exposure mode
        // at all and ignoring setExposureTargetBias.
        let supportsBias = facts.maxBias > facts.minBias
            && (device.isExposureModeSupported(.continuousAutoExposure) || device.isExposureModeSupported(.autoExpose))
        guard supportsManual || supportsBias else { return nil }
        return ExposureState(
            mode: device.exposureMode == .custom ? .manual : .auto,
            bias: device.exposureTargetBias,
            minBias: facts.minBias,
            maxBias: facts.maxBias,
            targetOffset: device.exposureTargetOffset,
            supportsManual: supportsManual,
            durationSeconds: facts.currentDurationSeconds,
            iso: facts.currentISO,
            minDurationSeconds: facts.minDurationSeconds,
            maxDurationSeconds: facts.maxDurationSeconds,
            minISO: facts.minISO,
            maxISO: facts.maxISO,
            maxFrameDurationSeconds: facts.maxFrameDurationSeconds)
    }

    /// The ONE place that sets the device's exposure mode / bias / duration /
    /// ISO. Called with a fresh intent from the wire, and again after every
    /// device swap and format change so the hardware always reflects
    /// `exposureIntent`.
    /// `completion` runs (on an AVFoundation thread) once the device has
    /// applied the change, or at once when there was nothing to apply.
    private func applyExposureIntentLocked(completion: (() -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let device = videoDeviceInput?.device else { completion?(); return }
        let facts = exposureFactsLocked(device)
        let plan = ExposurePolicy.resolve(exposureIntent, facts: facts, isRecording: isRecordingProvider())
        guard (try? device.lockForConfiguration()) != nil else { completion?(); return }
        defer { device.unlockForConfiguration() }
        let done: ((CMTime) -> Void)? = completion.map { done in { _ in done() } }

        switch plan {
        case .unsupported:
            debugLog("🌗 EXPOSURE: \(device.localizedName) cannot do custom exposure — staying auto")
            exposureIntent = .auto(bias: 0)
            fallthrough
        case .auto:
            if device.exposureMode != .continuousAutoExposure,
               device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
                // A long manual shutter may have stretched the frame duration;
                // auto restores the frame rate the quality setting chose.
                try? setFrameRate(framerate: fpsSetting.load(ordering: .relaxed), videoDevice: device)
            }
            if case let .auto(bias) = plan, device.exposureTargetBias != bias {
                device.setExposureTargetBias(bias, completionHandler: done)
            } else {
                completion?()
            }
        case let .manual(durationSeconds, iso):
            // Clamp into the format's OWN CMTimes (never rebuild from integers)
            // and re-clamp ISO: out-of-range values raise an NSRangeException
            // that Swift cannot catch.
            let format = device.activeFormat
            var duration = CMTimeMakeWithSeconds(durationSeconds, preferredTimescale: 1_000_000_000)
            if CMTimeCompare(duration, format.minExposureDuration) < 0 { duration = format.minExposureDuration }
            if CMTimeCompare(duration, format.maxExposureDuration) > 0 { duration = format.maxExposureDuration }
            let safeISO = min(max(iso, format.minISO), format.maxISO)
            switch Self.manualAperture(for: format) {
            case .locked:
                device.setExposureModeCustom(duration: duration, iso: safeISO, completionHandler: done)
            case .auto:
                Self.setManualExposureWithAutoAperture(device, duration: duration, iso: safeISO, completion: done)
            case nil:
                // Never call a custom mode the format refuses: it raises an
                // NSInvalidArgumentException that Swift cannot catch.
                debugLog("🌗 EXPOSURE: \(device.localizedName) refuses locked shutter + ISO — staying auto")
                exposureIntent = .auto(bias: 0)
                completion?()
                return
            }
            debugLog("🌗 EXPOSURE: manual \(CMTimeGetSeconds(duration))s ISO \(safeISO) on \(device.localizedName)")
        }
    }

    /// How Manual (shutter + ISO locked) runs on a format. `.locked` also
    /// locks the aperture, the only option before variable-aperture lenses.
    /// A variable-aperture lens (iPhone 18 Pro) refuses all three locked but
    /// accepts shutter + ISO locked with the aperture left to auto exposure.
    /// Nil = the format takes neither, so Manual is not offered.
    enum ManualAperture: Equatable { case locked, auto }

    static func manualAperture(for format: AVCaptureDevice.Format) -> ManualAperture? {
        if #available(iOS 27.0, macCatalyst 27.0, *) {
            let locked = format.supportsExposureModeCustom(
                lensAperture: AVCaptureDevice.currentLensAperture,
                duration: AVCaptureDevice.currentExposureDuration, iso: AVCaptureDevice.currentISO)
            if locked { return .locked }
            let autoAperture = format.supportsExposureModeCustom(
                lensAperture: AVCaptureDevice.autoLensAperture,
                duration: AVCaptureDevice.currentExposureDuration, iso: AVCaptureDevice.currentISO)
            return autoAperture ? .auto : nil
        }
        return .locked
    }

    private static func setManualExposureWithAutoAperture(
        _ device: AVCaptureDevice, duration: CMTime, iso: Float, completion: ((CMTime) -> Void)?
    ) {
        if #available(iOS 27.0, macCatalyst 27.0, *) {
            device.setExposureModeCustom(lensAperture: AVCaptureDevice.autoLensAperture,
                                         duration: duration, iso: iso, completionHandler: completion)
            return
        }
        completion?(.invalid)
    }

    /// The lens Manual exposure runs on: the device itself when it accepts
    /// `.custom`; for a virtual device (which refuses it), a constituent that
    /// does — the active one while the session runs, else the wide lens.
    ///
    /// Decided from `constituentDevices`, never from `activePrimaryConstituent`
    /// alone: Apple documents that property as nil until the virtual device is
    /// used in a RUNNING session, and the first state exchange happens before
    /// the session starts.
    private func manualExposureLensLocked(for device: AVCaptureDevice) -> AVCaptureDevice? {
        if Self.runsManual(device) { return device }
        guard device.isVirtualDevice else { return nil }
        if let active = device.activePrimaryConstituent, Self.runsManual(active) {
            return active
        }
        let candidates = device.constituentDevices.filter { Self.runsManual($0) }
        return candidates.first { $0.deviceType == .builtInWideAngleCamera } ?? candidates.first
    }

    /// The device takes `.custom` and its active format accepts shutter + ISO
    /// locked, with the aperture locked or left to auto exposure.
    private static func runsManual(_ device: AVCaptureDevice) -> Bool {
        device.isExposureModeSupported(.custom) && manualAperture(for: device.activeFormat) != nil
    }

    /// The physical lens `device` must run on for Manual, or nil when it can
    /// run Manual itself (or Manual is off). Two entry points act on it — a
    /// change of intent (`reconcileExposureDeviceLocked`) and a change of
    /// device (`selectLogicalDeviceLocked`). Re-apply sites never swap:
    /// `swapToDeviceLocked` calls `applyExposureIntentLocked`, so a swap from
    /// there would recurse.
    private func manualExposureHopTargetLocked(for device: AVCaptureDevice) -> AVCaptureDevice? {
        guard case .manual = exposureIntent, !Self.runsManual(device) else { return nil }
        return manualExposureLensLocked(for: device)
    }

    /// The camera the user chose, as opposed to the one the session is
    /// running: while Manual has hopped a virtual device to one of its
    /// physical lenses, the virtual device stays the LOGICAL camera — the
    /// flip decides from it, the picker highlights it, Auto returns to it.
    private func logicalDeviceIDLocked() -> String? {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        return manualExposureRestoreDeviceID ?? videoDeviceInput?.device.uniqueID
    }

    private func logicalDeviceLocked() -> AVCaptureDevice? {
        guard let id = logicalDeviceIDLocked() else { return nil }
        return selectableDevicesLocked().first { $0.uniqueID == id } ?? videoDeviceInput?.device
    }

    /// A user-chosen device change (flip, picker): re-bases the Manual hop on
    /// the new device — the chosen device becomes the logical camera, and the
    /// session runs its physical lens if Manual needs one.
    private func selectLogicalDeviceLocked(_ device: AVCaptureDevice,
                                           orientation: UIInterfaceOrientation) throws -> CameraSelectionResult {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        manualExposureRestoreDeviceID = nil
        var target = device
        if let physical = manualExposureHopTargetLocked(for: device) {
            manualExposureRestoreDeviceID = device.uniqueID
            debugLog("🌗 EXPOSURE: manual stays on — \(device.localizedName) runs as \(physical.localizedName)")
            target = physical
        }
        return try swapToDeviceLocked(target, orientation: orientation)
    }

    /// Entering Manual on a virtual device hops to a physical lens; returning
    /// to Auto hops back to the logical (virtual) device.
    private func reconcileExposureDeviceLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let device = videoDeviceInput?.device else { return }
        switch exposureIntent {
        case .manual:
            guard let physical = manualExposureHopTargetLocked(for: device) else { return }
            manualExposureRestoreDeviceID = device.uniqueID
            debugLog("🌗 EXPOSURE: manual on virtual \(device.localizedName) — hopping to \(physical.localizedName)")
            _ = try? swapToDeviceLocked(physical, orientation: orientation)
        case .auto:
            guard let restoreID = manualExposureRestoreDeviceID else { return }
            manualExposureRestoreDeviceID = nil
            guard let virtual = selectableDevicesLocked().first(where: { $0.uniqueID == restoreID }) else { return }
            debugLog("🌗 EXPOSURE: back to auto — restoring \(virtual.localizedName)")
            _ = try? swapToDeviceLocked(virtual, orientation: orientation)
        }
    }

    // MARK: - Enhanced Zoom Control Methods
    func setZoom(zoomFactor: CGFloat) async throws -> (CGFloat, CameraLensType, RemoteCmd.ZoomRange) {
        try await onSessionQueueThrowing { try self.setZoomLocked(zoomFactor: zoomFactor) }
    }

    private func setZoomLocked(zoomFactor: CGFloat) throws -> (CGFloat, CameraLensType, RemoteCmd.ZoomRange) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        debugLog("🔍 DEBUG: setZoom called with factor: \(zoomFactor)")

        guard let device = self.videoDeviceInput?.device else {
            debugLog("❌ DEBUG: No camera device available")
            throw NSError(domain: "No camera device available", code: 0, userInfo: nil)
        }

        debugLog("🔍 DEBUG: Current device: \(device.localizedName), position: \(device.position.rawValue)")
        debugLog("🔍 DEBUG: Zoom range: \(device.minAvailableVideoZoomFactor) - \(device.maxAvailableVideoZoomFactor)")
        debugLog("🔍 DEBUG: Current zoom: \(device.videoZoomFactor)")

        do {
            try device.lockForConfiguration()

            let clampedZoom = max(device.minAvailableVideoZoomFactor,
                                 min(zoomFactor, device.maxAvailableVideoZoomFactor))

            debugLog("🔍 DEBUG: Setting zoom from \(device.videoZoomFactor) to \(clampedZoom)")
            device.videoZoomFactor = clampedZoom
            currentZoomFactor = clampedZoom

            // Update currentLensType based on which lens the virtual device is using
            currentLensType = lensTypeForZoomFactor(clampedZoom, device: device)

            device.unlockForConfiguration()

            debugLog("✅ DEBUG: Zoom set successfully to \(device.videoZoomFactor), lens: \(currentLensType.displayName)")

            let zoomRange = RemoteCmd.ZoomRange(
                minZoom: device.minAvailableVideoZoomFactor,
                maxZoom: device.maxAvailableVideoZoomFactor
            )

            return (clampedZoom, currentLensType, zoomRange)
        } catch let error as NSError {
            debugLog("❌ DEBUG: Error setting zoom: \(error.localizedDescription)")
            throw error
        }
    }

    func getCurrentZoomFactor() async -> CGFloat {
        await onSessionQueue { self.videoDeviceInput?.device.videoZoomFactor ?? 1.0 }
    }

    func getMaxZoomFactor() async -> CGFloat {
        await onSessionQueue { self.videoDeviceInput?.device.maxAvailableVideoZoomFactor ?? 1.0 }
    }

    func getMinZoomFactor() async -> CGFloat {
        await onSessionQueue { self.videoDeviceInput?.device.minAvailableVideoZoomFactor ?? 1.0 }
    }

    // MARK: - Enhanced Lens Switching Methods

    /// Determines which lens is active based on the current zoom factor and switchover points.
    private func lensTypeForZoomFactor(_ zoom: CGFloat, device: AVCaptureDevice) -> CameraLensType {
        let switchOverFactors = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        guard !switchOverFactors.isEmpty else { return .wideAngle }

        if switchOverFactors.count >= 2 && zoom >= switchOverFactors[1] {
            return .telephoto
        } else if zoom >= switchOverFactors[0] {
            return .wideAngle
        } else {
            return .ultraWide
        }
    }

    /// Maps a CameraLensType to the appropriate hardware zoom factor on the current virtual device.
    ///
    /// For builtInTripleCamera with switchOverFactors [2, 6]:
    ///   .ultraWide → 1.0 (base = ultra-wide)
    ///   .wideAngle → 2.0 (first switchover)
    ///   .telephoto → 6.0 (second switchover)
    private func zoomFactorForLensType(_ lensType: CameraLensType, device: AVCaptureDevice) -> CGFloat {
        let switchOverFactors = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }

        switch lensType {
        case .ultraWide:
            // Ultra-wide is the base lens of the virtual device
            return device.minAvailableVideoZoomFactor
        case .wideAngle:
            // Wide-angle is at the first switchover factor
            return switchOverFactors.first ?? 1.0
        case .telephoto:
            // Telephoto is at the last switchover factor
            return switchOverFactors.last ?? switchOverFactors.first ?? 2.0
        case .dualCamera:
            return switchOverFactors.first ?? 2.0
        }
    }

    func switchLens(to lensType: CameraLensType) async throws -> (CameraLensType, [CameraLensType], CGFloat, RemoteCmd.ZoomRange) {
        try await onSessionQueueThrowing { try self.switchLensLocked(to: lensType) }
    }

    private func switchLensLocked(to lensType: CameraLensType) throws -> (CameraLensType, [CameraLensType], CGFloat, RemoteCmd.ZoomRange) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let device = self.videoDeviceInput?.device else {
            throw NSError(domain: "No camera device available", code: 0, userInfo: nil)
        }

        let targetZoom = zoomFactorForLensType(lensType, device: device)
        try device.lockForConfiguration()
        let clampedZoom = max(device.minAvailableVideoZoomFactor,
                             min(targetZoom, device.maxAvailableVideoZoomFactor))
        device.videoZoomFactor = clampedZoom
        currentZoomFactor = clampedZoom
        currentLensType = lensType
        device.unlockForConfiguration()

        let zoomRange = RemoteCmd.ZoomRange(
            minZoom: device.minAvailableVideoZoomFactor,
            maxZoom: device.maxAvailableVideoZoomFactor
        )
        return (lensType, availableLensTypes, currentZoomFactor, zoomRange)
    }

    func getAvailableLensTypes() async -> [CameraLensType] {
        await onSessionQueue { self.availableLensTypes }
    }

    func getCurrentLensType() async -> CameraLensType {
        await onSessionQueue { self.currentLensType }
    }

    func getZoomStops() async -> [CGFloat] {
        await onSessionQueue { self.zoomStops }
    }

    func getWideAngleZoomFactor() async -> CGFloat {
        await onSessionQueue {
            guard let device = self.videoDeviceInput?.device else { return 1.0 }
            return self.wideAngleZoomFactor(for: device)
        }
    }

    /// Applies `orientation` to the video-data and photo output connections and
    /// caches it for still capture. Returns whether the photo connection existed,
    /// so the caller can mirror the original preview-frame refresh timing.
    @discardableResult
    func rotateOutputs(orientation: UIInterfaceOrientation) -> Bool {
        syncOnSessionQueue { rotateOutputsLocked(orientation: orientation) }
    }

    @discardableResult
    private func rotateOutputsLocked(orientation: UIInterfaceOrientation) -> Bool {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        self.orientation = orientation
        let o = OrientationUtils.transform(o: orientation)
        if let videoConnection = self.videoConnection {
            applyCaptureOrientationLocked(o, to: videoConnection)
        }
        if let previewConnection = previewDataOutput.connection(with: .video) {
            applyCaptureOrientationLocked(o, to: previewConnection)
            if isPreviewOutputAttached { applyPreviewOutputSizeLocked() }
        }
        if let photoConnection = self.photoOutput.connection(with: AVMediaType.video) {
            applyCaptureOrientationLocked(o, to: photoConnection)
            return true
        }
        return false
    }

    /// The only place capture-connection orientation is ever written. The
    /// pipeline invariant is that buffers leave the connection upright —
    /// everything downstream (encoders, wire, monitor, Watch, recorder) is
    /// orientation-preserving. iOS sensors are portrait-native and need the
    /// interface-derived rotation; Mac cameras are landscape-native and
    /// already upright, so `appliesInterfaceRotation` is false on Catalyst.
    private func applyCaptureOrientationLocked(_ o: AVCaptureVideoOrientation,
                                               to connection: AVCaptureConnection) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard OrientationUtils.appliesInterfaceRotation,
              connection.isVideoOrientationSupported else { return }
        connection.videoOrientation = o
    }

    /// Chooses the frame-rate range closest to the request. Supported rates
    /// form disjoint ranges (a Mac camera's format may support exactly
    /// 60–60), and a rate outside every range raises an Objective-C exception
    /// that Swift cannot catch — so the answer is always inside a range,
    /// never merely below the maximum. Ties prefer the lower rate (don't
    /// exceed the request unnecessarily); nil when no ranges are reported.
    static func resolveFrameRate(requested: Int,
                                 supportedRanges: [ClosedRange<Double>]) -> (fps: Int, rangeIndex: Int)? {
        let requestedFPS = Double(requested)
        let nearest = supportedRanges.enumerated()
            .map { (index: $0.offset,
                    fps: min(max(requestedFPS, $0.element.lowerBound), $0.element.upperBound)) }
            .min { (abs($0.fps - requestedFPS), $0.fps) < (abs($1.fps - requestedFPS), $1.fps) }
        return nearest.map { (fps: Int($0.fps), rangeIndex: $0.index) }
    }

    func setFrameRate(framerate: Int, videoDevice: AVCaptureDevice) throws {
        let ranges = videoDevice.activeFormat.videoSupportedFrameRateRanges
        guard let resolved = Self.resolveFrameRate(
                requested: framerate,
                supportedRanges: ranges.map { $0.minFrameRate...$0.maxFrameRate }) else {
            return   // no ranges reported: leave the device's defaults alone
        }
        // Clamp the desired duration into the chosen range's OWN CMTimes —
        // never rebuild from integers. A UVC camera's "60 fps" is often
        // 59.99976 (1000000/60000240): an integer 1/60 falls outside the
        // range, which throws on DAL hardware and silently wedges software
        // cameras (OBS stopped delivering frames entirely).
        let range = ranges[resolved.rangeIndex]
        var duration = CMTimeMake(value: 1, timescale: Int32(max(1, resolved.fps)))
        if CMTimeCompare(duration, range.minFrameDuration) < 0 { duration = range.minFrameDuration }
        if CMTimeCompare(duration, range.maxFrameDuration) > 0 { duration = range.maxFrameDuration }

        try videoDevice.lockForConfiguration()
        videoDevice.activeVideoMaxFrameDuration = duration
        videoDevice.activeVideoMinFrameDuration = duration
        videoDevice.unlockForConfiguration()

        let safeFPS = resolved.fps
        if safeFPS != framerate {
            fpsSetting.store(safeFPS, ordering: .relaxed)
            currentVideoFrameRate = VideoFrameRate.selectableCases.last(where: { $0.value <= safeFPS }) ?? .fps30
            onStatusChanged?()
        }
    }

    /// Max FPS supported by the device's *current active format*.
    func maxSupportedFPS(for device: AVCaptureDevice) -> Double {
        device.activeFormat.videoSupportedFrameRateRanges.reduce(30.0) { max($0, $1.maxFrameRate) }
    }

    /// Max FPS across *all* device formats at a given resolution.
    func maxFPSAcrossFormats(for device: AVCaptureDevice, resolution: VideoResolution) -> Double {
        let targetDims = resolution.dimensions
        var result: Double = 30
        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width >= targetDims.width && dims.height >= targetDims.height else { continue }
            for range in format.videoSupportedFrameRateRanges {
                result = max(result, range.maxFrameRate)
            }
        }
        return result
    }

    /// Finds a device format supporting both the target resolution and FPS.
    func findFormat(for device: AVCaptureDevice, resolution: VideoResolution, fps: Double) -> AVCaptureDevice.Format? {
        let targetDims = resolution.dimensions
        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width >= targetDims.width && dims.height >= targetDims.height else { continue }
            if format.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= fps }) {
                return format
            }
        }
        return nil
    }

    // MARK: - Capture Mode (photo vs. video session configuration)

    /// Follows the rig's `currentCameraMode`. Stores the mode even before the
    /// session is set up (setup reads it); once live, reconfigures the session:
    /// Photo and Portrait get the full-sensor `.photo` preset (Portrait adds
    /// depth delivery), Video/Shorts get the selected video format back.
    /// Dedupes, so repeated sets are free.
    func setCaptureMode(_ mode: RecordingMode) {
        sessionQueue.async {
            guard mode != self.captureMode else { return }
            let previous = self.captureMode
            self.captureMode = mode
            guard self.videoDeviceInput?.device != nil else { return }
            self.applyCaptureModeLocked(from: previous)
        }
    }

    /// Reconfigures the session for the stored mode. A real reconfiguration
    /// changes the frame dimensions (16:9 video ↔ 4:3 full sensor) — a scene
    /// cut for the preview encoder, announced like a device swap. Photo ↔
    /// Portrait keeps the photo format and only toggles depth delivery.
    private func applyCaptureModeLocked(from previous: RecordingMode) {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let changed: Bool
        if captureMode.isStill && previous.isStill {
            changed = false
        } else if captureMode.isStill {
            changed = applyPhotoFormatLocked()
        } else {
            changed = setVideoQualityLocked(resolution: currentVideoResolution,
                                            frameRate: currentVideoFrameRate,
                                            isRecording: false) != nil
        }
        applyDepthDeliveryLocked()
        applyDepthPreviewOutputLocked()
        if changed { onDeviceSwapped?() }
    }

    // MARK: - Portrait settings

    /// The rig's Portrait f-number, already clamped. Written only on
    /// sessionQueue; read lock-free from the preview queue (a Float's bit
    /// pattern, so it fits one atomic word).
    private let portraitApertureBits = ManagedAtomic<UInt32>(PortraitPreviewBlur.defaultAperture.bitPattern)

    /// The f-number Portrait's blur uses now. Safe from any queue.
    var portraitAperture: Float {
        Float(bitPattern: portraitApertureBits.load(ordering: .acquiring))
    }

    /// Stores the director's Portrait f-number, clamped into the range the
    /// camera reports. A rig setting: kept across device swaps and mode
    /// changes, so it applies whenever Portrait is next possible.
    func setPortrait(aperture: Float) async {
        await onSessionQueue {
            let clamped = PortraitPreviewBlur.clampedAperture(aperture)
            self.portraitApertureBits.store(clamped.bitPattern, ordering: .releasing)
            self.onStatusChanged?()
        }
    }

    /// The Portrait block of the state reply: present exactly when the active
    /// device supports Portrait.
    private func portraitStateLocked(_ device: AVCaptureDevice) -> PortraitState? {
        guard Self.supportsPortrait(device) else { return nil }
        let range = PortraitPreviewBlur.apertureRange
        return PortraitState(aperture: portraitAperture,
                             minAperture: range.lowerBound, maxAperture: range.upperBound)
    }

    /// Whether a finished still is delivered as the capture file itself. A
    /// Portrait capture that carries depth is: depth and mattes embedded, no
    /// blur in the pixels, native ratio, no re-encode, so Photos draws the
    /// blur and offers its own depth control. Everything else is cropped to
    /// the aspect ratio.
    static func keepsCaptureFile(mode: RecordingMode, hasDepth: Bool) -> Bool {
        mode == .Portrait && hasDepth
    }

    /// Whether `device` can take Portrait stills: it has formats that deliver
    /// depth (dual/triple back cameras, TrueDepth front) and the platform runs
    /// the photo preset (Mac cameras have no depth).
    static func supportsPortrait(_ device: AVCaptureDevice) -> Bool {
        offersPortrait(photoPreset: photoPresetSupported,
                       deliversDepth: device.formats.contains { !$0.supportedDepthDataFormats.isEmpty })
    }

    /// The one gate for Portrait. It decides both what the camera reports
    /// and whether depth capture may turn on, so the feature flag switches
    /// the whole mode off here.
    static func offersPortrait(enabled: Bool = FeatureFlags.ENABLE_PORTRAIT_MODE,
                               photoPreset: Bool, deliversDepth: Bool) -> Bool {
        enabled && photoPreset && deliversDepth
    }

    /// Depth, the person matte and the hair/skin/teeth/glasses mattes (each
    /// where offered) are delivered only in Portrait. Each matte depends on
    /// depth, so they switch on after it and off before it. Turning depth on
    /// can narrow a virtual device's zoom range and photo sizes, so the
    /// format tail re-clamps zoom and the photo ceiling.
    private func applyDepthDeliveryLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let depth = captureMode == .Portrait && photoOutput.isDepthDataDeliverySupported
            && (videoDeviceInput.map { Self.supportsPortrait($0.device) } ?? false)
        let matte = depth && photoOutput.isPortraitEffectsMatteDeliverySupported
        let segmentation = {
            depth ? Self.portraitMatteTypes(available: self.photoOutput.availableSemanticSegmentationMatteTypes) : []
        }
        guard photoOutput.isDepthDataDeliveryEnabled != depth
                || photoOutput.isPortraitEffectsMatteDeliveryEnabled != matte
                || Set(photoOutput.enabledSemanticSegmentationMatteTypes) != Set(segmentation()) else { return }
        captureSession.beginConfiguration()
        if !depth { photoOutput.enabledSemanticSegmentationMatteTypes = [] }
        if !matte { photoOutput.isPortraitEffectsMatteDeliveryEnabled = false }
        photoOutput.isDepthDataDeliveryEnabled = depth
        if matte { photoOutput.isPortraitEffectsMatteDeliveryEnabled = true }
        if depth { photoOutput.enabledSemanticSegmentationMatteTypes = segmentation() }
        captureSession.commitConfiguration()
        // The offered mattes settle with the commit, and a change to them
        // clears the enabled list, so it is checked again once settled.
        if depth, Set(photoOutput.enabledSemanticSegmentationMatteTypes) != Set(segmentation()) {
            photoOutput.enabledSemanticSegmentationMatteTypes = segmentation()
        }
        restoreAfterFormatChangeLocked()
        onStatusChanged?()
    }

    /// The semantic mattes Portrait asks for: hair, skin, teeth and glasses,
    /// narrowed to what the output offers (asking for anything else raises).
    static func portraitMatteTypes(
        available: [AVSemanticSegmentationMatte.MatteType]
    ) -> [AVSemanticSegmentationMatte.MatteType] {
        let wanted: [AVSemanticSegmentationMatte.MatteType] = [.hair, .skin, .teeth, .glasses]
        return wanted.filter(available.contains)
    }

    /// Puts the session on the full-sensor `.photo` preset, keeping the
    /// device's frame rate (`resolveFrameRate` clamps it into the photo
    /// format's own ranges). Where the preset is unavailable the session
    /// keeps the video format and only the photo-output ceiling is
    /// refreshed. Returns whether the session was reconfigured.
    private func applyPhotoFormatLocked() -> Bool {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard Self.photoPresetSupported else {
            updateMaxPhotoDimensionsLocked()
            return false
        }
        guard captureSession.canSetSessionPreset(.photo) else {
            logWarning("photo preset unsupported on this device — keeping the video format for stills")
            return false
        }
        captureSession.beginConfiguration()
        suspendPreviewOutputSizeLocked()
        captureSession.sessionPreset = .photo
        captureSession.commitConfiguration()
        if let device = videoDeviceInput?.device {
            try? setFrameRate(framerate: fpsSetting.load(ordering: .relaxed), videoDevice: device)
        }
        restoreAfterFormatChangeLocked()
        onStatusChanged?()
        return true
    }

    /// The one tail every format/preset change runs: zoom, torch, exposure and
    /// the photo-output ceiling are all reset by AVFoundation on a format
    /// change, so they are restored in a single place.
    private func restoreAfterFormatChangeLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        if let device = videoDeviceInput?.device {
            let savedZoom = currentZoomFactor
            do {
                try device.lockForConfiguration()
                let clampedZoom = max(device.minAvailableVideoZoomFactor,
                                     min(savedZoom, device.maxAvailableVideoZoomFactor))
                device.videoZoomFactor = clampedZoom
                currentZoomFactor = clampedZoom
                device.unlockForConfiguration()
            } catch {
                debugLog("❌ DEBUG: Failed to restore zoom after format change: \(error)")
            }
        }
        applyDesiredTorchLocked()
        applyExposureIntentLocked()
        updateMaxPhotoDimensionsLocked()
        reconcilePreviewOutputLocked()
    }

    // MARK: - Live depth for the preview blur

    /// Streams disparity next to the video while Portrait is on, so the
    /// streamed preview can be blurred like the still (`PortraitPreviewBlur`).
    let depthPreviewOutput = AVCaptureDepthDataOutput()
    /// The newest disparity map, read on the preview lane; nil whenever
    /// `depthPreviewOutput` is detached.
    let liveDepth = LiveDepth()
    private let depthPreviewQueue = DispatchQueue(
        label: "camera depth preview queue", attributes: [], target: nil)

    /// Attaches the depth output exactly while Portrait has depth delivery
    /// on and the session accepts it within its hardware budget; detaches it
    /// and drops the last map otherwise. Runs after every depth-delivery
    /// change. Every AVFoundation set is guarded: a refused one is an
    /// uncatchable exception.
    private func applyDepthPreviewOutputLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        let wanted = captureMode == .Portrait && photoOutput.isDepthDataDeliveryEnabled
        let attached = captureSession.outputs.contains(depthPreviewOutput)
        guard wanted else {
            liveDepth.stop()
            if attached { removeDepthPreviewOutputLocked() }
            return
        }
        guard !attached else { return }
        guard captureSession.canAddOutput(depthPreviewOutput) else {
            logWarning("session refuses a depth data output — the Portrait preview stays sharp")
            return
        }
        depthPreviewOutput.isFilteringEnabled = true
        depthPreviewOutput.alwaysDiscardsLateDepthData = true
        depthPreviewOutput.setDelegate(liveDepth, callbackQueue: depthPreviewQueue)
        captureSession.beginConfiguration()
        captureSession.addOutput(depthPreviewOutput)
        // Pinned to the sensor's landscape orientation; the blur turns the
        // map to match the frame (`PortraitPreviewBlur.depthOrientation`).
        if let connection = depthPreviewOutput.connection(with: .depthData) {
            applyCaptureOrientationLocked(.landscapeRight, to: connection)
        }
        captureSession.commitConfiguration()
        if #available(iOS 16.0, macCatalyst 16.0, *), captureSession.hardwareCost > 1.0 {
            logWarning("depth output exceeds the hardware budget (\(captureSession.hardwareCost)) — the Portrait preview stays sharp")
            return removeDepthPreviewOutputLocked()
        }
        liveDepth.start()
    }

    private func removeDepthPreviewOutputLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        captureSession.beginConfiguration()
        captureSession.removeOutput(depthPreviewOutput)
        captureSession.commitConfiguration()
    }

    // MARK: - Dedicated preview output

    /// Largest size with long edge ≤ `maxLongEdge`, the source's exact aspect
    /// ratio (AVFoundation throws otherwise) and even edges, swapped for
    /// portrait. nil when the source is already that small.
    static func previewOutputDimensions(sourceWidth: Int, sourceHeight: Int,
                                        portrait: Bool, maxLongEdge: Int) -> (width: Int, height: Int)? {
        guard sourceWidth > 0, sourceHeight > 0, maxLongEdge > 0 else { return nil }
        let divisor = gcd(sourceWidth, sourceHeight)
        let unitWidth = sourceWidth / divisor
        let unitHeight = sourceHeight / divisor
        var steps = min(maxLongEdge, max(sourceWidth, sourceHeight)) / max(unitWidth, unitHeight)
        if (unitWidth % 2 != 0 || unitHeight % 2 != 0) && steps % 2 != 0 { steps -= 1 }
        let width = steps * unitWidth
        let height = steps * unitHeight
        guard width >= 2, height >= 2, width * height < sourceWidth * sourceHeight else { return nil }
        return portrait ? (height, width) : (width, height)
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }

    func hardwareCostSnapshot() -> Float {
        syncOnSessionQueue {
            if #available(iOS 16.0, macCatalyst 16.0, *) { return captureSession.hardwareCost }
            return 0
        }
    }

    /// The one place that decides whether the second output exists: attached
    /// when the format is larger than the preview, the session accepts it and
    /// `hardwareCost` ≤ 1.0 (above, the session cannot run); detached
    /// otherwise. Runs at setup and after every format or device change.
    /// The sensor pipeline produces 4:2:0. BGRA is a conversion of every frame
    /// at about 2.6x the memory traffic (TN3121), which the encoders then
    /// convert back; both outputs ask for 4:2:0 so nothing converts. Full
    /// range first: the Watch VP9 path is full range end to end. nil leaves
    /// the device's own default.
    static func capturePixelFormat(available: [OSType]) -> OSType? {
        [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            .first(where: available.contains)
    }

    private func pixelFormatSettings(for output: AVCaptureVideoDataOutput) -> [String: Any] {
        guard let format = Self.capturePixelFormat(available: output.availableVideoPixelFormatTypes) else { return [:] }
        return [kCVPixelBufferPixelFormatTypeKey as String: Int(format)]
    }

    private func reconcilePreviewOutputLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        videoDataOutput.videoSettings = pixelFormatSettings(for: videoDataOutput)
        guard #available(iOS 16.0, macCatalyst 16.0, *) else { return }
        guard let device = videoDeviceInput?.device,
              previewOutputDimensionsLocked(for: device) != nil else {
            return detachPreviewOutputLocked()
        }
        if !captureSession.outputs.contains(previewDataOutput) {
            guard captureSession.canAddOutput(previewDataOutput) else {
                logWarning("session refuses a second video data output — preview reads the recording output")
                return detachPreviewOutputLocked()
            }
            captureSession.beginConfiguration()
            captureSession.addOutput(previewDataOutput)
            if let connection = previewDataOutput.connection(with: .video) {
                applyCaptureOrientationLocked(OrientationUtils.transform(o: orientation), to: connection)
            }
            captureSession.commitConfiguration()
        }
        let cost = captureSession.hardwareCost
        guard cost <= 1.0 else {
            logWarning("two video data outputs exceed the hardware budget (\(cost)) — preview reads the recording output")
            return detachPreviewOutputLocked()
        }
        applyPreviewOutputSizeLocked()
        previewOutputAttached.store(true, ordering: .releasing)
    }

    private func detachPreviewOutputLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        previewOutputAttached.store(false, ordering: .releasing)
        clearPreviewOutputSizeLocked()
        guard captureSession.outputs.contains(previewDataOutput) else { return }
        captureSession.beginConfiguration()
        captureSession.removeOutput(previewDataOutput)
        captureSession.commitConfiguration()
    }

    /// Before a format, preset or device change: a size larger than the
    /// incoming format makes AVFoundation throw. Reconciled after the commit.
    private func suspendPreviewOutputSizeLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        previewOutputAttached.store(false, ordering: .releasing)
        clearPreviewOutputSizeLocked()
    }

    /// Computed from the live format and orientation every time: a
    /// disagreement with either is an uncatchable exception.
    private func applyPreviewOutputSizeLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard #available(iOS 16.0, macCatalyst 16.0, *),
              let device = videoDeviceInput?.device,
              let dims = previewOutputDimensionsLocked(for: device) else {
            return clearPreviewOutputSizeLocked()
        }
        debugLog("preview output \(dims.width)x\(dims.height) for \(device.localizedName)")
        var settings = pixelFormatSettings(for: previewDataOutput)
        settings[kCVPixelBufferWidthKey as String] = dims.width
        settings[kCVPixelBufferHeightKey as String] = dims.height
        previewDataOutput.videoSettings = settings
    }

    private func clearPreviewOutputSizeLocked() {
        previewDataOutput.videoSettings = pixelFormatSettings(for: previewDataOutput)
    }

    private func previewOutputDimensionsLocked(for device: AVCaptureDevice) -> (width: Int, height: Int)? {
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        // A Mac connection reports `.portrait` while delivering landscape
        // buffers: orientation counts only where the app applies it.
        let connection = previewDataOutput.connection(with: .video)
        let rotated = OrientationUtils.appliesInterfaceRotation && connection?.isVideoOrientationSupported == true
        let portrait = rotated && (connection?.videoOrientation == .portrait || connection?.videoOrientation == .portraitUpsideDown)
        return Self.previewOutputDimensions(sourceWidth: Int(dims.width), sourceHeight: Int(dims.height),
                                            portrait: portrait, maxLongEdge: previewLongEdge)
    }

    /// The format a fresh session starts on: HEIC where the hardware encodes
    /// it (Apple's own default — half the bytes of JPEG at equal quality, and
    /// the HDR gain map rides natively), JPEG otherwise. A director's
    /// SetPhotoQuality still overrides it.
    static func defaultPhotoFormat(hevcAvailable: Bool) -> PhotoFormat {
        hevcAvailable ? .heif : .jpeg
    }

    /// Portrait stills cap at 24MP: quality prioritization with depth on
    /// delivers 24MP captures with depth (Apple, WWDC26 camera lab).
    static let portraitMaxPhotoPixels: Int64 = 25_000_000

    /// The photo size to ask for, always one of the format's own sizes (an
    /// unsupported size raises an uncatchable exception): the largest, or
    /// with depth on the largest within `portraitMaxPhotoPixels`, or the
    /// smallest when every size is over it.
    static func maxPhotoDimensions(supported: [CMVideoDimensions], depthEnabled: Bool) -> CMVideoDimensions? {
        let pixels = { (d: CMVideoDimensions) in Int64(d.width) * Int64(d.height) }
        let largest = { (dims: [CMVideoDimensions]) in dims.max(by: { pixels($0) < pixels($1) }) }
        guard depthEnabled else { return largest(supported) }
        return largest(supported.filter { pixels($0) <= portraitMaxPhotoPixels })
            ?? supported.min(by: { pixels($0) < pixels($1) })
    }

    /// Single point that keeps the photo output asking for everything the
    /// ACTIVE format can produce (12/24/48MP on modern iPhones). Must run
    /// after the configuration commit — `activeFormat` settles there.
    private func updateMaxPhotoDimensionsLocked() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard let device = videoDeviceInput?.device else { return }
        if #available(iOS 16.0, macCatalyst 16.0, *) {
            guard let dims = Self.maxPhotoDimensions(
                supported: device.activeFormat.supportedMaxPhotoDimensions,
                depthEnabled: photoOutput.isDepthDataDeliveryEnabled) else { return }
            photoOutput.maxPhotoDimensions = dims
        }
    }

    func setVideoQuality(resolution: VideoResolution, frameRate: VideoFrameRate, isRecording: Bool) async -> (VideoResolution, VideoFrameRate)? {
        await onSessionQueue { self.setVideoQualityLocked(resolution: resolution, frameRate: frameRate, isRecording: isRecording) }
    }

    /// Applies the selected video quality. In photo mode the session stays on
    /// the photo format: the selection is recorded and echoed, and applied
    /// when the mode flips to video (`applyCaptureModeLocked`).
    private func setVideoQualityLocked(resolution: VideoResolution, frameRate: VideoFrameRate, isRecording: Bool) -> (VideoResolution, VideoFrameRate)? {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        guard !isRecording else { return nil }
        guard let device = videoDeviceInput?.device else { return nil }

        guard !captureMode.isStill else {
            currentVideoResolution = resolution
            currentVideoFrameRate = frameRate
            fpsSetting.store(frameRate.value, ordering: .relaxed)
            onStatusChanged?()
            return (resolution, frameRate)
        }

        captureSession.beginConfiguration()
        suspendPreviewOutputSizeLocked()

        var appliedFrameRate = frameRate

        if let format = findFormat(for: device, resolution: resolution, fps: Double(frameRate.value)) {
            captureSession.sessionPreset = .inputPriority
            do {
                try device.lockForConfiguration()
                device.activeFormat = format
                device.unlockForConfiguration()
            } catch {
                captureSession.commitConfiguration()
                return nil
            }
        } else {
            guard captureSession.canSetSessionPreset(resolution.sessionPreset) else {
                captureSession.commitConfiguration()
                return nil
            }
            captureSession.sessionPreset = resolution.sessionPreset
            let maxFPS = Int(maxSupportedFPS(for: device))
            appliedFrameRate = VideoFrameRate.selectableCases
                .filter { $0.value <= maxFPS }
                .last ?? .fps30
        }

        do {
            try setFrameRate(framerate: appliedFrameRate.value, videoDevice: device)
        } catch {
            captureSession.commitConfiguration()
            return nil
        }
        captureSession.commitConfiguration()

        restoreAfterFormatChangeLocked()

        currentVideoResolution = resolution
        currentVideoFrameRate = appliedFrameRate
        fpsSetting.store(appliedFrameRate.value, ordering: .relaxed)
        onStatusChanged?()

        return (resolution, appliedFrameRate)
    }

    // MARK: - Aspect Ratio Methods

    func setAspectRatio(_ ratio: AspectRatio) async -> AspectRatio {
        await onSessionQueue {
            self.currentAspectRatio = ratio
            self.onStatusChanged?()
            return ratio
        }
    }

    /// Aspect ratio for callers outside the session queue (the photo-capture
    /// callback and the pipeline's record-start snapshot).
    func currentAspectRatioValue() -> AspectRatio {
        syncOnSessionQueue { currentAspectRatio }
    }

    /// Computes a centered crop rect for the given aspect ratio within source dimensions.
    /// Returns nil if the source already matches the target ratio.
    static func cropRect(sourceWidth: CGFloat, sourceHeight: CGFloat, aspectRatio: AspectRatio) -> CGRect? {
        let isLandscape = sourceWidth > sourceHeight
        let targetRatio = isLandscape ? aspectRatio.widthToHeight : (1.0 / aspectRatio.widthToHeight)
        let currentRatio = sourceWidth / sourceHeight

        if abs(currentRatio - targetRatio) < 0.01 {
            return nil // Already matches
        } else if currentRatio > targetRatio {
            let newWidth = sourceHeight * targetRatio
            return CGRect(x: (sourceWidth - newWidth) / 2, y: 0, width: newWidth, height: sourceHeight)
        } else {
            let newHeight = sourceWidth / targetRatio
            return CGRect(x: 0, y: (sourceHeight - newHeight) / 2, width: sourceWidth, height: newHeight)
        }
    }

    /// Crops photo data to the selected aspect ratio via ImageIO: the crop
    /// runs in sensor space (the EXIF orientation tag rides along untouched),
    /// the container type is preserved (HEIC stays HEIC), the metadata
    /// travels, and the one unavoidable re-encode is explicit. Returns the
    /// data unchanged when the ratio already matches.
    static func cropPhotoData(_ data: Data, to aspectRatio: AspectRatio) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            debugLog("cropPhotoData: failed to decode photo data (\(data.count) bytes)")
            return nil
        }

        guard let rect = cropRect(
            sourceWidth: CGFloat(cgImage.width),
            sourceHeight: CGFloat(cgImage.height),
            aspectRatio: aspectRatio
        ) else { return data }

        guard let croppedCG = cgImage.cropping(to: rect) else {
            debugLog("cropPhotoData: cgImage.cropping failed for rect \(rect)")
            return nil
        }

        return encode(croppedCG, like: source, type: type)
    }

    /// Encodes `image` into `type` with `source`'s metadata, EXIF pixel
    /// dimensions rewritten to the image's size.
    private static func encode(_ image: CGImage, like source: CGImageSource, type: CFString) -> Data? {
        let properties = destinationProperties(
            of: source, croppedWidth: image.width, croppedHeight: image.height)
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, type, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            debugLog("encode: CGImageDestinationFinalize failed")
            return nil
        }
        return output as Data
    }

    /// The source image's properties carried onto the cropped destination:
    /// EXIF pixel dimensions rewritten to the crop, encode quality pinned.
    private static func destinationProperties(
        of source: CGImageSource, croppedWidth: Int, croppedHeight: Int
    ) -> [CFString: Any] {
        let original = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any]) ?? [:]
        let withQuality = original.merging(
            [kCGImageDestinationLossyCompressionQuality: 0.95]) { _, new in new }
        guard let exif = original[kCGImagePropertyExifDictionary] as? [CFString: Any] else {
            return withQuality
        }
        let croppedExif = exif.merging(
            [kCGImagePropertyExifPixelXDimension: croppedWidth,
             kCGImagePropertyExifPixelYDimension: croppedHeight]) { _, new in new }
        return withQuality.merging(
            [kCGImagePropertyExifDictionary: croppedExif]) { _, new in new }
    }

    func setPhotoQuality(format: PhotoFormat, hdrMode: HDRMode) async -> (PhotoFormat, HDRMode)? {
        await onSessionQueue {
            if format == .heif {
                guard self.photoOutput.availablePhotoCodecTypes.contains(.hevc) else { return nil }
            }

            self.currentPhotoFormat = format
            self.currentHDRMode = hdrMode
            self.onStatusChanged?()
            return (format, hdrMode)
        }
    }

    /// Per-shot settings: the template's flash, the output's full photo
    /// dimensions, and always `.quality` processing — a remote shutter has
    /// no shot-to-shot latency budget to protect.
    func cloneCameraSettings(_ settings: AVCapturePhotoSettings) -> AVCapturePhotoSettings {
        let newSettings: AVCapturePhotoSettings
        if currentPhotoFormat == .heif && photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            newSettings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            newSettings = AVCapturePhotoSettings()
        }
        newSettings.flashMode = settings.flashMode
        if #available(iOS 16.0, macCatalyst 16.0, *) {
            newSettings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        } else {
            newSettings.isHighResolutionPhotoEnabled = settings.isHighResolutionPhotoEnabled
        }
        newSettings.photoQualityPrioritization = .quality
        if photoOutput.isDepthDataDeliveryEnabled {
            // Everything the output delivers is embedded in the file, which
            // is the Portrait still.
            newSettings.isDepthDataDeliveryEnabled = true
            newSettings.embedsDepthDataInPhoto = true
            newSettings.isPortraitEffectsMatteDeliveryEnabled = photoOutput.isPortraitEffectsMatteDeliveryEnabled
            newSettings.embedsPortraitEffectsMatteInPhoto = true
            newSettings.enabledSemanticSegmentationMatteTypes = photoOutput.enabledSemanticSegmentationMatteTypes
            newSettings.embedsSemanticSegmentationMattesInPhoto = true
        }
        return newSettings
    }

    func takePicture(_ sendMediaToRemote: Bool) {
        // Clone the settings where they live (sessionQueue), then keep the
        // capture initiation on main exactly as before.
        sessionQueue.async {
            let cameraSettings = self.cloneCameraSettings(self.cameraSettings)
            OperationQueue.main.addOperation {
                self.photoOutput.capturePhoto(with: cameraSettings, delegate: self)
            }
        }
    }

    public func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error != nil {
            onPicture?(nil, error!)
            return
        }
        guard let photoData = photo.fileDataRepresentation() else {
            return
        }
        // Delivered on an AVFoundation callback queue; mode and aspect are
        // read through the session queue. A Portrait still is the capture
        // file itself. Otherwise any ratio other than the still's own is a
        // crop of the full capture; a failed crop delivers the full frame.
        let (mode, aspectRatio) = syncOnSessionQueue { (captureMode, currentAspectRatio) }
        if Self.keepsCaptureFile(mode: mode, hasDepth: photo.depthData != nil) {
            onPicture?(photoData, nil)
            return
        }
        onPicture?(Self.cropPhotoData(photoData, to: aspectRatio) ?? photoData, nil)
    }
}
