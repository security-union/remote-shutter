//
//  CameraControlling.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union. All rights reserved.
//

import Foundation
import AVFoundation

/// Everything the session's camera states (phone and Watch paths) need from
/// the camera screen. `CameraRig` is the production implementation;
/// tests substitute a fake so the state machine can be exercised without
/// AVFoundation or a view hierarchy.
///
/// Commands and reads are `async` — the production rig hops onto the capture
/// engine's session queue without blocking the caller. Failable commands
/// `throw` instead of returning `Try` (the states pack the error into the
/// response message either way). The few synchronous members are backed by
/// lock-boxed values and are safe from any thread — which is also why the
/// protocol requires `Sendable` (the session actor captures the rig in
/// cross-queue hops).
protocol CameraControlling: AnyObject, Sendable {
    var currentCameraMode: RecordingMode { get set }
    var isRecording: Bool { get }
    var cameraViewModel: CameraViewModel { get }

    func isTorchActive() async -> Bool
    func currentFlashMode() async -> AVCaptureDevice.FlashMode

    func updateCameraStatus()
    func takePicture(_ sendMediaToRemote: Bool)
    /// Whether the microphone is authorized right now. Read before every
    /// recording start: video needs it, and nothing prompts mid-take.
    var isMicrophoneAuthorized: Bool { get }
    /// A recording was refused for the microphone: ask the person at the
    /// camera to turn it on (the system prompt if never asked, otherwise the
    /// Settings prompt). Never stacks a second prompt.
    func requestMicrophoneAccess()
    func startRecordingVideo()
    /// `clockOffsetMillis` is camera clock − director clock as the director
    /// measured it for this stop, so the clip's last frame is pinned to the
    /// director's clock. Nil when the stop was not synced.
    func stopRecordingVideo(_ shouldSendVideo: Bool, clockOffsetMillis: Int64?)
    /// Multicam only: the sync metadata for the recording about to start, so
    /// the pipeline stamps the .mov and saves it under the director's file name.
    /// Cleared (nil) for ordinary single-camera recording — never called
    /// there, so that path is byte-identical.
    func setVideoSyncMetadata(_ metadata: CaptureSyncMetadata?)
    /// Multicam only: retune the live preview encoder (resolution/bitrate/fps)
    /// for tiered director previews. Never called in a single-camera session.
    func applyStreamProfile(_ profile: StreamProfile)

    func setZoom(zoomFactor: CGFloat) async throws -> (CGFloat, CameraLensType, RemoteCmd.ZoomRange)
    /// Auto (EV bias) or Manual (shutter + ISO) exposure. The device clamps
    /// into its active format's range; the state reply carries the truth.
    func setExposure(_ intent: ExposureIntent) async throws
    /// Portrait's rig setting, the f-number of the blur. The camera clamps it
    /// into the range it reports; the state reply's `portrait` block carries
    /// the applied value.
    func setPortrait(aperture: Float) async
    /// Sets the focus/exposure point of interest from a monitor tap. `x`/`y` are
    /// normalized (0..1) in the upright display image, origin top-left.
    /// Fire-and-forget: a no-op if the active device has no point of interest.
    func focusAtPoint(x: Float, y: Float) async throws
    func switchLens(to lensType: CameraLensType) async throws -> (CameraLensType, [CameraLensType], CGFloat, RemoteCmd.ZoomRange)
    func toggleFlash() async throws -> AVCaptureDevice.FlashMode
    func toggleTorch() async throws -> AVCaptureDevice.TorchMode
    func toggleCamera() async throws -> (AVCaptureDevice.FlashMode?, AVCaptureDevice.Position)
    /// All selectable local cameras, in stable discovery order (a Mac exposes
    /// N devices; an iPhone its front/back pair).
    func availableCameraDevices() async -> [CameraDeviceDescriptor]
    /// The active device, or nil before setup completes.
    func currentCameraDevice() async -> CameraDeviceDescriptor?
    /// Switches capture to the device with this uniqueID, falling back to a
    /// same-position or first-available device if it vanished (unplugged).
    func selectCameraDevice(uniqueID: String) async throws -> CameraSelectionResult
    /// Whether a video frame arrives within `timeout` from now. A camera can
    /// accept the input swap and still never deliver (a wedged virtual
    /// camera) — switch responses are only successful once this confirms.
    func awaitFrameDelivery(timeout: TimeInterval) async -> Bool
    func setVideoQuality(resolution: VideoResolution, frameRate: VideoFrameRate) async -> (VideoResolution, VideoFrameRate)?
    func setPhotoQuality(format: PhotoFormat, hdrMode: HDRMode) async -> (PhotoFormat, HDRMode)?
    func setAspectRatio(_ ratio: AspectRatio) async -> AspectRatio
    func gatherAllCameraCapabilities() async
    func gatherCurrentCameraCapabilities() async -> RemoteCmd.CameraCapabilitiesResp?
    /// The pipeline's recording truth: non-nil exactly while a clip is being
    /// written, carrying the first-written-frame instant. Feeds the camera's
    /// `CameraStateReport` — the one wire channel for recording state.
    func currentRecordingStartedAt() -> Date?

    func getCurrentZoomFactor() async -> CGFloat
    func getMinZoomFactor() async -> CGFloat
    func getMaxZoomFactor() async -> CGFloat
    func getCurrentLensType() async -> CameraLensType
    func getAvailableLensTypes() async -> [CameraLensType]
    func getZoomStops() async -> [CGFloat]
    func getWideAngleZoomFactor() async -> CGFloat

    /// Applies and persists the local-preview mode (on / standby). Standby
    /// stops only the camera's own on-screen preview compositing — the capture
    /// session and the frames streamed to the monitor are untouched. Persisted
    /// on the camera device, so it survives relaunch.
    func setPreviewMode(_ mode: CameraPreviewMode) async
    /// The persisted local-preview mode.
    func currentPreviewMode() async -> CameraPreviewMode

    /// Drives the on-phone countdown overlay/chime for timer captures.
    /// value > 0: tick; 0: fired; < 0: cancelled.
    func updateTimerCountdown(value: Int)
    func playCountdownChime(remaining: Int)
    func restoreTorchAfterCountdown()

    /// Leave the camera screen (e.g. the peer refused the camera role).
    func exitCamera()

    /// Shoot with the back and the front camera at once, or go back to one.
    /// Throws when this camera cannot (the state reply's `dualCamera` block
    /// says whether it can, and whether it is).
    func setDualCamera(_ enabled: Bool) async throws
    /// The camera the session should drive right now. Itself, except for a
    /// phone shooting with both cameras, whose back camera stands in for it.
    var activeControl: CameraControlling { get }
}

// The production implementation is `CameraRig` (CameraRig.swift) — a plain,
// non-UI object; the loopback tests drive these states through fakes.

extension CameraControlling {
    func setDualCamera(_ enabled: Bool) async throws { throw DualCameraError.unsupported }
    var activeControl: CameraControlling { self }

    /// A stop nobody synced: the clip ends without a pin on its last frame.
    func stopRecordingVideo(_ shouldSendVideo: Bool) {
        stopRecordingVideo(shouldSendVideo, clockOffsetMillis: nil)
    }
}
