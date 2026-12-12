//
//  DualCameraLane.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

import Atomics
import AVFoundation
import Foundation
import MPCCompat
import Stormo
import UIKit

/**
 One camera of a phone shooting with both, as the session sees a camera: the
 `CameraControlling` of that camera alone. It owns the camera's recorder and
 preview streamer, both running on its `DualCameraSource`, and answers every
 command about that one camera.

 The two are symmetric but for the screen. The back camera stands in for the
 rig in the device's own session, so it borrows the rig's view model and
 forwards what only the screen can do (the countdown, standby, the microphone
 prompt, leaving). The front camera is a lane of its own with nobody looking
 at it: those calls do nothing there.

 What a camera gives up in this mode it says so, never guesses: no exposure,
 Portrait, lens or device list is reported, so the director offers none and
 sends none, and the quality it reports is the one both cameras run at.
 */
final class DualCameraLane: CameraControlling, @unchecked Sendable {

    let source: DualCameraSource
    let pipeline: RecordingPipeline
    let streamingCoordinator: FrameStreamingCoordinator
    let cameraViewModel: CameraViewModel

    /// The rig whose screen this camera drives; nil for the front camera.
    private weak var host: CameraRig?
    private let modeShared = ManagedAtomic(RecordingMode.Photo)
    /// The last preview tier the director asked for, handed back to the rig
    /// when the phone returns to one camera.
    let lastStreamProfile = Locked<StreamProfile?>(nil)

    /// - Parameters:
    ///   - host: the rig, for the back camera; nil for the front.
    ///   - session: the camera session this camera answers to.
    ///   - frameSender: that session's preview sender.
    init(source: DualCameraSource, host: CameraRig?, session: SessionCoordinator,
         frameSender: FrameSender, orientation: @escaping () -> UIInterfaceOrientation) {
        self.source = source
        self.host = host
        cameraViewModel = host?.cameraViewModel ?? CameraViewModel()
        let name = source.position == .front ? "front" : "back"
        pipeline = RecordingPipeline(
            engine: source,
            movieURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("remoteshutter_video_\(name).mov"))
        streamingCoordinator = FrameStreamingCoordinator(
            engine: source,
            pipeline: pipeline,
            orientationProvider: orientation,
            isWatchRemoteMode: { false },
            frameSink: { [frameSender] frame in frameSender.send(frame) },
            frameCreditAvailable: { [frameSender] in frameSender.hasCredit() },
            takePeerKeyframeRequest: { [frameSender] in frameSender.takeKeyframeRequest() })
        wire(to: session)
    }

    /// The same bridges `CameraRig.wireCallbacks` builds for one camera. They
    /// capture the session, so a still or a clip in flight still reaches it.
    private func wire(to session: SessionCoordinator) {
        source.onPicture = { [session] pic, error in
            if let error {
                session ! UICmd.OnPicture(sender: nil, error: error)
            } else if let pic {
                session ! UICmd.OnPicture(sender: nil, pic: pic)
            }
        }
        pipeline.sendMessage = { [session] msg in session ! msg }
        let position = source.position
        pipeline.onError = { [weak host] message in
            // The screen shows one camera's failure once; the other camera's
            // reaches the director through its own session all the same.
            if host != nil { showError(message) } else { logWarning("dual camera (\(position.rawValue)): \(message)") }
        }
        guard let host else { return }
        pipeline.onRecordingStarted = { [weak host] startTime in
            host?.cameraViewModel.recordingStartTime = startTime
            host?.cameraViewModel.isRecordingTimerActive = true
        }
        pipeline.onRecordingStopped = { [weak host] in
            host?.cameraViewModel.recordingStartTime = nil
            host?.cameraViewModel.isRecordingTimerActive = false
        }
        pipeline.onModeChanged = { [weak self, weak host] idle in
            host?.cameraViewModel.isRecordingIndicatorVisible = !idle
            host?.setNavigationBarHidden?(!idle)
            if !idle { self?.currentCameraMode = .Video }
            self?.updateCameraStatus()
        }
        pipeline.onPhotosAccessDenied = { [weak host] in host?.onPhotosAccessDenied?() }
    }

    // MARK: - CameraControlling: state

    var currentCameraMode: RecordingMode {
        get { modeShared.load(ordering: .relaxed) }
        set { modeShared.store(newValue, ordering: .relaxed) }
    }

    var isRecording: Bool { pipeline.isRecording }
    func currentRecordingStartedAt() -> Date? { pipeline.recordingStartedAt }

    func isTorchActive() async -> Bool { await source.facts()?.torchOn ?? false }
    func currentFlashMode() async -> AVCaptureDevice.FlashMode { source.settings.value.flashMode }

    func updateCameraStatus() {
        guard host != nil else { return }
        cameraViewModel.updateStatus(mode: currentCameraMode,
                                     resolution: DualCameraSession.resolution,
                                     frameRate: DualCameraSession.frameRate,
                                     photoFormat: source.settings.value.photoFormat,
                                     hdrMode: .off)
    }

    // MARK: - CameraControlling: shots

    func takePicture(_ sendMediaToRemote: Bool) { source.takePicture() }

    var isMicrophoneAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    func requestMicrophoneAccess() { host?.requestMicrophoneAccess() }

    func startRecordingVideo() {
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

    func awaitFrameDelivery(timeout: TimeInterval) async -> Bool {
        let since = Date().timeIntervalSinceReferenceDate
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if streamingCoordinator.lastVideoFrameAt > since { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    // MARK: - CameraControlling: what this camera keeps

    func setZoom(zoomFactor: CGFloat) async throws -> (CGFloat, CameraLensType, RemoteCmd.ZoomRange) {
        let applied = try await source.setZoom(zoomFactor)
        return (applied, .wideAngle, await source.zoomRange)
    }

    func focusAtPoint(x: Float, y: Float) async throws {
        if host != nil { cameraViewModel.showRemoteFocus(x: x, y: y) }
        try await source.focus(at: CGPoint(x: CGFloat(x), y: CGFloat(y)))
    }

    func toggleFlash() async throws -> AVCaptureDevice.FlashMode { try await source.toggleFlash() }
    func toggleTorch() async throws -> AVCaptureDevice.TorchMode { try await source.toggleTorch() }

    func setPhotoQuality(format: PhotoFormat, hdrMode: HDRMode) async -> (PhotoFormat, HDRMode)? {
        let heif = await source.facts()?.supportsHEIF ?? false
        let applied: PhotoFormat = format == .heif && heif ? .heif : .jpeg
        source.settings.mutate { $0.photoFormat = applied }
        updateCameraStatus()
        return (applied, .off)
    }

    func setAspectRatio(_ ratio: AspectRatio) async -> AspectRatio {
        source.settings.mutate { $0.aspectRatio = ratio }
        return ratio
    }

    /// One quality in this mode: the reply says so, whatever was asked.
    func setVideoQuality(resolution: VideoResolution,
                         frameRate: VideoFrameRate) async -> (VideoResolution, VideoFrameRate)? {
        (DualCameraSession.resolution, DualCameraSession.frameRate)
    }

    func getCurrentZoomFactor() async -> CGFloat { await source.zoomFactor }
    func getMinZoomFactor() async -> CGFloat { await source.zoomRange.minZoom }
    func getMaxZoomFactor() async -> CGFloat { await source.zoomRange.maxZoom }
    func getCurrentLensType() async -> CameraLensType { .wideAngle }
    func getAvailableLensTypes() async -> [CameraLensType] { [.wideAngle] }
    func getZoomStops() async -> [CGFloat] { [1.0] }
    func getWideAngleZoomFactor() async -> CGFloat { 1.0 }

    // MARK: - CameraControlling: what this camera gives up

    private func notWithBothCameras() -> NSError {
        NSError(domain: NSLocalizedString("Not available with both cameras", comment: "control refused in dual camera"),
                code: 0, userInfo: nil)
    }

    func setExposure(_ intent: ExposureIntent) async throws { throw notWithBothCameras() }
    func setPortrait(aperture: Float) async {}
    func switchLens(to lensType: CameraLensType) async throws
        -> (CameraLensType, [CameraLensType], CGFloat, RemoteCmd.ZoomRange) {
        throw notWithBothCameras()
    }
    func toggleCamera() async throws -> (AVCaptureDevice.FlashMode?, AVCaptureDevice.Position) {
        throw notWithBothCameras()
    }
    func selectCameraDevice(uniqueID: String) async throws -> CameraSelectionResult {
        throw notWithBothCameras()
    }
    func availableCameraDevices() async -> [CameraDeviceDescriptor] { [] }
    func currentCameraDevice() async -> CameraDeviceDescriptor? { nil }
    func gatherAllCameraCapabilities() async {}

    // MARK: - CameraControlling: the state reply

    func gatherCurrentCameraCapabilities() async -> RemoteCmd.CameraCapabilitiesResp? {
        guard let facts = await source.facts() else { return nil }
        let settings = source.settings.value
        let info = RemoteCmd.CameraInfo(
            availableLenses: [.wideAngle],
            hasFlash: facts.hasFlash,
            hasTorch: facts.hasTorch,
            zoomCapabilities: [.wideAngle: facts.zoomRange],
            supportedResolutions: [DualCameraSession.resolution],
            supportedFrameRates: [DualCameraSession.frameRate],
            resolutionFrameRates: [DualCameraSession.resolution: [DualCameraSession.frameRate]],
            supportsHEIF: facts.supportsHEIF,
            supportsHDR: false)
        return RemoteCmd.CameraCapabilitiesResp(
            frontCamera: source.position == .front ? info : nil,
            backCamera: source.position == .back ? info : nil,
            currentCamera: source.position,
            currentLens: .wideAngle,
            currentZoom: facts.zoom,
            currentVideoResolution: DualCameraSession.resolution,
            currentVideoFrameRate: DualCameraSession.frameRate,
            currentPhotoFormat: settings.photoFormat,
            currentHDRMode: .off,
            // One device and no other to switch to: the director hides the
            // flip control and never sends a device selection.
            cameraDevices: [RemoteCmd.CameraDeviceEntry(
                uniqueID: facts.deviceID, localizedName: facts.deviceName,
                positionRaw: source.position.rawValue, isActive: true, info: info)],
            activeDeviceID: facts.deviceID,
            supportsFocusPoint: facts.supportsFocusPoint,
            // Standby blanks the phone's screen, which the back camera drives.
            supportsPreviewMode: host != nil,
            supportsMulticam: true,
            previewMode: await currentPreviewMode(),
            torchOn: facts.torchOn,
            flashMode: settings.flashMode,
            aspectRatio: settings.aspectRatio,
            cameraMode: currentCameraMode,
            // The switch lives on the device's own lane.
            dualCamera: host != nil ? DualCameraState(enabled: true) : nil,
            error: nil)
    }

    // MARK: - CameraControlling: the screen (back camera only)

    func setPreviewMode(_ mode: CameraPreviewMode) async { await host?.setPreviewMode(mode) }
    func currentPreviewMode() async -> CameraPreviewMode { await host?.currentPreviewMode() ?? .on }

    /// The countdown overlay and chime, without the torch strobe: the strobe
    /// drives the engine's device, which is not the one running here.
    func updateTimerCountdown(value: Int) {
        guard let host else { return }
        OperationQueue.main.addOperation {
            if value > 0 {
                host.cameraViewModel.showCountdown(value)
                host.cameraSoundManager.playBeepSound(value == 2 ? .fast : .slow)
            } else if value == 0 {
                host.cameraViewModel.clearCountdown()
            } else {
                host.cameraViewModel.cancelCountdown()
            }
        }
    }

    func playCountdownChime(remaining: Int) {}
    func restoreTorchAfterCountdown() {}
    func exitCamera() { host?.exitCamera() }

    func setDualCamera(_ enabled: Bool) async throws {
        guard let host else { throw DualCameraError.unsupported }
        try await host.setDualCamera(enabled)
    }
}

/**
 A phone shooting with both cameras, assembled: the capture session, the two
 cameras, and the front camera's own session on lane 1 of the connection.

 The back camera needs no session of its own. It answers in the device's
 session, in the rig's place (`CameraRig.activeControl`), so to the director
 the phone is still the camera it connected to. The front camera is new to
 the director, and joins the way any camera does: a `SessionCoordinator` in
 the camera role that announces itself, here over a `LaneEndpoint` instead of
 a radio. Nothing in that coordinator knows it is a second camera.
 */
final class DualCamera: @unchecked Sendable {

    /// The front camera's lane on the device's connection.
    static let frontLane: UInt8 = 1

    let capture = DualCameraSession()
    let back: DualCameraLane
    let front: DualCameraLane

    private let frontSession = SessionCoordinator()
    private let frontSender: FrameSender
    private let frontLobby: LaneLobby
    private let transport: any MultipeerServiceProtocol

    /// - Parameter transport: lane 1 of the device's connection.
    /// - Parameter onFrontLeft: the front camera's session ended on its own
    ///   (the director dropped that camera): go back to one camera.
    init(host: CameraRig, transport: any MultipeerServiceProtocol, onFrontLeft: @escaping () -> Void) {
        self.transport = transport
        frontSender = FrameSender(coordinator: frontSession)
        frontSession.setFrameSender(frontSender)
        // The lobby's name is only compared with the transport's own, to
        // spot a rename: the same peer always matches.
        frontLobby = LaneLobby(peerID: transport.session?.myPeerID ?? MCPeerID(keyHash: Data(), displayName: ""),
                               onLeft: onFrontLeft)
        let orientation = { [weak host] in host?.orientation ?? .portrait }
        back = DualCameraLane(source: capture.back, host: host, session: host.session,
                              frameSender: host.frameSender, orientation: orientation)
        front = DualCameraLane(source: capture.front, host: nil, session: frontSession,
                               frameSender: frontSender, orientation: orientation)
        back.currentCameraMode = host.currentCameraMode
        front.currentCameraMode = host.currentCameraMode
        // A capture interruption cannot keep a take rolling: finish both now,
        // as the rig does for one camera.
        capture.onInterrupted = { [weak self] in self?.finishTakes() }
    }

    var isRecording: Bool { back.isRecording || front.isRecording }

    func start(orientation: UIInterfaceOrientation) throws {
        try capture.start(orientation: orientation,
                          backDelegate: back.streamingCoordinator,
                          frontDelegate: front.streamingCoordinator)
    }

    /// Brings the front camera into the rig. After `start`.
    func joinFront() async {
        await frontSession.setAlertPresenter(SilentAlerts())
        await frontSession.setPeerLinkStatus(PeerLinkStatus())
        await frontSession.joinAsCameraLane(transport: transport, lobby: frontLobby, ctrl: front)
    }

    /// The person at the camera stopped the take: both cameras stop.
    func stopRecordingLocally() {
        frontSession ! UICmd.StopRecordingLocally()
    }

    /// Finalizes and saves whatever either camera is recording.
    func finishTakes() {
        for lane in [back, front] {
            lane.streamingCoordinator.handleCaptureInterruption()
            lane.pipeline.stopRecording(false)
        }
    }

    /// Ends the front camera's session with a goodbye, so the director drops
    /// its lane, then stops capture. The back camera's session is the
    /// device's and carries on.
    func shutDown() async {
        frontLobby.onLeft = nil
        finishTakes()
        await frontSession.leaveAsCameraLane()
        frontSession.stop()
        capture.stop()
    }

    /// The same, for a teardown that cannot wait (the screen is going away).
    func shutDownNow() {
        frontLobby.onLeft = nil
        finishTakes()
        let session = frontSession
        Task {
            await session.leaveAsCameraLane()
            session.stop()
        }
        capture.stop()
    }
}

/// The front camera's session has no scanner behind it. This stands where
/// one would: it answers what a session asks of its lobby, and reports the
/// one event that matters, the session leaving the camera role.
private final class LaneLobby: ScannerLobby, @unchecked Sendable {
    let peerID: MCPeerID
    let role: DeviceRole = .camera
    let scannerViewModel = DeviceScannerViewModel()
    var onLeft: (() -> Void)?

    init(peerID: MCPeerID, onLeft: @escaping () -> Void) {
        self.peerID = peerID
        self.onLeft = onLeft
    }

    func goToRole() {}
    func presentScanningError() {}
    func returnToLobby() {
        let left = onLeft
        onLeft = nil
        left?()
    }
}

/// The front camera has no screen to put an alert on; the phone's screen
/// shows the back camera's.
private final class SilentAlerts: AlertPresenting, @unchecked Sendable {
    private final class Handle: AlertHandle, @unchecked Sendable {
        var currentTitle: String?
        init(_ title: String) { currentTitle = title }
    }
    func showAlert(title: String) -> AlertHandle { Handle(title) }
    func updateAlert(_ handle: AlertHandle, title: String) {}
    func dismissAlert(_ handle: AlertHandle) {}
    func showError(title: String) { logWarning("dual camera (front): \(title)") }
}
