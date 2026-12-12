//
//  SessionTestSupport.swift
//  RemoteShutterTests
//
//  Shared fakes and helpers for driving SessionCoordinator in tests.
//

import Foundation
import XCTest
import MPCCompat
import Stormo
import AVFoundation
import Combine

// MARK: - Waiting for a condition

/// How long a test waits for a condition before giving up. It only stops a
/// hung test: nothing is timed against it, so a slow runner just waits longer.
let conditionCeiling: TimeInterval = 10

/// Polls `condition` until it holds, suspending between polls so actors and
/// off-actor tasks run. Returns the final value for the caller to assert.
@discardableResult
func eventually(timeout: TimeInterval = conditionCeiling,
                _ condition: () async -> Bool) async -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

/// `eventually` for a condition fed by main-queue hops or main run-loop
/// timers: each poll turns the main run loop first.
@discardableResult
func eventuallyOnMain(timeout: TimeInterval = conditionCeiling,
                      _ condition: @escaping () -> Bool) async -> Bool {
    await eventually(timeout: timeout) {
        await MainActor.run {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
            return condition()
        }
    }
}

/// Synchronous `eventuallyOnMain`, for tests already on the main thread.
@discardableResult
func turnRunLoopUntil(timeout: TimeInterval = conditionCeiling,
                      _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !condition() && Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    return condition()
}

@testable import RemoteShutter

// MARK: - Fake transport

class FakeMultipeerService: MultipeerServiceProtocol {
    weak var delegate: MultipeerServiceDelegate?
    var session: MCSession!
    var connectedPeers: [MCPeerID] = []
    var progressCancellables = Set<AnyCancellable>()

    // Recording
    var sentMessages: [(msg: Message, peers: [MCPeerID], mode: MCSessionSendDataMode)] = []
    var stopSessionCalled = false
    var disconnectCalled = false
    /// How many times a radio was (re)started. A count rather than a flag: what
    /// tests need to see is that discovery was rebuilt, which a latch set by the
    /// first start cannot show.
    var discoveryStarts = 0
    var stopAdvertisingAndBrowsingCalled = false
    var invitedPeers: [(peer: MCPeerID, timeout: TimeInterval)] = []
    /// What `send` reports back; false unless a test opts into a working link.
    var sendResult = false

    func startAdvertisingOnly(discoveryInfo: [String: String]?) { discoveryStarts += 1 }
    func startBrowsingOnly() { discoveryStarts += 1 }
    func stopAdvertisingAndBrowsing() { stopAdvertisingAndBrowsingCalled = true }
    func disconnect() { disconnectCalled = true }
    func stopSession() { stopSessionCalled = true }
    func invitePeer(_ peer: MCPeerID, timeout: TimeInterval) {
        invitedPeers.append((peer, timeout))
    }
    func send(_ msg: Message, to peers: [MCPeerID],
              mode: MCSessionSendDataMode) -> Bool {
        sentMessages.append((msg, peers, mode))
        return sendResult
    }
    func sendResource(at url: URL, withName name: String,
                      toPeer peer: MCPeerID,
                      completion: @escaping (Error?) -> Void) -> Progress? { return nil }
}

// MARK: - Fake AlertPresenter

class FakeAlertHandle: AlertHandle, @unchecked Sendable {
    var currentTitle: String?
    var dismissed = false
    init(title: String) { self.currentTitle = title }
}

class FakeAlertPresenter: AlertPresenting, @unchecked Sendable {
    var shownAlerts: [FakeAlertHandle] = []
    var shownErrors: [String] = []
    func showAlert(title: String) -> AlertHandle {
        let handle = FakeAlertHandle(title: title)
        shownAlerts.append(handle)
        return handle
    }
    func updateAlert(_ handle: AlertHandle, title: String) {
        (handle as? FakeAlertHandle)?.currentTitle = title
    }
    func dismissAlert(_ handle: AlertHandle) {
        (handle as? FakeAlertHandle)?.dismissed = true
    }
    func showError(title: String) {
        shownErrors.append(title)
    }
}

// MARK: - Fake ScannerLobby

/// Plain fake for the session's lobby seam — no UIKit involved.
class FakeScannerLobby: ScannerLobby, @unchecked Sendable {
    let peerID = MCPeerID(displayName: "FakeLobby")
    var role: DeviceRole = .monitor
    let scannerViewModel = DeviceScannerViewModel()

    var roleScreenShown = 0
    var returnsToLobby = 0
    var scanningErrors = 0
    var collectedReports: [[MCPeerID]] = []
    var failedPeers: [MCPeerID] = []
    var rearmReports: [[MCPeerID]] = []

    func goToRole() { roleScreenShown += 1 }
    func returnToLobby() { returnsToLobby += 1 }
    func presentScanningError() { scanningErrors += 1 }
    func didCollectMulticamCameras(_ peers: [MCPeerID]) { collectedReports.append(peers) }
    func didFailMulticamCamera(_ peer: MCPeerID) { failedPeers.append(peer) }
    func rearmMulticamScanner(liveLinks: [MCPeerID]) { rearmReports.append(liveLinks) }
}

// MARK: - Fake camera (CameraControlling)

/// Async fake for the camera seam: records every call, returns canned
/// values, never touches AVFoundation. Shared by the session, loopback and
/// watch state tests.
class FakeCameraControlling: CameraControlling, @unchecked Sendable {
    var currentCameraMode: RecordingMode = .Photo
    var isRecording = false
    let cameraViewModel = CameraViewModel()

    var takePictureCalls: [Bool] = []
    var startRecordingCalls = 0
    var stopRecordingCalls: [Bool] = []
    var updateStatusCalls = 0
    var exitCameraCalls = 0
    var countdownTicks: [Int] = []
    var gatherCapabilitiesCalls = 0
    var zoomCalls: [CGFloat] = []
    var focusCalls: [CGPoint] = []
    var lensSwitches: [CameraLensType] = []
    var torchToggles = 0
    var chimes: [Int] = []
    var torchRestores = 0

    /// The camera's reported recording truth, carried in `CameraStateReport`
    /// (the one recording-truth channel). Set before driving.
    var reportedRecordingStartedAt: Date?

    func currentRecordingStartedAt() -> Date? { reportedRecordingStartedAt }

    var photoBytes = Data([0xFF, 0xD8, 0xFF, 0xE0])
    var torchActive = false
    var flashMode: AVCaptureDevice.FlashMode = .off
    var errorToThrow: Error?

    func isTorchActive() async -> Bool { torchActive }
    func currentFlashMode() async -> AVCaptureDevice.FlashMode { flashMode }

    func updateCameraStatus() { updateStatusCalls += 1 }
    func takePicture(_ sendMediaToRemote: Bool) { takePictureCalls.append(sendMediaToRemote) }
    // Mirrors the pipeline contract: the recording truth is set before the
    // start ack goes out and cleared when the stop lands, so the camera's
    // state reports (the truth channel) match what was commanded.
    var isMicrophoneAuthorized = true
    var microphoneAccessRequests = 0
    func requestMicrophoneAccess() { microphoneAccessRequests += 1 }

    func startRecordingVideo() {
        startRecordingCalls += 1
        if reportedRecordingStartedAt == nil { reportedRecordingStartedAt = Date() }
    }
    var stopClockOffsets: [Int64?] = []
    func stopRecordingVideo(_ shouldSendVideo: Bool, clockOffsetMillis: Int64?) {
        stopRecordingCalls.append(shouldSendVideo)
        stopClockOffsets.append(clockOffsetMillis)
        reportedRecordingStartedAt = nil
    }
    var videoSyncMetadata: CaptureSyncMetadata?
    func setVideoSyncMetadata(_ metadata: CaptureSyncMetadata?) { videoSyncMetadata = metadata }
    var appliedProfiles: [StreamProfile] = []
    func applyStreamProfile(_ profile: StreamProfile) { appliedProfiles.append(profile) }

    // swiftlint:disable:next large_tuple
    /// The exposure block this fake advertises (nil = no exposure control),
    /// and the intents it was asked to apply. A phone-shaped block by default
    /// so the director's gate is open in loopback tests.
    var exposureState: ExposureState? = ExposureState(
        mode: .auto, bias: 0, minBias: -8, maxBias: 8, targetOffset: 0, supportsManual: true,
        durationSeconds: 1.0 / 120, iso: 64, minDurationSeconds: 1.0 / 10_000, maxDurationSeconds: 1.0,
        minISO: 32, maxISO: 3200, maxFrameDurationSeconds: 1.0 / 30)
    var exposureIntents: [ExposureIntent] = []
    func setExposure(_ intent: ExposureIntent) async throws {
        if let errorToThrow { throw errorToThrow }
        exposureIntents.append(intent)
        switch intent {
        case let .auto(bias): exposureState?.mode = .auto; exposureState?.bias = bias
        case let .manual(duration, iso):
            exposureState?.mode = .manual
            if duration > 0 { exposureState?.durationSeconds = duration }
            if iso > 0 { exposureState?.iso = iso }
        }
    }

    /// The Portrait block this fake advertises (nil = no Portrait; set one to
    /// make it a Portrait camera), and the f-numbers it was asked to apply.
    var portraitState: PortraitState?

    /// The both-cameras switch this camera reports; nil = it has none.
    var dualCameraState: DualCameraState?
    var dualCameraCalls: [Bool] = []
    func setDualCamera(_ enabled: Bool) async throws {
        dualCameraCalls.append(enabled)
        if let errorToThrow { throw errorToThrow }
        dualCameraState?.enabled = enabled
    }
    var portraitRequests: [Float] = []
    func setPortrait(aperture: Float) async {
        portraitRequests.append(aperture)
        guard let state = portraitState else { return }
        portraitState?.aperture = min(max(aperture, state.minAperture), state.maxAperture)
    }

    func setZoom(zoomFactor: CGFloat) async throws -> (CGFloat, CameraLensType, RemoteCmd.ZoomRange) {
        if let errorToThrow { throw errorToThrow }
        zoomCalls.append(zoomFactor)
        return (zoomFactor, .wideAngle, RemoteCmd.ZoomRange(minZoom: 1, maxZoom: 10))
    }
    func focusAtPoint(x: Float, y: Float) async throws {
        if let errorToThrow { throw errorToThrow }
        focusCalls.append(CGPoint(x: CGFloat(x), y: CGFloat(y)))
    }
    // swiftlint:disable:next large_tuple
    func switchLens(to lensType: CameraLensType) async throws -> (CameraLensType, [CameraLensType], CGFloat, RemoteCmd.ZoomRange) {
        if let errorToThrow { throw errorToThrow }
        lensSwitches.append(lensType)
        return (lensType, [.wideAngle, lensType], 1.0, RemoteCmd.ZoomRange(minZoom: 1, maxZoom: 10))
    }
    func toggleFlash() async throws -> AVCaptureDevice.FlashMode {
        if let errorToThrow { throw errorToThrow }
        flashMode = flashMode == .off ? .on : .off
        return flashMode
    }
    func toggleTorch() async throws -> AVCaptureDevice.TorchMode {
        if let errorToThrow { throw errorToThrow }
        torchToggles += 1
        torchActive.toggle()
        return torchActive ? .on : .off
    }
    /// When false, the toggle leaves the active device unchanged — the
    /// engine's runtime-error revert restored the previous device underneath.
    var toggleSticks = true
    func toggleCamera() async throws -> (AVCaptureDevice.FlashMode?, AVCaptureDevice.Position) {
        if let errorToThrow { throw errorToThrow }
        if toggleSticks, let next = availableDevices.first(where: { $0.uniqueID != activeDeviceID }) {
            activeDeviceID = next.uniqueID
        }
        return (flashMode, .back)
    }

    /// iPhone-shaped by default; tests reshape this to a Mac (N devices,
    /// `.unspecified` positions) to exercise the device-selection paths.
    var availableDevices: [CameraDeviceDescriptor] = [
        CameraDeviceDescriptor(uniqueID: "fake-back", localizedName: "Back Camera",
                               position: .back, deviceType: .builtInWideAngleCamera),
        CameraDeviceDescriptor(uniqueID: "fake-front", localizedName: "Front Camera",
                               position: .front, deviceType: .builtInWideAngleCamera)
    ]
    var activeDeviceID = "fake-back"
    var deviceSelections: [String] = []

    func availableCameraDevices() async -> [CameraDeviceDescriptor] { availableDevices }
    func currentCameraDevice() async -> CameraDeviceDescriptor? {
        availableDevices.first { $0.uniqueID == activeDeviceID }
    }
    func selectCameraDevice(uniqueID: String) async throws -> CameraSelectionResult {
        if let errorToThrow { throw errorToThrow }
        deviceSelections.append(uniqueID)
        // Mirrors the engine: explicitly selecting a suspended device errors.
        if let requested = availableDevices.first(where: { $0.uniqueID == uniqueID }),
           requested.isSuspended {
            throw NSError(domain: "\(requested.localizedName) is unavailable (suspended)", code: 0, userInfo: nil)
        }
        let fallbackPosition = availableDevices.first { $0.uniqueID == activeDeviceID }?.position ?? .unspecified
        guard let device = CameraDeviceDescriptor.resolveSelection(
                requestedID: uniqueID, available: availableDevices, fallbackPosition: fallbackPosition) else {
            throw NSError(domain: "No camera device available", code: 0, userInfo: nil)
        }
        activeDeviceID = device.uniqueID
        return CameraSelectionResult(
            device: device,
            flashMode: device.position == .back ? flashMode : nil,
            availableLensTypes: [.wideAngle],
            zoomRange: RemoteCmd.ZoomRange(minZoom: 1, maxZoom: 10),
            currentZoom: 1.0)
    }
    func setVideoQuality(resolution: VideoResolution, frameRate: VideoFrameRate) async -> (VideoResolution, VideoFrameRate)? {
        (resolution, frameRate)
    }
    func setPhotoQuality(format: PhotoFormat, hdrMode: HDRMode) async -> (PhotoFormat, HDRMode)? {
        (format, hdrMode)
    }
    /// False simulates a legacy peer whose capabilities carry no device list
    /// — the monitor must never send SelectCameraDevice to it.
    var advertisesCameraDevices = true

    /// False simulates a peer whose capabilities omit focus-point support — the
    /// monitor must never send FocusAtPoint to it (old peers decode it as
    /// TakePicture).
    var advertisesFocusPoint = true

    /// False simulates a peer whose capabilities omit preview-mode support — the
    /// monitor must never send SetCameraPreviewMode to it.
    var advertisesPreviewMode = true

    /// False simulates a peer that predates synced capture — the director
    /// leaves it out of every shot.
    var advertisesMulticam = true

    /// Records every applied preview mode. Lock-backed: `setPreviewMode` is
    /// called from the coordinator's actor context while the test body reads
    /// this from the test thread (a bare array races under TSan).
    private let previewModeCallsStorage = Locked<[CameraPreviewMode]>([])
    var previewModeCalls: [CameraPreviewMode] { previewModeCallsStorage.value }
    /// The persisted mode this fake reports (advertised in capabilities and
    /// returned by `currentPreviewMode`). Written on the actor, read on the actor.
    var storedPreviewMode: CameraPreviewMode = .on

    func setPreviewMode(_ mode: CameraPreviewMode) async {
        storedPreviewMode = mode
        previewModeCallsStorage.mutate { $0.append(mode) }
    }
    func currentPreviewMode() async -> CameraPreviewMode { storedPreviewMode }

    /// Devices that accept the input swap but never deliver a frame (a
    /// wedged virtual camera). While one is active, awaitFrameDelivery fails.
    var stalledDeviceIDs: Set<String> = []

    func awaitFrameDelivery(timeout: TimeInterval) async -> Bool {
        !stalledDeviceIDs.contains(activeDeviceID)
    }

    var aspectRatio: AspectRatio = .sixteenNine
    func setAspectRatio(_ ratio: AspectRatio) async -> AspectRatio { aspectRatio = ratio; return ratio }
    func gatherAllCameraCapabilities() async { gatherCapabilitiesCalls += 1 }
    func gatherCurrentCameraCapabilities() async -> RemoteCmd.CameraCapabilitiesResp? {
        let entries: [RemoteCmd.CameraDeviceEntry] = advertisesCameraDevices
            ? availableDevices.map {
                RemoteCmd.CameraDeviceEntry(
                    uniqueID: $0.uniqueID,
                    localizedName: $0.localizedName,
                    positionRaw: $0.position.rawValue,
                    isActive: $0.uniqueID == activeDeviceID,
                    isSuspended: $0.isSuspended,
                    info: nil)
            }
            : []
        return RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: nil,
            currentCamera: .back, currentLens: lensSwitches.last ?? .wideAngle,
            currentZoom: zoomCalls.last ?? 1.0,
            cameraDevices: entries,
            activeDeviceID: advertisesCameraDevices ? activeDeviceID : nil,
            supportsFocusPoint: advertisesFocusPoint,
            supportsPreviewMode: advertisesPreviewMode,
            supportsMulticam: advertisesMulticam,
            previewMode: storedPreviewMode,
            torchOn: torchActive,
            flashMode: flashMode,
            aspectRatio: aspectRatio,
            exposure: exposureState,
            portrait: portraitState,
            dualCamera: dualCameraState,
            error: nil)
    }

    func getCurrentZoomFactor() async -> CGFloat { zoomCalls.last ?? 1.0 }
    func getMinZoomFactor() async -> CGFloat { 1.0 }
    func getMaxZoomFactor() async -> CGFloat { 10.0 }
    func getCurrentLensType() async -> CameraLensType { .wideAngle }
    func getAvailableLensTypes() async -> [CameraLensType] { [.wideAngle] }
    func getZoomStops() async -> [CGFloat] { [1.0, 2.0] }
    func getWideAngleZoomFactor() async -> CGFloat { 1.0 }

    func updateTimerCountdown(value: Int) { countdownTicks.append(value) }
    func playCountdownChime(remaining: Int) { chimes.append(remaining) }
    func restoreTorchAfterCountdown() { torchRestores += 1 }
    func exitCamera() { exitCameraCalls += 1 }
}

// MARK: - Recording watch pusher

class RecordingWatchPusher: WatchStatePushing {
    var pushedSnapshots: [WatchCameraStateSnapshot] = []
    var disconnectedPushes = 0

    var lastEvent: RemoteShutter_WatchEventType? { pushedSnapshots.last(where: { $0.event != .unknown })?.event }
    var allEvents: [RemoteShutter_WatchEventType] { pushedSnapshots.map(\.event).filter { $0 != .unknown } }

    func pushCameraState(_ snapshot: WatchCameraStateSnapshot) {
        pushedSnapshots.append(snapshot)
    }
    func pushDisconnectedState() {
        disconnectedPushes += 1
    }
}

// MARK: - Coordinator test harness

/// A coordinator wired to fakes, plus the fakes themselves for assertions.
struct CoordinatorHarness {
    let coordinator: SessionCoordinator
    let fakeMP: FakeMultipeerService
    let alerts: FakeAlertPresenter
    let lobby: FakeScannerLobby
    let lobbyWrapper: WeakScannerLobby
    let peer: MCPeerID

    /// Enqueue-and-drain: delivers through the same FIFO inbox production uses.
    func deliver(_ msg: Message) async {
        coordinator.tell(msg)
        await coordinator.waitForIdle()
        // Pump main briefly for OperationQueue.main hops (alerts, lobby calls).
        await MainActor.run { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02)) }
    }

    func currentState() async -> SessionState {
        await coordinator.currentState()
    }

    func stateName() async -> RemoteCamState {
        await coordinator.currentStateName()
    }
}

func makeCoordinatorHarness() async -> CoordinatorHarness {
    let coordinator = SessionCoordinator()
    let fakeMP = FakeMultipeerService()
    let alerts = FakeAlertPresenter()
    let lobby = FakeScannerLobby()
    let peer = MCPeerID(displayName: "TestPeer")

    fakeMP.connectedPeers = [peer]
    fakeMP.sendResult = true

    await coordinator.setMultipeerService(fakeMP)
    await coordinator.setAlertPresenter(alerts)

    return CoordinatorHarness(
        coordinator: coordinator,
        fakeMP: fakeMP,
        alerts: alerts,
        lobby: lobby,
        lobbyWrapper: WeakScannerLobby(lobby),
        peer: peer)
}

// MARK: - Director display

/// Records what the director publishes; shared by the director unit tests and
/// the loopback suite.
final class FakeMulticamDisplay: MulticamDisplay, @unchecked Sendable {
    var lastLanes: [MulticamLaneInfo] = []
    var capturing = false
    var recording = false

    var availablePeers: [MCPeerID] = []
    var rigSettings: RigSettingsSnapshot?
    var didExit = false

    func applyLanes(_ lanes: [MulticamLaneInfo]) { lastLanes = lanes }
    func applyShutterState(capturing: Bool, recording: Bool) {
        self.capturing = capturing
        self.recording = recording

    }
    func applyAvailablePeers(_ peers: [MCPeerID]) { availablePeers = peers }
    func applyRigSettings(_ settings: RigSettingsSnapshot) { rigSettings = settings }
    var transientErrors: [String] = []
    func showTransientError(_ message: String) { transientErrors.append(message) }
    func exitMulticam() { didExit = true }
}

// MARK: - Capture tally scratch suite

extension XCTestCase {
    /// Points `CaptureTally` at a scratch suite for this test's lifetime, so
    /// collect paths that report a verified save never touch the real
    /// defaults (and never schedule a real review sheet mid-suite). Returns
    /// the scratch defaults for assertions.
    @discardableResult
    func useScratchCaptureTally() -> UserDefaults {
        let name = "CaptureTallyScratch-\(UUID().uuidString)"
        let scratch = UserDefaults(suiteName: name)!
        CaptureTally.defaults = scratch
        addTeardownBlock {
            CaptureTally.defaults = .standard
            scratch.removePersistentDomain(forName: name)
        }
        return scratch
    }
}
