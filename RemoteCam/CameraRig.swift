//
//  CameraRig.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

import Atomics
import Foundation
import AVFoundation
import UIKit

/**
Default fps, it would be neat if we would adjust this based on network conditions.
Atomic: written on the engine's session queue (frame-rate changes), read
per-frame on the preview lane by the frame streamer.
*/
let fpsSetting = ManagedAtomic(30)

/**
 The camera device, as one non-UI object: owns the capture stack
 (`CaptureEngine` + `RecordingPipeline` + `FrameStreamingCoordinator`), the
 screen's view model, and the countdown chime/torch — and is the production
 `CameraControlling` conformer handed to the actor system. The view-controller
 shell (`CameraHostController`) owns navigation, permissions UI and lifecycle,
 and reaches back in through the closure seams below.

 `@unchecked Sendable`: state is confined to the capture queues, and the
 synchronous cross-thread members are lock-boxed (see `CameraControlling`).
 */
final class CameraRig: @unchecked Sendable {

    /// Owns the capture session, still-photo capture and all camera configuration.
    let engine = CaptureEngine()

    /// Owns the asset writer, recording state machine and per-frame writing.
    lazy var pipeline = RecordingPipeline(engine: engine)

    /// The capture session's sample-buffer delegate: routes frames to the
    /// preview streamers and, while recording, to the pipeline. The providers
    /// read state owned here; the sink captures the actor ref, not the rig.
    lazy var streamingCoordinator = FrameStreamingCoordinator(
        engine: engine,
        pipeline: pipeline,
        orientationProvider: { [weak self] in self?.orientation ?? .portrait },
        isWatchRemoteMode: { [weak self] in self?.isWatchRemoteMode ?? false },
        frameSink: { [frameSender] frame in frameSender.send(frame) },
        frameCreditAvailable: { [frameSender] in frameSender.hasCredit() },
        takePeerKeyframeRequest: { [frameSender] in frameSender.takeKeyframeRequest() })

    var isRecording: Bool { pipeline.isRecording || (dualCamera.value?.isRecording ?? false) }

    /// Both cameras at once, while that mode is on (`DualCamera`). The
    /// engine's session is suspended for as long as this is set.
    let dualCamera = Locked<DualCamera?>(nil)
    /// The preview pacing the single camera ran at, restored when it returns.
    private let singleCameraFPS = ManagedAtomic(30)
    /// The last preview tier the director asked for, so whichever camera
    /// streams next starts at it.
    private let lastStreamProfile = Locked<StreamProfile?>(nil)

    /// Orientation used for the preview and the frame streamer. The engine
    /// keeps its own copy for the output/photo connections (kept in sync here).
    /// Atomic: written on main (rotation), read per-frame on the preview lane.
    private let orientationShared = ManagedAtomic(UIInterfaceOrientation.portrait)
    var orientation: UIInterfaceOrientation {
        get { orientationShared.load(ordering: .relaxed) }
        set { orientationShared.store(newValue, ordering: .relaxed) }
    }

    /// Whether `startCameraOnce` has published the session (guards rotation).
    /// Atomic: written on main, read on the actor mailbox (toggleCamera).
    private let sessionPublished = ManagedAtomic(false)

    let session: SessionCoordinator
    let frameSender: FrameSender

    /// When true, this camera is controlled by an Apple Watch via WCSession.
    /// Suppresses peer-session actor messages (BecomeCamera/UnbecomeCamera).
    var isWatchRemoteMode = false

    /// One view model drives the whole SwiftUI screen: preview session,
    /// recording badge/timer, spinner, countdown, status and transfer overlays.
    let cameraViewModel = CameraViewModel()

    // MARK: - Sound Manager for Countdown Chimes
    let cameraSoundManager = SoundManager()

    // MARK: - Countdown Torch
    let countdownTorch = CameraCountdownTorch()

    /// Atomic: written on the actor mailbox (mode changes) and main
    /// (recording chrome), read wherever the status overlay updates.
    private let currentCameraModeShared = ManagedAtomic(RecordingMode.Photo)
    /// The capture mode, mirrored to the engine on every write: the session
    /// configuration follows it (photo = full-sensor photo format, video =
    /// the selected video format). The engine dedupes repeated sets.
    var currentCameraMode: RecordingMode {
        get { currentCameraModeShared.load(ordering: .relaxed) }
        set {
            currentCameraModeShared.store(newValue, ordering: .relaxed)
            engine.setCaptureMode(newValue)
        }
    }

    // MARK: - Shell seams

    /// Hide/show the navigation bar for recording/idle mode. Main thread.
    var setNavigationBarHidden: ((Bool) -> Void)?
    /// Leave the camera screen (peer refused the role, etc.). Main thread.
    var onExit: (() -> Void)?
    /// A recording was refused because microphone access is off. Main thread.
    var onMicrophoneDenied: (() -> Void)?

    /// Persisted local-preview preference (on / standby). One store, written by
    /// both the local toggle and the remote command.
    private let previewModeStore = CameraPreviewModeStore()

    init(session: SessionCoordinator, frameSender: FrameSender) {
        self.session = session
        self.frameSender = frameSender
        // Seed the screen with the persisted preference so a relaunch honors the
        // last choice (default: preview on).
        cameraViewModel.previewMode = previewModeStore.load()
        wireCallbacks()
    }

    // MARK: - Preview mode (CameraControlling)

    /// Applies + persists the local-preview mode. Only touches the on-screen
    /// preview (via the view model); the capture session and the monitor frame
    /// stream are deliberately untouched.
    func setPreviewMode(_ mode: CameraPreviewMode) async {
        previewModeStore.save(mode)
        cameraViewModel.setPreviewMode(mode)
    }

    func currentPreviewMode() async -> CameraPreviewMode {
        previewModeStore.load()
    }

    /// Bridges the non-UI engine/pipeline back to the actor system and the screen.
    private func wireCallbacks() {
        // A device swap is a hard scene cut that the VP9 encoder cannot see, so it
        // would keep predicting from the old camera's frames. Force the next
        // preview frame to stand on its own.
        engine.onDeviceSwapped = { [frameSender] in
            StreamLog.encode.info("camera device swapped — forcing a keyframe")
            frameSender.requestKeyframe()
        }

        // Captures the session ref (not self) so an in-flight capture still
        // reaches the actor if the rig deallocates before the delegate fires.
        engine.onPicture = { [session] pic, error in
            if let error {
                session ! UICmd.OnPicture(sender: nil, error: error)
            } else if let pic {
                session ! UICmd.OnPicture(sender: nil, pic: pic)
            }
        }
        engine.onStatusChanged = { [weak self] in
            self?.updateCameraStatus()
        }
        // Captures the session ref (not self) so recording acks/responses still
        // reach the actor if the rig deallocates mid-recording.
        pipeline.sendMessage = { [session] msg in
            session ! msg
        }
        pipeline.onRecordingStarted = { [weak self] startTime in
            self?.cameraViewModel.recordingStartTime = startTime
            self?.cameraViewModel.isRecordingTimerActive = true
        }
        pipeline.onRecordingStopped = { [weak self] in
            self?.cameraViewModel.recordingStartTime = nil
            self?.cameraViewModel.isRecordingTimerActive = false
        }
        pipeline.onModeChanged = { [weak self] idle in
            if idle {
                self?.configureIdleMode()
            } else {
                self?.configureVideoModeRecording()
            }
        }
        pipeline.onError = { message in
            showError(message)
        }
        pipeline.onPhotosAccessDenied = { [weak self] in
            self?.onPhotosAccessDenied?()
        }
        // A capture interruption (lock, home, phone call, camera stolen by
        // another app) means the device CANNOT keep capturing — "recording
        // through it" would freeze the file mid-write and gamble the footage.
        // Finalize + save NOW, at the layer that owns the writer; the
        // background task buys the writer the seconds it needs. The pipeline's
        // stop path tells the coordinator, whose state settles to idle and
        // reports the new truth to any linked remote.
        engine.onSessionInterrupted = { [weak self] in
            guard let self else { return }
            // The hardware preview encoder dies with the capture session —
            // drop it now so post-wake frames rebuild fresh.
            self.streamingCoordinator.handleCaptureInterruption()
            var token: UIBackgroundTaskIdentifier = .invalid
            token = UIApplication.shared.beginBackgroundTask {
                UIApplication.shared.endBackgroundTask(token)
            }
            // Unconditional: the pipeline no-ops when idle, CANCELS an
            // arming start (its ready edge died with the capture session),
            // and finalizes a rolling take. No cross-queue flag peeking.
            self.pipeline.stopRecording(false)
            // The finalize + Photos save settle well inside this window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                if token != .invalid { UIApplication.shared.endBackgroundTask(token) }
            }
        }
        // The exposure policy caps a long shutter at the frame duration while
        // a clip is rolling; recording truth lives here, not in the engine.
        engine.isRecordingProvider = { [weak self] in self?.isRecording ?? false }
        engine.onCameraDevicesChanged = { [weak self] in
            // Hot-plug (fires on the session queue): refresh the picker and,
            // when a monitor is connected, re-advertise capabilities.
            Task { [weak self] in
                guard let self else { return }
                await self.refreshCameraDeviceList()
                if !self.isWatchRemoteMode {
                    self.session ! RemoteCmd.RequestCameraCapabilities()
                }
            }
        }
    }

    // MARK: - First-frame watchdog

    /// A camera can be connected yet never deliver a frame (suspended
    /// clamshell built-in, stalled virtual camera). Without a watchdog that
    /// is an infinite spinner with no error. Armed after every session start
    /// and device switch; on stall it falls back to the next healthy device
    /// once, then surfaces an error.
    private let watchdogGeneration = ManagedAtomic(0)
    private static let firstFrameTimeout: TimeInterval = 5

    func armFirstFrameWatchdog(allowFallback: Bool = true) {
        let generation = watchdogGeneration.wrappingIncrementThenLoad(ordering: .relaxed)
        let armedAt = Date().timeIntervalSinceReferenceDate
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + Self.firstFrameTimeout
        ) { [weak self] in
            guard let self,
                  self.watchdogGeneration.load(ordering: .relaxed) == generation,
                  self.streamingCoordinator.lastVideoFrameAt < armedAt else { return }
            self.handleFrameStall(allowFallback: allowFallback)
        }
    }

    /// Cancels any armed watchdog (screen teardown, or the engine lending
    /// its cameras out).
    func disarmFirstFrameWatchdog() {
        watchdogGeneration.wrappingIncrement(ordering: .relaxed)
    }

    private func handleFrameStall(allowFallback: Bool) {
        Task { [weak self] in
            guard let self else { return }
            let current = await self.currentCameraDevice()
            debugLog("CameraRig: no frames from \(current?.localizedName ?? "unknown camera") within \(Self.firstFrameTimeout)s")
            let devices = await self.availableCameraDevices()
            let next = devices.first { !$0.isSuspended && $0.uniqueID != current?.uniqueID }
            guard allowFallback, let next,
                  (try? await self.selectCameraDevice(uniqueID: next.uniqueID)) != nil else {
                showError(NSLocalizedString("Camera is not delivering video", comment: ""))
                return
            }
            debugLog("CameraRig: fell back to \(next.localizedName)")
            // A session that started on the dead source can stay wedged
            // (running, valid graph, no buffers) — bounce it to revive
            // delivery on the fallback device.
            self.engine.restartSession()
            // One fallback attempt per stall — a second stall is an error.
            self.armFirstFrameWatchdog(allowFallback: false)
            if !self.isWatchRemoteMode {
                self.session ! RemoteCmd.RequestCameraCapabilities()
            }
        }
    }

    // MARK: - Local camera-device picker

    /// Publishes the selectable-device list + active device on the view model
    /// (drives the camera screen's picker chrome).
    func refreshCameraDeviceList() async {
        let devices = await engine.availableCameraDevices()
        let active = await engine.currentCameraDevice()
        cameraViewModel.updateCameraDevices(devices, activeID: active?.uniqueID)
    }

    /// Device selection from the camera screen's own picker: switches the
    /// device, confirms frames actually flow, then pushes fresh capabilities
    /// to a connected monitor so its controls stay in sync. A camera that
    /// accepts the swap but never delivers gets a visible error (the
    /// watchdog restores a working device underneath).
    func selectCameraDeviceLocally(uniqueID: String) {
        Task { [weak self] in
            guard let self, self.dualCamera.value == nil else { return }
            guard let result = try? await self.selectCameraDevice(uniqueID: uniqueID) else { return }
            if await !self.awaitFrameDelivery(timeout: Self.frameConfirmTimeout) {
                showError(String(
                    format: NSLocalizedString("%@ is not delivering video", comment: "dead camera"),
                    result.device.localizedName))
            }
            if !self.isWatchRemoteMode {
                // The coordinator's camera state answers this by broadcasting
                // capabilities — the same path a monitor's request takes.
                self.session ! RemoteCmd.RequestCameraCapabilities()
            }
        }
    }

    /// Shorter than the watchdog (5s), longer than any healthy camera's
    /// first frame (Continuity ≈ 2.6s measured).
    static let frameConfirmTimeout: TimeInterval = 4

    /// Photos-library access denied while saving a finished video. Main thread.
    var onPhotosAccessDenied: (() -> Void)?

    // MARK: - Lifecycle (driven by the shell)

    private var didInitializeCamera = false

    /// Configures and starts the capture session once (on the engine's session
    /// queue); safe to call on every appearance. The busy spinner shows while
    /// the engine works.
    ///
    /// AVCam's ordering: the preview layer attaches to the (idle) session
    /// BEFORE configuration, so the first rendered frame IS session start.
    /// Attaching after `startRunning` mutates a live graph — trivial on an
    /// iPhone, but a slow renegotiation on Mac hardware (UVC/Continuity),
    /// which made the Mac preview lag iOS by seconds.
    func startCameraOnce() {
        guard !didInitializeCamera else { return }
        didInitializeCamera = true
        cameraViewModel.isBusy = true
        cameraViewModel.previewSession = engine.captureSession
        // Next main tick: the SwiftUI pass attaching the layer lands first,
        // preserving AVCam's attach → configure → start happens-before.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.engine.setupCamera(sampleBufferDelegate: self.streamingCoordinator) { [weak self] hasCamera in
                // Completion arrives on main.
                guard let self = self else { return }
                self.cameraViewModel.isBusy = false
                guard hasCamera else {
                    self.cameraViewModel.previewSession = nil
                    return
                }
                self.sessionPublished.store(true, ordering: .releasing)
                self.rotateCameraToOrientation(orientation: self.orientation)
                self.armFirstFrameWatchdog()
                Task { await self.refreshCameraDeviceList() }
            }
        }
    }

    /// Stops the capture session (screen teardown).
    ///
    /// Invariant: the capture stack is never torn down with an open writer.
    /// A recording that is still rolling here (a disconnect popped the screen)
    /// is finalized and saved first — otherwise stopping the session starves
    /// the writer and the clip is silently destroyed.
    func stopSession() {
        if pipeline.isRecording {
            pipeline.stopRecording(false)
        }
        if let dual = takeDualCamera() {
            dual.shutDownNow()
            session.transportShared.value?.closeLane(DualCamera.frontLane)
            fpsSetting.store(singleCameraFPS.load(ordering: .relaxed), ordering: .relaxed)
        }
        disarmFirstFrameWatchdog()
        engine.stopSession()
        cameraViewModel.updateExposureReadout(nil)
    }

    /// Rotates the preview connection (via the published orientation) and the
    /// engine's output/photo connections (cached there for still capture).
    /// Callable from main (rotation) or the actor mailbox (toggleCamera).
    func rotateCameraToOrientation(orientation: UIInterfaceOrientation) {
        // Rotation is meaningless until setupCamera has published the session.
        guard sessionPublished.load(ordering: .acquiring) else { return }
        let videoOrientation = OrientationUtils.transform(o: orientation)
        DispatchQueue.main.async {
            // @Published — main thread only.
            self.cameraViewModel.previewVideoOrientation = videoOrientation
        }
        if let dual = dualCamera.value {
            dual.capture.rotate(to: orientation)
        } else {
            _ = engine.rotateOutputs(orientation: orientation)
        }
    }

    // MARK: - Modes

    func configureIdleMode() {
        cameraViewModel.isRecordingIndicatorVisible = false
        // Deliberately NOT touching isAwaitingRemoteReconnect: the chip
        // states "no remote linked", which survives a stop — only the
        // coordinator's drop/rebind pair writes that fact.
        setNavigationBarHidden?(false)
        updateCameraStatus()
    }

    func configureVideoModeRecording() {
        cameraViewModel.isRecordingIndicatorVisible = true
        setNavigationBarHidden?(true)
        currentCameraMode = .Video
        updateCameraStatus()
    }

    func updateCameraStatus() {
        let (resolution, frameRate, photoFormat, hdrMode) = engine.statusSnapshot()
        cameraViewModel.updateStatus(
            mode: currentCameraMode,
            resolution: resolution,
            frameRate: frameRate,
            photoFormat: photoFormat,
            hdrMode: hdrMode)
    }

    // MARK: - Countdown chime / torch

    func playCountdownChime(remaining: Int) {
        if remaining == 2 {
            cameraSoundManager.playBeepSound(.fast)
            countdownTorch.startStrobe(device: engine.currentDevice())
        } else if remaining > 2 {
            cameraSoundManager.playBeepSound(.slow)
            countdownTorch.blinkOnce(device: engine.currentDevice())
        }
    }

    /// Turns the torch off for good (screen teardown). Clears the user's intent so the
    /// torch doesn't silently come back when the camera is next configured.
    func ensureTorchOff() {
        engine.clearTorchIntent()
        countdownTorch.stop(device: engine.currentDevice())
        engine.applyDesiredTorch()
    }

    /// Called at the end/cancel of a self-timer countdown: stops the strobe and returns
    /// the torch to whatever the user actually wanted, instead of forcing it off. Keeps
    /// the Watch in sync since the phone changed torch state on its own.
    func restoreTorchAfterCountdown() {
        countdownTorch.stop(device: engine.currentDevice())
        engine.applyDesiredTorch()
        syncTorchToWatch()
    }

    /// Restores the user's torch intent after the capture pipeline reconfigures
    /// (iOS can drop the torch during rotation) and re-syncs the Watch.
    func restoreTorchAfterRotation() {
        if let dual = dualCamera.value {
            // The torch is the back camera's while both run; the engine's
            // intent is off and must not be applied over it.
            dual.capture.restoreTorch()
            return
        }
        engine.applyDesiredTorch()
        syncTorchToWatch()
    }

    /// Pushes a fresh state snapshot to the Watch after the phone changes torch on its own
    /// (rotation, timer), so the Watch's torch indicator never goes stale. No-op outside
    /// Watch Remote mode.
    func syncTorchToWatch() {
        guard isWatchRemoteMode else { return }
        WatchSessionManager.shared.cameraController?.pushCurrentState()
    }
}

// MARK: - CameraControlling (production implementation)

extension CameraRig: CameraControlling {

    func isTorchActive() async -> Bool {
        await engine.isTorchActive()
    }

    func currentFlashMode() async -> AVCaptureDevice.FlashMode {
        await engine.currentFlashModeValue()
    }

    // The session's camera states drive the camera through this surface; the
    // thin wrappers route calls to the engine/pipeline, which own the capture
    // session, recording, and all configuration concerns.

    func toggleCamera() async throws -> (AVCaptureDevice.FlashMode?, AVCaptureDevice.Position) {
        let orientation = self.orientation
        defer {
            // Rotate the preview to match the newly rotated output connections
            // (also after a failed toggle, matching the previous behavior).
            rotateCameraToOrientation(orientation: orientation)
        }
        let result = try await engine.toggleCamera(orientation: orientation)
        armFirstFrameWatchdog()
        await refreshCameraDeviceList()   // keep the local picker's checkmark honest
        return result
    }

    func availableCameraDevices() async -> [CameraDeviceDescriptor] {
        await engine.availableCameraDevices()
    }

    func awaitFrameDelivery(timeout: TimeInterval) async -> Bool {
        let since = Date().timeIntervalSinceReferenceDate
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if streamingCoordinator.lastVideoFrameAt > since { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    func currentCameraDevice() async -> CameraDeviceDescriptor? {
        await engine.currentCameraDevice()
    }

    func selectCameraDevice(uniqueID: String) async throws -> CameraSelectionResult {
        let orientation = self.orientation
        defer {
            // Same post-swap preview rotation as toggleCamera.
            rotateCameraToOrientation(orientation: orientation)
        }
        let result = try await engine.selectCameraDevice(uniqueID: uniqueID, orientation: orientation)
        armFirstFrameWatchdog()
        await refreshCameraDeviceList()   // keep the local picker's checkmark honest
        return result
    }

    func toggleFlash() async throws -> AVCaptureDevice.FlashMode {
        try await engine.toggleFlash()
    }

    func toggleTorch() async throws -> AVCaptureDevice.TorchMode {
        try await engine.toggleTorch()
    }


    func setZoom(zoomFactor: CGFloat) async throws -> (CGFloat, CameraLensType, RemoteCmd.ZoomRange) {
        try await engine.setZoom(zoomFactor: zoomFactor)
    }

    func focusAtPoint(x: Float, y: Float) async throws {
        // Show the same reticle the monitor draws, so the person holding the
        // camera sees the tap land — on every command, even where the device
        // can't focus (the box is the confirmation).
        cameraViewModel.showRemoteFocus(x: x, y: y)
        try await engine.setFocusExposurePoint(displayNormalized: CGPoint(x: CGFloat(x), y: CGFloat(y)))
    }

    func setExposure(_ intent: ExposureIntent) async throws {
        try await engine.setExposure(intent)
        cameraViewModel.updateExposureReadout(await engine.gatherCurrentCameraCapabilities()?.exposure)
    }

    func switchLens(to lensType: CameraLensType) async throws -> (CameraLensType, [CameraLensType], CGFloat, RemoteCmd.ZoomRange) {
        try await engine.switchLens(to: lensType)
    }

    func setPortrait(aperture: Float) async {
        await engine.setPortrait(aperture: aperture)
    }

    func setVideoQuality(resolution: VideoResolution, frameRate: VideoFrameRate) async -> (VideoResolution, VideoFrameRate)? {
        await engine.setVideoQuality(resolution: resolution, frameRate: frameRate, isRecording: isRecording)
    }

    func setPhotoQuality(format: PhotoFormat, hdrMode: HDRMode) async -> (PhotoFormat, HDRMode)? {
        await engine.setPhotoQuality(format: format, hdrMode: hdrMode)
    }

    func setAspectRatio(_ ratio: AspectRatio) async -> AspectRatio {
        await engine.setAspectRatio(ratio)
    }

    func gatherAllCameraCapabilities() async {
        await engine.gatherAllCameraCapabilities()
    }

    func currentRecordingStartedAt() -> Date? {
        pipeline.recordingStartedAt
    }

    func gatherCurrentCameraCapabilities() async -> RemoteCmd.CameraCapabilitiesResp? {
        // Composition point: engine facts + the rig's own switch.
        let capabilities = await engine.gatherCurrentCameraCapabilities()
        capabilities?.dualCamera = canShootWithBothCameras ? DualCameraState(enabled: false) : nil
        return capabilities
    }

    func takePicture(_ sendMediaToRemote: Bool) {
        engine.takePicture(sendMediaToRemote)
    }

    func getCurrentZoomFactor() async -> CGFloat { await engine.getCurrentZoomFactor() }
    func getMaxZoomFactor() async -> CGFloat { await engine.getMaxZoomFactor() }
    func getMinZoomFactor() async -> CGFloat { await engine.getMinZoomFactor() }
    func getAvailableLensTypes() async -> [CameraLensType] { await engine.getAvailableLensTypes() }
    func getCurrentLensType() async -> CameraLensType { await engine.getCurrentLensType() }
    func getZoomStops() async -> [CGFloat] { await engine.getZoomStops() }
    func getWideAngleZoomFactor() async -> CGFloat { await engine.getWideAngleZoomFactor() }

    var isMicrophoneAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    func requestMicrophoneAccess() {
        DispatchQueue.main.async {
            let permissions = PermissionManager.shared
            permissions.updatePermissionStatuses()
            if permissions.microphoneStatus == .notDetermined {
                // No take is waiting on the answer; the next record press reads it.
                permissions.requestMicrophonePermission { _ in }
            } else {
                self.onMicrophoneDenied?()
            }
        }
    }

    func startRecordingVideo() {
        // Straight to the pipeline's own queue — deliberately NO main-thread
        // stop-over. Right after a backgrounding, main can be stalled for
        // tens of seconds on audio-session work, and a stalled main must
        // never sit between "start commanded" and the writer. The session
        // checked `isMicrophoneAuthorized` before commanding the start.
        pipeline.startRecording(audioSampleBufferDelegate: streamingCoordinator)
    }

    func stopRecordingVideo(_ shouldSendVideo: Bool, clockOffsetMillis: Int64?) {
        pipeline.stopRecording(shouldSendVideo, clockOffsetMillis: clockOffsetMillis)
    }

    func setVideoSyncMetadata(_ metadata: CaptureSyncMetadata?) {
        pipeline.pendingSyncMetadata = metadata
    }

    func applyStreamProfile(_ profile: StreamProfile) {
        lastStreamProfile.value = profile
        streamingCoordinator.applyStreamProfile(profile)
    }

    func updateTimerCountdown(value: Int) {
        OperationQueue.main.addOperation {
            if value > 0 {
                self.cameraViewModel.showCountdown(value)
                self.playCountdownChime(remaining: value)
            } else if value == 0 {
                self.cameraViewModel.clearCountdown()
                self.restoreTorchAfterCountdown()
            } else {
                self.cameraViewModel.cancelCountdown()
                self.restoreTorchAfterCountdown()
            }
        }
    }

    func exitCamera() {
        OperationQueue.main.addOperation {
            self.onExit?()
        }
    }

    /// The Watch acked the in-flight preview frame — let the streamer send the next.
    func acknowledgeWatchPreview() {
        streamingCoordinator.acknowledgeWatchPreview()
    }
}

// MARK: - Both cameras at once

extension CameraRig {

    /// Whether this camera offers the mode at all: the hardware runs two
    /// cameras together, and a director (not the Watch) is driving.
    var canShootWithBothCameras: Bool {
        DualCameraSession.isSupported && !isWatchRemoteMode
    }

    /// While both cameras run, the back one answers in the rig's place.
    var activeControl: CameraControlling { dualCamera.value?.back ?? self }

    /// Takes the dual camera out of service, once: whoever gets it owns its
    /// shutdown, so the director's switch, the front camera leaving and the
    /// screen closing can never stop it twice.
    private func takeDualCamera() -> DualCamera? {
        var taken: DualCamera?
        dualCamera.mutate {
            taken = $0
            $0 = nil
        }
        return taken
    }

    /// The person at the camera stopped the take: every camera rolling stops.
    func stopRecordingLocally() {
        session ! UICmd.StopRecordingLocally()
        dualCamera.value?.stopRecordingLocally()
    }

    func setDualCamera(_ enabled: Bool) async throws {
        if enabled {
            try await startDualCamera()
        } else {
            await stopDualCamera()
        }
    }

    /// Lends both cameras to a `DualCameraSession`. The engine's session is
    /// suspended first (two sessions cannot hold a camera) and resumes if the
    /// two cameras cannot start, so a refusal leaves the camera as it was.
    private func startDualCamera() async throws {
        guard dualCamera.value == nil else { return }
        guard canShootWithBothCameras else { throw DualCameraError.unsupported }
        guard !pipeline.isRecording else { throw DualCameraError.busy }
        guard let lane = session.transportShared.value?.openLane(DualCamera.frontLane) else {
            throw DualCameraError.unsupported
        }
        let dual = DualCamera(host: self, transport: lane, onFrontLeft: { [weak self] in
            // The director dropped the front camera: one camera again, and
            // the device's own lane reports it.
            Task { [weak self] in
                guard let self else { return }
                await self.stopDualCamera()
                self.session ! RemoteCmd.RequestCameraCapabilities()
            }
        })
        disarmFirstFrameWatchdog()
        engine.clearTorchIntent()
        engine.suspendSession()
        do {
            try dual.start(orientation: orientation)
        } catch {
            session.transportShared.value?.closeLane(DualCamera.frontLane)
            engine.resumeSession()
            armFirstFrameWatchdog()
            throw error
        }
        singleCameraFPS.store(fpsSetting.exchange(DualCameraSession.frameRate.value, ordering: .relaxed),
                              ordering: .relaxed)
        if let profile = lastStreamProfile.value { dual.back.applyStreamProfile(profile) }
        dualCamera.value = dual
        await MainActor.run {
            cameraViewModel.attachPreview = { [capture = dual.capture] layer in capture.attachPreview(layer) }
            cameraViewModel.previewSession = dual.capture.session
        }
        // No device to pick while both run.
        cameraViewModel.updateCameraDevices([], activeID: nil)
        cameraViewModel.updateExposureReadout(nil)
        dual.back.updateCameraStatus()
        await dual.joinFront()
    }

    /// Back to one camera: the front camera says goodbye on its lane, both
    /// cameras are handed back, and the engine's session resumes.
    private func stopDualCamera() async {
        guard let dual = takeDualCamera() else { return }
        await dual.shutDown()
        session.transportShared.value?.closeLane(DualCamera.frontLane)
        fpsSetting.store(singleCameraFPS.load(ordering: .relaxed), ordering: .relaxed)
        if let profile = dual.back.lastStreamProfile.value { applyStreamProfile(profile) }
        engine.resumeSession()
        await MainActor.run {
            cameraViewModel.attachPreview = nil
            cameraViewModel.previewSession = engine.captureSession
            cameraViewModel.isRecordingIndicatorVisible = false
        }
        rotateCameraToOrientation(orientation: orientation)
        armFirstFrameWatchdog()
        await refreshCameraDeviceList()
        updateCameraStatus()
    }
}

// Words that cross queue domains as `ManagedAtomic`s.
extension AVCaptureDevice.Position: @retroactive AtomicValue {}
extension UIInterfaceOrientation: @retroactive AtomicValue {}
extension RecordingMode: AtomicValue {}
