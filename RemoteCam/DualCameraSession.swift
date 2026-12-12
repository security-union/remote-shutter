//
//  DualCameraSession.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

import Atomics
import AVFoundation
import Foundation
import UIKit

/// Why the phone could not start shooting with both cameras. The message is
/// what the director shows.
enum DualCameraError: LocalizedError {
    /// This device cannot run two cameras at once.
    case unsupported
    /// One of the two cameras could not be opened or wired.
    case cameraUnavailable(AVCaptureDevice.Position)
    /// Both cameras together ask for more than the hardware has.
    case overBudget
    /// The camera is doing something that both cameras cannot join.
    case busy

    var errorDescription: String? {
        switch self {
        case .unsupported:
            return NSLocalizedString("This camera can't shoot with both cameras", comment: "dual camera refused")
        case .cameraUnavailable, .overBudget:
            return NSLocalizedString("Couldn't start both cameras", comment: "dual camera failed to start")
        case .busy:
            return NSLocalizedString("Camera is busy", comment: "control refused mid-capture")
        }
    }
}

/**
 The capture session of a phone shooting with both cameras: the back and the
 front wide cameras running together in one `AVCaptureMultiCamSession`, each
 with its own video and photo output, and one microphone shared by both.

 It is a second, small capture stack beside `CaptureEngine`, not a mode of it.
 A multi-camera session has no presets and wires every connection by hand,
 and the cameras run at one fixed quality (1080p, 30 fps), so none of the
 engine's format, lens, exposure or Portrait machinery applies. What both
 stacks share is everything after the frame: each camera here is a
 `CaptureSource`, so it records and streams through the same
 `RecordingPipeline` and `FrameStreamingCoordinator` as a single camera.

 Threading follows the engine: configuration on `sessionQueue`, frames (both
 cameras' video and the audio) on `dataOutputQueue`, which may sync into the
 session queue and never the reverse.
 */
final class DualCameraSession: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {

    typealias SampleDelegate = AVCaptureVideoDataOutputSampleBufferDelegate
        & AVCaptureAudioDataOutputSampleBufferDelegate

    /// Whether this device can run its back and front cameras together.
    static var isSupported: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        return AVCaptureMultiCamSession.isMultiCamSupported
        #endif
    }

    /// The one quality both cameras run at.
    static let resolution = VideoResolution.hd1080p
    static let frameRate = VideoFrameRate.fps30

    let session = AVCaptureMultiCamSession()
    let sessionQueue = DispatchQueue(label: "dual camera session queue", attributes: [], target: nil)
    let dataOutputQueue = DispatchQueue(label: "dual camera data queue", attributes: [], target: nil)
    let audioDataOutput = AVCaptureAudioDataOutput()

    let back = DualCameraSource(position: .back)
    let front = DualCameraSource(position: .front)
    var sources: [DualCameraSource] { [back, front] }

    /// The capture was interrupted (lock, phone call, another app took the
    /// cameras): finish any take now. Fires on an arbitrary queue.
    var onInterrupted: (() -> Void)?

    // sessionQueue-confined.
    private var audioConfigured = false
    private var orientation: UIInterfaceOrientation = .portrait
    private var observers: [NSObjectProtocol] = []
    /// Who gets the microphone's buffers: one sink per camera that records.
    private let audioSinks = Locked<[ObjectIdentifier: AVCaptureAudioDataOutputSampleBufferDelegate]>([:])

    override init() {
        super.init()
        back.owner = self
        front.owner = self
    }

    // MARK: - Start / stop

    /// Wires both cameras and starts the session. Throws, leaving nothing
    /// running, when a camera is missing or both together are over the
    /// hardware's budget.
    func start(orientation: UIInterfaceOrientation,
               backDelegate: SampleDelegate, frontDelegate: SampleDelegate) throws {
        try sessionQueue.sync {
            guard Self.isSupported else { throw DualCameraError.unsupported }
            self.orientation = orientation
            do {
                session.beginConfiguration()
                // Every begin gets its commit, also when a camera refuses.
                defer { session.commitConfiguration() }
                try back.attach(to: session, delegate: backDelegate, queue: dataOutputQueue)
                try front.attach(to: session, delegate: frontDelegate, queue: dataOutputQueue)
            } catch {
                tearDownLocked()
                throw error
            }
            do {
                try fitHardwareBudgetLocked()
            } catch {
                tearDownLocked()
                throw error
            }
            sources.forEach { $0.finishSetupLocked(orientation: orientation) }
            observeSessionLocked()
            session.startRunning()
            logInfo("dual camera: running, hardware cost \(session.hardwareCost)")
        }
    }

    /// Stops the session and hands both cameras back as they were found.
    func stop() {
        sessionQueue.sync {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if session.isRunning { session.stopRunning() }
            tearDownLocked()
        }
    }

    private func tearDownLocked() {
        session.beginConfiguration()
        session.inputs.forEach(session.removeInput)
        session.outputs.forEach(session.removeOutput)
        session.commitConfiguration()
        sources.forEach { $0.restoreDeviceLocked() }
        audioConfigured = false
        audioSinks.value = [:]
    }

    /// Both cameras together must cost the hardware no more than 1.0, or the
    /// session cannot run. Each camera lists its formats best first; this
    /// walks down them, the front camera first (the selfie angle gives up
    /// quality before the main one), until the pair fits.
    private func fitHardwareBudgetLocked() throws {
        let backChoices = back.formatChoicesLocked()
        let frontChoices = front.formatChoicesLocked()
        guard !backChoices.isEmpty, !frontChoices.isEmpty else { throw DualCameraError.unsupported }
        for backFormat in backChoices {
            for frontFormat in frontChoices {
                session.beginConfiguration()
                let applied = back.applyLocked(backFormat) && front.applyLocked(frontFormat)
                session.commitConfiguration()
                if applied, session.hardwareCost <= 1.0 { return }
            }
        }
        logWarning("dual camera: no pair of formats fits the hardware (cost \(session.hardwareCost))")
        throw DualCameraError.overBudget
    }

    private func observeSessionLocked() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session,
                               queue: nil) { [weak self] _ in
                logInfo("dual camera: capture interrupted")
                self?.onInterrupted?()
            },
            center.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: session,
                               queue: nil) { [weak self] _ in
                self?.resumeIfStopped()
            },
            center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session,
                               queue: nil) { [weak self] note in
                logWarning("dual camera: runtime error \(String(describing: note.userInfo?[AVCaptureSessionErrorKey]))")
                self?.resumeIfStopped()
            }
        ]
    }

    private func resumeIfStopped() {
        sessionQueue.async { [weak self] in
            guard let self, !self.observers.isEmpty, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    // MARK: - Orientation

    /// Buffers and stills leave both cameras upright, as the engine's do.
    func rotate(to orientation: UIInterfaceOrientation) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.orientation = orientation
            self.sources.forEach { $0.rotateLocked(to: orientation) }
        }
    }

    /// Puts the torch back as the director left it (a rotation can drop it).
    func restoreTorch() {
        sessionQueue.async { [weak self] in self?.back.reapplyTorchLocked() }
    }

    // MARK: - The phone's own preview

    /// Shows the back camera on the phone's own screen. A multi-camera
    /// session cannot guess which camera a preview layer wants, so the
    /// connection is made by hand. Main thread.
    func attachPreview(_ layer: AVCaptureVideoPreviewLayer) {
        layer.setSessionWithNoConnection(session)
        sessionQueue.async { [weak self] in
            guard let self, let port = self.back.videoPort else { return }
            let connection = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
            guard self.session.canAddConnection(connection) else { return }
            self.session.addConnection(connection)
            if OrientationUtils.appliesInterfaceRotation, connection.isVideoOrientationSupported {
                connection.videoOrientation = OrientationUtils.transform(o: self.orientation)
            }
        }
    }

    // MARK: - Audio (one microphone, both recorders)

    /// Adds the microphone on the first take and registers `delegate` for
    /// `source`'s recorder. Called on the data queue.
    fileprivate func configureAudio(for source: DualCameraSource,
                                    delegate: AVCaptureAudioDataOutputSampleBufferDelegate) -> Bool {
        sessionQueue.sync {
            if !audioConfigured { audioConfigured = addMicrophoneLocked() }
            guard audioConfigured else { return false }
            audioSinks.mutate { $0[ObjectIdentifier(source)] = delegate }
            return true
        }
    }

    private func addMicrophoneLocked() -> Bool {
        guard let microphone = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: microphone) else { return false }
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
            // A commit can drop the torch; put it back as the operator left it.
            back.reapplyTorchLocked()
        }
        guard session.canAddInput(input) else { return false }
        session.addInputWithNoConnections(input)
        let port = input.ports(for: .audio, sourceDeviceType: microphone.deviceType,
                               sourceDevicePosition: .unspecified).first
            ?? input.ports.first { $0.mediaType == .audio }
        guard let port, session.canAddOutput(audioDataOutput) else {
            session.removeInput(input)
            return false
        }
        session.addOutputWithNoConnections(audioDataOutput)
        let connection = AVCaptureConnection(inputPorts: [port], output: audioDataOutput)
        guard session.canAddConnection(connection) else {
            session.removeOutput(audioDataOutput)
            session.removeInput(input)
            return false
        }
        session.addConnection(connection)
        audioDataOutput.setSampleBufferDelegate(self, queue: dataOutputQueue)
        return true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        for sink in audioSinks.value.values {
            sink.captureOutput?(output, didOutput: sampleBuffer, from: connection)
        }
    }
}

/**
 One of the two cameras of a `DualCameraSession`: its device, its video and
 photo outputs, and the few settings a camera keeps in this mode (zoom, torch,
 flash, focus point, photo format, aspect). A `CaptureSource`, so a
 `RecordingPipeline` and a `FrameStreamingCoordinator` run on it unchanged.

 State is confined to the session's `sessionQueue`.
 */
final class DualCameraSource: NSObject, CaptureSource, AVCapturePhotoCaptureDelegate, @unchecked Sendable {

    let position: AVCaptureDevice.Position
    fileprivate weak var owner: DualCameraSession?

    // MARK: CaptureSource

    let videoDataOutput = AVCaptureVideoDataOutput()
    /// Never attached: the preview reads the recording output.
    let previewDataOutput = AVCaptureVideoDataOutput()
    let isPreviewOutputAttached = false
    let currentPositionShared: ManagedAtomic<AVCaptureDevice.Position>
    /// Never streaming: Portrait is not offered with both cameras.
    let liveDepth = LiveDepth()
    let portraitAperture = PortraitPreviewBlur.defaultAperture

    var dataOutputQueue: DispatchQueue { owner?.dataOutputQueue ?? fallbackQueue }
    var audioDataOutput: AVCaptureAudioDataOutput { owner?.audioDataOutput ?? fallbackAudioOutput }
    var frameClock: CMClock? {
        guard let session = owner?.session else { return nil }
        if #available(iOS 15.4, macCatalyst 15.4, *) { return session.synchronizationClock }
        return session.masterClock
    }
    private let fallbackQueue = DispatchQueue(label: "dual camera detached source", attributes: [], target: nil)
    private let fallbackAudioOutput = AVCaptureAudioDataOutput()

    func configureAudioForRecording(delegate: AVCaptureAudioDataOutputSampleBufferDelegate) -> Bool {
        owner?.configureAudio(for: self, delegate: delegate) ?? false
    }

    func currentAspectRatioValue() -> AspectRatio { settings.value.aspectRatio }

    // MARK: Settings

    /// What the director set on this camera. Lock-boxed: read by the photo
    /// callback and the recorder off the session queue.
    struct Settings {
        var aspectRatio: AspectRatio = .sixteenNine
        var photoFormat: PhotoFormat = .jpeg
        var flashMode: AVCaptureDevice.FlashMode = .off
        var torchOn = false
    }
    let settings = Locked(Settings())

    /// A still came back: its file data, cropped to the camera's aspect.
    var onPicture: ((Data?, Error?) -> Void)?

    let photoOutput = AVCapturePhotoOutput()
    private(set) var device: AVCaptureDevice?
    fileprivate private(set) var videoPort: AVCaptureInput.Port?
    private var videoConnection: AVCaptureConnection?
    private var photoConnection: AVCaptureConnection?
    /// The device's format and frame durations before this session touched
    /// them, put back on teardown so the single-camera engine finds the
    /// camera as it left it.
    private var original: (format: AVCaptureDevice.Format, min: CMTime, max: CMTime)?
    private var orientation: UIInterfaceOrientation = .portrait

    init(position: AVCaptureDevice.Position) {
        self.position = position
        currentPositionShared = ManagedAtomic(position)
    }

    // MARK: - Wiring (sessionQueue, inside the session's configuration)

    fileprivate func attach(to session: AVCaptureMultiCamSession,
                            delegate: DualCameraSession.SampleDelegate,
                            queue: DispatchQueue) throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            throw DualCameraError.cameraUnavailable(position)
        }
        original = (device.activeFormat, device.activeVideoMinFrameDuration, device.activeVideoMaxFrameDuration)
        session.addInputWithNoConnections(input)
        guard let port = input.ports(for: .video, sourceDeviceType: device.deviceType,
                                     sourceDevicePosition: device.position).first,
              session.canAddOutput(videoDataOutput), session.canAddOutput(photoOutput) else {
            throw DualCameraError.cameraUnavailable(position)
        }
        self.device = device
        videoPort = port

        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        videoDataOutput.setSampleBufferDelegate(delegate, queue: queue)
        session.addOutputWithNoConnections(videoDataOutput)
        let video = AVCaptureConnection(inputPorts: [port], output: videoDataOutput)
        session.addOutputWithNoConnections(photoOutput)
        let photo = AVCaptureConnection(inputPorts: [port], output: photoOutput)
        guard session.canAddConnection(video), session.canAddConnection(photo) else {
            throw DualCameraError.cameraUnavailable(position)
        }
        session.addConnection(video)
        session.addConnection(photo)
        videoConnection = video
        photoConnection = photo
    }

    /// This camera's formats that can run beside another camera at the one
    /// quality offered, best first: unbinned before binned, 4:2:0 full range
    /// first (what the encoders take without converting).
    fileprivate func formatChoicesLocked() -> [AVCaptureDevice.Format] {
        guard let device else { return [] }
        let wanted = DualCameraSession.resolution.dimensions
        let fps = Double(DualCameraSession.frameRate.value)
        let rank = { (format: AVCaptureDevice.Format) -> Int in
            let fullRange = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            return (format.isVideoBinned ? 2 : 0) + (fullRange ? 0 : 1)
        }
        return device.formats
            .filter { format in
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return format.isMultiCamSupported && dims.width == wanted.width && dims.height == wanted.height
                    && format.videoSupportedFrameRateRanges.contains {
                        $0.minFrameRate <= fps && fps <= $0.maxFrameRate
                    }
            }
            .sorted { rank($0) < rank($1) }
    }

    /// Runs the device at `format`, 30 fps. The frame duration is clamped
    /// into the range's own times, as everywhere else in the app.
    fileprivate func applyLocked(_ format: AVCaptureDevice.Format) -> Bool {
        guard let device, (try? device.lockForConfiguration()) != nil else { return false }
        defer { device.unlockForConfiguration() }
        device.activeFormat = format
        let ranges = format.videoSupportedFrameRateRanges
        guard let resolved = CaptureEngine.resolveFrameRate(
            requested: DualCameraSession.frameRate.value,
            supportedRanges: ranges.map { $0.minFrameRate...$0.maxFrameRate }) else { return true }
        let range = ranges[resolved.rangeIndex]
        var duration = CMTimeMake(value: 1, timescale: Int32(max(1, resolved.fps)))
        if CMTimeCompare(duration, range.minFrameDuration) < 0 { duration = range.minFrameDuration }
        if CMTimeCompare(duration, range.maxFrameDuration) > 0 { duration = range.maxFrameDuration }
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        return true
    }

    /// After the formats are settled: pixel format, photo size and codec.
    fileprivate func finishSetupLocked(orientation: UIInterfaceOrientation) {
        if let pixelFormat = CaptureEngine.capturePixelFormat(
            available: videoDataOutput.availableVideoPixelFormatTypes) {
            videoDataOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(pixelFormat)]
        }
        if #available(iOS 16.0, macCatalyst 16.0, *), let device,
           let dims = CaptureEngine.maxPhotoDimensions(
               supported: device.activeFormat.supportedMaxPhotoDimensions, depthEnabled: false) {
            photoOutput.maxPhotoDimensions = dims
        }
        settings.mutate {
            $0.photoFormat = CaptureEngine.defaultPhotoFormat(
                hevcAvailable: photoOutput.availablePhotoCodecTypes.contains(.hevc))
        }
        rotateLocked(to: orientation)
    }

    fileprivate func restoreDeviceLocked() {
        defer {
            device = nil
            videoPort = nil
            videoConnection = nil
            photoConnection = nil
            original = nil
        }
        guard let device, let original, (try? device.lockForConfiguration()) != nil else { return }
        if device.hasTorch, device.torchMode != .off { device.torchMode = .off }
        device.activeFormat = original.format
        device.activeVideoMinFrameDuration = original.min
        device.activeVideoMaxFrameDuration = original.max
        device.unlockForConfiguration()
    }

    fileprivate func rotateLocked(to orientation: UIInterfaceOrientation) {
        self.orientation = orientation
        guard OrientationUtils.appliesInterfaceRotation else { return }
        let videoOrientation = OrientationUtils.transform(o: orientation)
        for connection in [videoConnection, photoConnection].compactMap({ $0 })
        where connection.isVideoOrientationSupported {
            connection.videoOrientation = videoOrientation
        }
    }

    fileprivate func reapplyTorchLocked() {
        guard let device, device.hasTorch, settings.value.torchOn,
              (try? device.lockForConfiguration()) != nil else { return }
        device.torchMode = .on
        device.unlockForConfiguration()
    }

    // MARK: - Camera settings (any thread; each hops to the session queue)

    private func onSessionQueue<T>(_ body: @escaping (DualCameraSource) throws -> T) async throws -> T {
        guard let queue = owner?.sessionQueue else { throw DualCameraError.cameraUnavailable(position) }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body(self) }) }
        }
    }

    private func liveDevice() throws -> AVCaptureDevice {
        guard let device else { throw DualCameraError.cameraUnavailable(position) }
        return device
    }

    var zoomRange: RemoteCmd.ZoomRange {
        get async {
            (try? await onSessionQueue { source in
                let device = try source.liveDevice()
                return RemoteCmd.ZoomRange(minZoom: device.minAvailableVideoZoomFactor,
                                           maxZoom: device.maxAvailableVideoZoomFactor)
            }) ?? RemoteCmd.ZoomRange(minZoom: 1, maxZoom: 1)
        }
    }

    var zoomFactor: CGFloat {
        get async { (try? await onSessionQueue { try $0.liveDevice().videoZoomFactor }) ?? 1 }
    }

    func setZoom(_ factor: CGFloat) async throws -> CGFloat {
        try await onSessionQueue { source in
            let device = try source.liveDevice()
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.videoZoomFactor = max(device.minAvailableVideoZoomFactor,
                                         min(factor, device.maxAvailableVideoZoomFactor))
            return device.videoZoomFactor
        }
    }

    func toggleTorch() async throws -> AVCaptureDevice.TorchMode {
        try await onSessionQueue { source in
            let device = try source.liveDevice()
            guard device.hasTorch else {
                throw NSError(domain: "Current camera does not support torch.", code: 0, userInfo: nil)
            }
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let mode: AVCaptureDevice.TorchMode = device.torchMode == .off ? .on : .off
            device.torchMode = mode
            source.settings.mutate { $0.torchOn = mode == .on }
            return mode
        }
    }

    func toggleFlash() async throws -> AVCaptureDevice.FlashMode {
        try await onSessionQueue { source in
            guard try source.liveDevice().hasFlash else {
                throw NSError(domain: "Current camera does not support flash.", code: 0, userInfo: nil)
            }
            var mode = AVCaptureDevice.FlashMode.off
            source.settings.mutate {
                $0.flashMode = $0.flashMode.next()
                mode = $0.flashMode
            }
            return mode
        }
    }

    /// Focus and exposure at a point of the upright picture the director
    /// tapped (0...1, origin top-left).
    func focus(at point: CGPoint) async throws {
        try await onSessionQueue { source in
            let device = try source.liveDevice()
            guard device.isFocusPointOfInterestSupported || device.isExposurePointOfInterestSupported else { return }
            let poi = FocusPointMapping.devicePoint(
                displayNormalized: point,
                videoOrientation: OrientationUtils.transform(o: source.orientation),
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
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = poi
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
            }
        }
    }

    /// What this camera is and can do, for the state reply.
    struct Facts {
        var deviceID = ""
        var deviceName = ""
        var zoom: CGFloat = 1
        var zoomRange = RemoteCmd.ZoomRange(minZoom: 1, maxZoom: 1)
        var hasFlash = false
        var hasTorch = false
        var torchOn = false
        var supportsFocusPoint = false
        var supportsHEIF = false
    }

    func facts() async -> Facts? {
        try? await onSessionQueue { source in
            let device = try source.liveDevice()
            return Facts(
                deviceID: device.uniqueID,
                deviceName: device.localizedName,
                zoom: device.videoZoomFactor,
                zoomRange: RemoteCmd.ZoomRange(minZoom: device.minAvailableVideoZoomFactor,
                                               maxZoom: device.maxAvailableVideoZoomFactor),
                hasFlash: device.hasFlash,
                hasTorch: device.hasTorch,
                torchOn: device.hasTorch && device.torchMode == .on,
                supportsFocusPoint: device.isFocusPointOfInterestSupported
                    || device.isExposurePointOfInterestSupported,
                supportsHEIF: source.photoOutput.availablePhotoCodecTypes.contains(.hevc))
        }
    }

    // MARK: - Stills

    func takePicture() {
        guard let queue = owner?.sessionQueue else {
            onPicture?(nil, DualCameraError.cameraUnavailable(position))
            return
        }
        queue.async { [self] in
            guard photoConnection != nil else {
                onPicture?(nil, DualCameraError.cameraUnavailable(position))
                return
            }
            let current = settings.value
            let photoSettings = current.photoFormat == .heif && photoOutput.availablePhotoCodecTypes.contains(.hevc)
                ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                : AVCapturePhotoSettings()
            if photoOutput.supportedFlashModes.contains(current.flashMode) {
                photoSettings.flashMode = current.flashMode
            }
            if #available(iOS 16.0, macCatalyst 16.0, *) {
                photoSettings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
            }
            photoSettings.photoQualityPrioritization = photoOutput.maxPhotoQualityPrioritization
            photoOutput.capturePhoto(with: photoSettings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            onPicture?(nil, error)
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            onPicture?(nil, DualCameraError.cameraUnavailable(position))
            return
        }
        // The still is the video format's shape; any other ratio is a crop.
        onPicture?(CaptureEngine.cropPhotoData(data, to: settings.value.aspectRatio) ?? data, nil)
    }
}
