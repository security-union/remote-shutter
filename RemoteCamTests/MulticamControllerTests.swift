//
//  MulticamControllerTests.swift
//  RemoteShutterTests
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

import MPCCompat
import Stormo
import XCTest
@testable import RemoteShutter

/// Captures what the controller pushes to the screen.
/// Records which peers' frame sinks fired — the test stand-in for the view
/// controller's per-lane decoders. Reads happen after `waitForIdle`.
private final class FrameSinkCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _peers: [MCPeerID] = []
    var peers: [MCPeerID] { lock.lock(); defer { lock.unlock() }; return _peers }
    func record(_ peer: MCPeerID) { lock.lock(); _peers.append(peer); lock.unlock() }
}

final class MulticamControllerTests: XCTestCase {

    private let camA = MCPeerID(displayName: "CameraA")
    private let camB = MCPeerID(displayName: "CameraB")

    override func setUp() {
        super.setUp()
        useScratchCaptureTally()
        // The rig timer seeds from the shared preference; tests start from off.
        UserDefaults.standard.removeObject(forKey: TimerPreference.key)
        UserDefaults.standard.removeObject(forKey: RigStandbyPreference.key)
        UserDefaults.standard.removeObject(forKey: RigModePreference.key)
        UserDefaults.standard.removeObject(forKey: ExposureControlsPreference.key)
        // "Send Media to Remote" is read per shot; tests start from the default (on).
        UserDefaults.standard.removeObject(forKey: SendMediaPreference.key)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: SendMediaPreference.key)
        UserDefaults.standard.removeObject(forKey: RigStandbyPreference.key)
        UserDefaults.standard.removeObject(forKey: RigModePreference.key)
        UserDefaults.standard.removeObject(forKey: ExposureControlsPreference.key)
        super.tearDown()
    }

    /// The EXPOSURE tile: remembered like the timer, offered only when the
    /// focused camera reports a block, and turning it off hands every camera
    /// that is in Manual back to Auto so none is left at a fixed shutter.
    func testExposureTileIsRememberedOfferedPerCameraAndReleasesManualOnOff() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        func caps(_ exposure: ExposureState?) -> RemoteCmd.CameraCapabilitiesResp {
            RemoteCmd.CameraCapabilitiesResp(
                frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
                supportsMulticam: true, exposure: exposure, error: nil)
        }
        let manual = ExposureState(
            mode: .manual, bias: 0, minBias: -8, maxBias: 8, targetOffset: 0, supportsManual: true,
            durationSeconds: 1.0 / 60, iso: 200, minDurationSeconds: 1.0 / 8000, maxDurationSeconds: 1,
            minISO: 32, maxISO: 3200, maxFrameDurationSeconds: 1.0 / 30)
        controller.didReceiveMessage(caps(manual), from: camA)
        controller.didReceiveMessage(caps(nil), from: camB)
        await controller.setFocusedPeer(camA)
        await controller.waitForIdle()

        var settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertTrue(settings.exposureAvailable, "the focused camera reports a block")
        XCTAssertFalse(settings.exposureControlsOn, "off by default")

        controller.setExposureControls(true)
        await controller.waitForIdle()
        XCTAssertTrue(ExposureControlsPreference.isOn, "remembered for the next session")
        settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertTrue(settings.exposureControlsOn)

        await controller.setFocusedPeer(camB)
        await controller.waitForIdle()
        settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertFalse(settings.exposureAvailable, "a camera without the block offers no tile")

        transport.sentMessages.removeAll()
        controller.setExposureControls(false)
        await controller.waitForIdle()
        let released = sent(transport, RemoteCmd.SetExposure.self)
        XCTAssertEqual(released.map(\.peers), [[camA]], "only the camera in Manual is told")
        XCTAssertEqual((released.first?.msg as? RemoteCmd.SetExposure)?.intent, .auto(bias: 0))
        XCTAssertFalse(ExposureControlsPreference.isOn)
    }

    /// Rig standby is remembered like the timer: a director that was left in
    /// standby opens in standby and puts every joining camera there, and a
    /// tray tap updates the stored preference.
    func testRigStandbyIsRememberedAcrossSessions() async {
        RigStandbyPreference.isOn = true
        let (controller, transport, _) = await makeController(peers: [camA])
        let caps = RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
            supportsPreviewMode: true, supportsMulticam: true, error: nil)
        controller.didReceiveMessage(caps, from: camA)
        await controller.waitForIdle()

        let standby = sent(transport, RemoteCmd.SetCameraPreviewMode.self)
            .compactMap { ($0.msg as? RemoteCmd.SetCameraPreviewMode)?.mode }
        XCTAssertEqual(standby, [.standby], "a joining camera is put in the remembered standby")
        let settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertTrue(settings.standbyOn)

        controller.setRigStandby(false)
        await controller.waitForIdle()
        XCTAssertFalse(RigStandbyPreference.isOn, "the tray tap is what the next session remembers")
    }

    /// PHOTO/VIDEO is remembered like standby: a director left in video opens
    /// in video and switches every joining camera to it, and the toggle
    /// updates what the next session opens in.
    func testRigModeIsRememberedAcrossSessions() async {
        RigModePreference.mode = .video
        let (controller, transport, _) = await makeController(peers: [camA])
        let caps = RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
            supportsMulticam: true, cameraMode: .Photo, error: nil)
        controller.didReceiveMessage(caps, from: camA)
        await controller.waitForIdle()

        let modes = sent(transport, RemoteCmd.SetCameraMode.self)
            .compactMap { ($0.msg as? RemoteCmd.SetCameraMode)?.mode }
        XCTAssertEqual(modes, [.Video], "a joining camera is switched to the remembered mode")

        controller.setCameraMode(.Photo)
        await controller.waitForIdle()
        XCTAssertEqual(RigModePreference.mode, .photo, "the toggle is what the next session remembers")
    }

    func testRigModePreferenceKeepsOnlyPhotoAndVideo() {
        XCTAssertEqual(RigModePreference.mode, .photo, "unset opens in photo")
        RigModePreference.mode = .video
        XCTAssertEqual(RigModePreference.mode, .video)
        RigModePreference.mode = .portrait
        XCTAssertEqual(RigModePreference.mode, .photo, "portrait is not remembered")
    }

    private func makeController(peers: [MCPeerID])
        async -> (MulticamController, FakeMultipeerService, FakeMulticamDisplay) {
        let controller = MulticamController()
        let transport = FakeMultipeerService()
        transport.sendResult = true
        transport.connectedPeers = peers
        let display = FakeMulticamDisplay()
        await controller.setDisplay(display)
        // Never touch the real Photos library from a test: clips "import" fine
        // and stills "save" fine.
        await controller.setVideoImporter { _, _, completion in completion(.saved) }
        await controller.setPhotoSaver { _, _, completion in completion(true) }
        await controller.install(transport: transport, initialPeers: peers)
        await controller.waitForIdle()
        return (controller, transport, display)
    }

    private func sent<T>(_ transport: FakeMultipeerService, _ type: T.Type)
        -> [(msg: Message, peers: [MCPeerID], mode: MCSessionSendDataMode)] {
        transport.sentMessages.filter { $0.msg is T }
    }

    /// The camera's answer to one control command: its state, tagged with the
    /// action (and why it was refused, if it was).
    private func reply(_ caps: RemoteCmd.CameraCapabilitiesResp, to action: RemoteShutter_CommandAction,
                       error: Error? = nil) -> RemoteCmd.CameraCapabilitiesResp {
        caps.inReplyTo = action
        caps.error = error
        return caps
    }

    /// Pump the main run loop until `condition` holds — the controller
    /// publishes to the display via a main-queue hop whose timing varies under
    /// suite load, so fixed sleeps flake.
    private func pumpMainUntil(_ condition: @escaping () -> Bool) async {
        await eventuallyOnMain(condition)
    }

    // MARK: - Handshake

    func testInstallSeedsLaneAndHandshakesEveryCamera() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])

        let lanes = await controller.lanesForTesting()
        XCTAssertEqual(Set(lanes.map(\.peerID)), [camA, camB])

        // Each camera is asked for capabilities, exactly addressed to itself.
        let requests = sent(transport, RemoteCmd.RequestCameraCapabilities.self)
        XCTAssertEqual(Set(requests.flatMap(\.peers)), [camA, camB])
        for req in requests { XCTAssertEqual(req.peers.count, 1) }

        // And discovery keeps running so more cameras can be added later.
        XCTAssertGreaterThanOrEqual(transport.discoveryStarts, 1)
    }

    func testFirstCameraIsFocused() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        let focused = await controller.focusedPeerForTesting()
        XCTAssertEqual(focused, camA)
    }

    /// `isFocused` is derived from `focusedPeer` in the render, never stored:
    /// the entry snapshot already carries it (this pinned a real bug — the
    /// stored-flag version published every lane unfocused until a tile tap).
    func testFocusIsDerivedInTheEntrySnapshot() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        let lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.first { $0.peerID == camA }?.isFocused, true,
                       "the first camera renders focused the moment the screen opens")
        XCTAssertEqual(lanes.first { $0.peerID == camB }?.isFocused, false)
    }

    // MARK: - Rig timer preference (shared with the classic remote)

    func testRigTimerSeedsFromAndPersistsTheSharedPreference() async {
        TimerPreference.seconds = 5
        let (controller, _, _) = await makeController(peers: [camA])
        let seeded = await controller.rigTimerForTesting()
        XCTAssertEqual(seeded, 5, "the classic remote's preset applies to the rig")

        controller.setRigTimer(10)
        await controller.waitForIdle()
        XCTAssertEqual(TimerPreference.seconds, 10,
                       "changing it in multicam persists the one shared preference")
    }

    // MARK: - "Send Media to Remote" (shared with the classic remote)

    /// The setting rides every scheduled capture and stop, so each camera
    /// decides per shot whether to push its still/clip back. Off keeps footage
    /// on the cameras only — no duplicate on the director.
    func testSendMediaOffRidesTheScheduledCapture() async {
        SendMediaPreference.isEnabled = false
        let (controller, transport, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()

        let captures = sent(transport, RemoteCmd.ScheduledCapture.self)
            .compactMap { $0.msg as? RemoteCmd.ScheduledCapture }
        XCTAssertEqual(captures.map(\.sendMediaToPeer), [false],
                       "the director's setting travels with the shot")
    }

    // MARK: - File names (composed here, written by the cameras)

    private func scheduledCaptures(_ transport: FakeMultipeerService) -> [RemoteCmd.ScheduledCapture] {
        sent(transport, RemoteCmd.ScheduledCapture.self).compactMap { $0.msg as? RemoteCmd.ScheduledCapture }
    }

    /// One shot, one date and time on every camera; each camera's own name
    /// leads, so its files group and the shot still matches across.
    func testAShotNamesEveryCamerasFileFromOneInstant() async throws {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()

        let captures = scheduledCaptures(transport)
        XCTAssertEqual(captures.count, 2)
        let fields = captures.map { $0.fileName.split(separator: "_").map(String.init) }
        XCTAssertEqual(Set(fields.map { $0[1] }), ["CameraA", "CameraB"])
        XCTAssertEqual(Set(fields.map { $0[2] }).count, 1, "one date and time for the shot: \(fields)")
        // The same instant travels as a number, and it is the one in the name.
        XCTAssertEqual(Set(captures.map(\.firedAtUnixMillis)).count, 1)
        for (capture, parts) in zip(captures, fields) {
            let firedAt = Date(timeIntervalSince1970: Double(capture.firedAtUnixMillis) / 1000)
            XCTAssertEqual(capture.fileName,
                           CaptureFileName.make(cameraName: parts[1], firedAt: firedAt, nonce: parts[3]))
        }
    }

    /// Every phone on iOS 16+ is called "iPhone" until someone renames it:
    /// two of them in one shot must not write the same file name.
    func testTwoCamerasWithTheSameNameGetDifferentFileNames() async {
        let first = MCPeerID(displayName: "iPhone"), second = MCPeerID(displayName: "iPhone")
        let (controller, transport, _) = await makeController(peers: [first, second])
        await controller.seedLaneForTesting(first, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(second, supportsMulticam: true, offsetMillis: 0)
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()

        let names = scheduledCaptures(transport).map(\.fileName)
        XCTAssertEqual(names.count, 2)
        XCTAssertEqual(Set(names).count, 2, "\(names)")
        XCTAssertTrue(names.allSatisfy { $0.hasPrefix("RS_iPhone_") }, "\(names)")
    }

    /// The director keeps no name: its copy of a still is saved under the
    /// name the camera sends back with it.
    func testACollectedStillIsSavedUnderTheNameItCameBackWith() async {
        SendMediaPreference.isEnabled = true
        let (controller, _, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        let saved = Locked<[String]>([])
        await controller.setPhotoSaver { _, name, completion in
            saved.mutate { $0.append(name) }
            completion(true)
        }

        controller.didReceiveMessage(RemoteCmd.TakePicResp(
            sender: nil, pic: Data([0xFF, 0xD8]), error: nil,
            fileName: "RS_CameraA_20261125-214103_b4cf3ac2"), from: camA)
        await controller.waitForIdle()

        XCTAssertEqual(saved.value, ["RS_CameraA_20261125-214103_b4cf3ac2.jpg"])
    }

    /// A still that comes back with no name, or with one that is not a plain
    /// file name, is still saved, under a name made here.
    func testAStillWithoutAUsableNameIsNamedOnArrival() async {
        SendMediaPreference.isEnabled = true
        let (controller, _, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        let saved = Locked<[String]>([])
        await controller.setPhotoSaver { _, name, completion in
            saved.mutate { $0.append(name) }
            completion(true)
        }

        controller.didReceiveMessage(RemoteCmd.TakePicResp(sender: nil, pic: Data([0xFF, 0xD8])), from: camA)
        controller.didReceiveMessage(RemoteCmd.TakePicResp(
            sender: nil, pic: Data([0xFF, 0xD8]), error: nil, fileName: "../../RS_escape"), from: camA)
        await controller.waitForIdle()

        XCTAssertEqual(saved.value.count, 2)
        for name in saved.value {
            XCTAssertTrue(name.hasPrefix("RS_CameraA_") && name.hasSuffix(".jpg"), name)
        }
    }

    func testSendMediaOffRidesTheScheduledStop() async {
        SendMediaPreference.isEnabled = false
        let (controller, transport, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()?.id
        controller.didReceiveMessage(RemoteCmd.ScheduledRecordingAck(captureId: recID!, isStop: false), from: camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.stopRecording()
        await controller.waitForIdle()

        let stops = sent(transport, RemoteCmd.ScheduledStopRecording.self)
            .compactMap { $0.msg as? RemoteCmd.ScheduledStopRecording }
        XCTAssertEqual(stops.map(\.sendMediaToPeer), [false],
                       "setting off: the camera keeps the clip, the director gets none")
    }

    /// The director is the base clock: a start and a stop each tell every
    /// camera how far its clock is from the director's, so the camera can pin
    /// its first and last frame without remembering anything.
    func testStartAndStopTellEachCameraItsClockOffset() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 1_250)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: -90_000)

        controller.startRecording()
        await controller.waitForIdle()
        let starts = sent(transport, RemoteCmd.ScheduledStartRecording.self)
        XCTAssertEqual(starts.count, 2)
        for start in starts {
            let command = start.msg as? RemoteCmd.ScheduledStartRecording
            XCTAssertEqual(command?.clockOffsetMillis, start.peers.first == camA ? 1_250 : -90_000)
        }

        let recID = await controller.startingStateForTesting()?.id
        for peer in [camA, camB] {
            controller.didReceiveMessage(RemoteCmd.ScheduledRecordingAck(captureId: recID!, isStop: false), from: peer)
        }
        await controller.waitForIdle()
        controller.stopRecording()
        await controller.waitForIdle()

        let stops = sent(transport, RemoteCmd.ScheduledStopRecording.self)
        XCTAssertEqual(stops.count, 2)
        for stop in stops {
            let command = stop.msg as? RemoteCmd.ScheduledStopRecording
            XCTAssertEqual(command?.clockOffsetMillis, stop.peers.first == camA ? 1_250 : -90_000)
        }
    }

    /// Unset (the default) auto-collects, as the director always has.
    func testSendMediaDefaultsOnSoTheDirectorAutoCollects() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()

        let captures = sent(transport, RemoteCmd.ScheduledCapture.self)
            .compactMap { $0.msg as? RemoteCmd.ScheduledCapture }
        XCTAssertEqual(captures.map(\.sendMediaToPeer), [true])
    }

    // MARK: - Capabilities → live

    func testCapabilitiesMarkLaneLinkedAndPingClockWhenMulticam() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        transport.sentMessages.removeAll()

        controller.didReceiveMessage(multicamCaps(), from: camA)
        await controller.waitForIdle()

        let statusA = await controller.statusForTesting(camA)
        XCTAssertEqual(statusA, .linked)
        // A multicam-capable camera gets an immediate clock probe, to itself.
        let pings = sent(transport, RemoteCmd.ClockSyncPing.self)
        XCTAssertEqual(pings.map(\.peers), [[camA]])
    }

    // MARK: - Frame routing (Seam B)

    func testFrameRoutesToItsLaneAndIsAckedOnlyOnceThatLaneConsumedIt() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        // Register a per-lane sink for each camera, mirroring how the view
        // controller wires one at lane creation.
        let collector = FrameSinkCollector()
        let (a, b) = (camA, camB)
        await controller.setFrameSink(for: a) { _ in collector.record(a) }
        await controller.setFrameSink(for: b) { _ in collector.record(b) }
        transport.sentMessages.removeAll()

        controller.didReceiveFrame(sendFrame(), from: camB)
        await controller.waitForIdle()

        XCTAssertEqual(collector.peers, [camB],
                       "the frame reaches only its own lane's decoder, never another's")
        XCTAssertTrue(sent(transport, RemoteCmd.RequestFrame.self).isEmpty,
                      "receipt is not consumption: the credit waits until the lane has shown the frame")

        controller.ackFrame(for: camB)
        await controller.waitForIdle()

        let acks = sent(transport, RemoteCmd.RequestFrame.self)
        XCTAssertEqual(acks.map(\.peers), [[camB]],
                       "the frame ack must address only the camera whose frame was shown")
    }

    func testFramesDoNotRebuildTheSnapshots() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        await controller.waitForIdle()
        let before = await controller.snapshotPasses

        for _ in 0..<30 { controller.didReceiveFrame(sendFrame(), from: camB) }
        await controller.waitForIdle()
        let afterFrames = await controller.snapshotPasses
        XCTAssertEqual(afterFrames, before, "a frame changes nothing a snapshot reads")

        controller.didReceiveMessage(multicamCaps(), from: camA)
        await controller.waitForIdle()
        let afterCaps = await controller.snapshotPasses
        XCTAssertGreaterThan(afterCaps, before, "a state change still rebuilds and publishes")
    }

    // MARK: - Per-camera commands (target carried by the command)

    /// Routing is the parameter, not the focus register: a command aimed at
    /// camB lands on camB even while camA is the focused camera.
    func testPerCameraCommandTargetsItsParameterNotTheFocusRegister() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.setFocusedPeer(camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.setZoom(2.0, on: camB)
        await controller.waitForIdle()

        let zooms = sent(transport, RemoteCmd.SetZoom.self)
        XCTAssertEqual(zooms.map(\.peers), [[camB]])
    }

    /// Dario's repro: zooming one camera must not unroute the broadcast — a
    /// following photo AND recording still fan to every ready camera.
    func testZoomingOneCameraNeverUnroutesTheBroadcast() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)
        controller.setFocusedPeer(camA)
        await controller.waitForIdle()

        // A pinch burst on camera A, with its responses coming back.
        for factor in [2.0, 2.5, 3.0, 3.5] {
            controller.setZoom(CGFloat(factor), on: camA)
        }
        controller.didReceiveMessage(reply(zoomCaps(maxZoom: 8, currentZoom: 3.5), to: .setzoom), from: camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()
        let captures = sent(transport, RemoteCmd.ScheduledCapture.self)
        XCTAssertEqual(Set(captures.flatMap(\.peers)), [camA, camB],
                       "the photo still fans to every ready camera after zooming one")

        // Settle the photo, then the same for a recording start.
        let captureID = await controller.captureStateForTesting()!.id
        controller.didReceiveMessage(RemoteCmd.ScheduledCaptureAck(captureId: captureID), from: camA)
        controller.didReceiveMessage(RemoteCmd.ScheduledCaptureAck(captureId: captureID), from: camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.startRecording()
        await controller.waitForIdle()
        let starts = sent(transport, RemoteCmd.ScheduledStartRecording.self)
        XCTAssertEqual(Set(starts.flatMap(\.peers)), [camA, camB],
                       "the recording start still fans to every ready camera")
    }

    // MARK: - Disconnect / reconnect

    func testDisconnectDegradesOnlyThatLane() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])

        controller.peerDidDisconnect(camA)
        await controller.waitForIdle()

        let statusA = await controller.statusForTesting(camA)
        let statusB = await controller.statusForTesting(camB)
        XCTAssertEqual(statusA, .reconnecting)
        XCTAssertEqual(statusB, .linked, "one camera dropping must not disturb the others")
    }

    func testBrowserReinvitesOnlyAReconnectingCamera() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.peerDidDisconnect(camA)
        await controller.waitForIdle()
        transport.invitedPeers.removeAll()

        controller.browserDidFindPeer(camA)
        await controller.waitForIdle()
        XCTAssertEqual(transport.invitedPeers.map(\.peer), [camA])

        // A camera that is already linked is not re-invited on a browser hit.
        transport.invitedPeers.removeAll()
        controller.browserDidFindPeer(camB)
        await controller.waitForIdle()
        XCTAssertTrue(transport.invitedPeers.isEmpty)
    }

    // MARK: - Clock sync

    func testPongUpdatesThatLanesOffset() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])

        // Camera A is 500ms ahead; symmetric 20ms RTT is faked via the pong's
        // camera clock relative to our own — we only assert an offset landed.
        controller.didReceiveMessage(
            RemoteCmd.ClockSyncPong(echoT0Millis: SyncClock.nowMillis(),
                                    cameraClockMillis: SyncClock.nowMillis() + 500),
            from: camA)
        await controller.waitForIdle()

        let offsetA = await controller.offsetForTesting(camA)
        let offsetB = await controller.offsetForTesting(camB)
        XCTAssertNotNil(offsetA)
        XCTAssertNil(offsetB)
    }

    // MARK: - Synced photo capture

    func testScheduledCaptureAppliesPerLaneOffsets() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 100)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: -50)
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()

        let scheduled = sent(transport, RemoteCmd.ScheduledCapture.self)
        XCTAssertEqual(scheduled.count, 2)
        for s in scheduled { XCTAssertEqual(s.peers.count, 1) }

        func fireAt(_ peer: MCPeerID) -> UInt64? {
            (scheduled.first { $0.peers == [peer] }?.msg as? RemoteCmd.ScheduledCapture)?
                .fireAtCameraClockMillis
        }
        // Same shared anchor + each lane's own offset ⇒ the fire instants differ
        // by exactly the offset difference (100 − (−50) = 150), regardless of
        // the nondeterministic base.
        let a = fireAt(camA), b = fireAt(camB)
        XCTAssertNotNil(a); XCTAssertNotNil(b)
        XCTAssertEqual(Int64(a!) - Int64(b!), 150)

        // One shared capture id across both cameras.
        let ids = Set(scheduled.compactMap { ($0.msg as? RemoteCmd.ScheduledCapture)?.captureId })
        XCTAssertEqual(ids.count, 1)
    }

    /// A refused camera switch reaches the screen as a transient error —
    /// never silently swallowed (the classic monitor shows these; so must the
    /// director).
    func testRefusedCameraSwitchSurfacesATransientError() async {
        let (controller, _, display) = await makeController(peers: [camA])
        controller.didReceiveMessage(
            reply(multicamCaps(), to: .togglecamera,
                  error: NSError(domain: "Couldn't switch camera", code: 0)),
            from: camA)
        await controller.waitForIdle()
        await pumpMainUntil { !display.transientErrors.isEmpty }
        XCTAssertEqual(display.transientErrors.count, 1)
        XCTAssertTrue(display.transientErrors[0].hasSuffix("Couldn't switch camera"),
                      "the toast names the camera and carries the camera's reason")
    }

    /// Field repro: two cameras, the user never taps a strip thumbnail, then
    /// flips the entry-focused camera. The flip must go out, and a later
    /// shutter must still broadcast to the whole rig — not shrink to one lane.
    func testFlipWithoutAnyFocusTapKeepsTheBroadcast() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(capsWith(full4K), from: camA)
        controller.didReceiveMessage(capsWith(full4K), from: camB)
        await controller.waitForIdle()

        transport.sentMessages.removeAll()
        controller.flipCamera(camA)
        await controller.waitForIdle()
        XCTAssertEqual(sent(transport, RemoteCmd.ToggleCamera.self).map(\.peers), [[camA]],
                       "the flip must reach the entry-focused camera")

        // The camera answers with its refreshed (front-camera) capabilities.
        controller.didReceiveMessage(reply(capsWith(full4K), to: .togglecamera), from: camA)
        await controller.waitForIdle()

        transport.sentMessages.removeAll()
        controller.capturePhoto()
        await controller.waitForIdle()
        let fired = sent(transport, RemoteCmd.TakePic.self).flatMap(\.peers)
            + sent(transport, RemoteCmd.ScheduledCapture.self).flatMap(\.peers)
        XCTAssertEqual(Set(fired), [camA, camB], "the shot must still broadcast to the rig")
    }

    func testNonMulticamLaneIsExcludedFromCapture() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 10)
        await controller.seedLaneForTesting(camB, supportsMulticam: false, offsetMillis: 10)
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()

        let scheduled = sent(transport, RemoteCmd.ScheduledCapture.self)
        XCTAssertEqual(scheduled.map(\.peers), [[camA]])
        let capture = await controller.captureStateForTesting()
        XCTAssertEqual(capture?.remaining, 1)
    }

    func testAckAggregationReturnsToMonitoring() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.capturePhoto()
        await controller.waitForIdle()
        let captureID = await controller.captureStateForTesting()?.id
        XCTAssertNotNil(captureID)

        controller.didReceiveMessage(RemoteCmd.ScheduledCaptureAck(captureId: captureID!), from: camA)
        await controller.waitForIdle()
        let afterFirst = await controller.captureStateForTesting()
        XCTAssertEqual(afterFirst?.remaining, 1)

        controller.didReceiveMessage(RemoteCmd.ScheduledCaptureAck(captureId: captureID!), from: camB)
        await controller.waitForIdle()
        let afterSecond = await controller.captureStateForTesting()
        let outA = await controller.captureOutcomeForTesting(camA)
        let outB = await controller.captureOutcomeForTesting(camB)
        XCTAssertNil(afterSecond, "back to monitoring")
        XCTAssertEqual(outA, .captured)
        XCTAssertEqual(outB, .captured)
    }

    func testCaptureTimeoutMarksTheSilentLaneAndCompletes() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        await controller.setCaptureAckTimeout(0.1)
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.capturePhoto()
        await controller.waitForIdle()
        let captureID = await controller.captureStateForTesting()?.id
        controller.didReceiveMessage(RemoteCmd.ScheduledCaptureAck(captureId: captureID!), from: camA)
        await controller.waitForIdle()

        // camB never answers: wait for the ack timeout to resolve the shot.
        await eventually { await controller.captureStateForTesting() == nil }
        let resolved = await controller.captureStateForTesting()
        let outA = await controller.captureOutcomeForTesting(camA)
        let outB = await controller.captureOutcomeForTesting(camB)
        XCTAssertNil(resolved, "aggregate resolves")
        XCTAssertEqual(outA, .captured)
        XCTAssertEqual(outB, .failed)
    }

    func testFallbackToPlainTakePicWhenAnOffsetIsMissing() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 20)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: nil)
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()

        XCTAssertTrue(sent(transport, RemoteCmd.ScheduledCapture.self).isEmpty,
                      "a missing offset forces the plain fan-out")
        let takes = sent(transport, RemoteCmd.TakePic.self)
        XCTAssertEqual(Set(takes.flatMap(\.peers)), [camA, camB])
        let fallbackState = await controller.captureStateForTesting()
        XCTAssertEqual(fallbackState?.remaining, 2)
    }

    // MARK: - Add camera

    func testDiscoveredPeerBecomesAvailableButDoesNotAutoJoin() async {
        let camC = MCPeerID(displayName: "CameraC")
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        transport.invitedPeers.removeAll()

        controller.browserDidFindPeer(camC)
        await controller.waitForIdle()

        let available = await controller.availablePeersForTesting()
        XCTAssertEqual(available, [camC])
        // A fresh peer is a candidate only — it is never auto-invited.
        XCTAssertTrue(transport.invitedPeers.isEmpty)
        // And it is not in the rig.
        let count = await controller.cameraCountForTesting()
        XCTAssertEqual(count, 2)
    }

    func testInviteCameraInvitesADiscoveredPeer() async {
        let camC = MCPeerID(displayName: "CameraC")
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.browserDidFindPeer(camC)
        await controller.waitForIdle()
        transport.invitedPeers.removeAll()

        controller.inviteCamera(camC)
        await controller.waitForIdle()
        XCTAssertEqual(transport.invitedPeers.map(\.peer), [camC])

        // Inviting a peer that was never discovered does nothing.
        transport.invitedPeers.removeAll()
        controller.inviteCamera(MCPeerID(displayName: "Ghost"))
        await controller.waitForIdle()
        XCTAssertTrue(transport.invitedPeers.isEmpty)
    }

    func testAvailablePeerClearsOnceItJoins() async {
        let camC = MCPeerID(displayName: "CameraC")
        let (controller, _, _) = await makeController(peers: [camA, camB])
        controller.browserDidFindPeer(camC)
        await controller.waitForIdle()
        let avail = await controller.availablePeersForTesting()
        XCTAssertEqual(avail, [camC])

        controller.peerDidConnect(camC)
        await controller.waitForIdle()
        let availAfter = await controller.availablePeersForTesting()
        let countAfter = await controller.cameraCountForTesting()
        XCTAssertTrue(availAfter.isEmpty)
        XCTAssertEqual(countAfter, 3)
    }

    // MARK: - Stream profile tiering

    func testFocusedLaneGetsFullProfileOthersGetThumbnail() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        transport.sentMessages.removeAll()

        // Both cameras report multicam caps; camA is focused (first-in).
        controller.didReceiveMessage(multicamCaps(), from: camA)
        controller.didReceiveMessage(multicamCaps(), from: camB)
        await controller.waitForIdle()

        let profiles = sent(transport, RemoteCmd.SetStreamProfile.self)
        func profile(_ p: MCPeerID) -> RemoteCmd.SetStreamProfile? {
            profiles.first { $0.peers == [p] }?.msg as? RemoteCmd.SetStreamProfile
        }
        XCTAssertEqual(profile(camA)?.maxLongEdge, Int(StreamProfile.focused.maxLongEdge))
        XCTAssertEqual(profile(camB)?.maxLongEdge, Int(StreamProfile.thumbnail.maxLongEdge))
    }

    func testFocusSwitchRetiersBothLanes() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(multicamCaps(), from: camA)
        controller.didReceiveMessage(multicamCaps(), from: camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        await controller.setFocusedPeer(camB)
        await controller.waitForIdle()

        let profiles = sent(transport, RemoteCmd.SetStreamProfile.self)
        func edge(_ p: MCPeerID) -> Int? {
            (profiles.first { $0.peers == [p] }?.msg as? RemoteCmd.SetStreamProfile)?.maxLongEdge
        }
        // camB becomes full, camA drops to thumbnail — no redundant re-sends.
        XCTAssertEqual(edge(camB), Int(StreamProfile.focused.maxLongEdge))
        XCTAssertEqual(edge(camA), Int(StreamProfile.thumbnail.maxLongEdge))
    }

    func testProfileNotResentWhenUnchanged() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(multicamCaps(), from: camA)
        controller.didReceiveMessage(multicamCaps(), from: camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        // Focusing the already-focused camera changes no tier → no profile sends.
        await controller.setFocusedPeer(camA)
        await controller.waitForIdle()
        XCTAssertTrue(sent(transport, RemoteCmd.SetStreamProfile.self).isEmpty)
    }

    // MARK: - Synced video

    func testStartAndStopAnchorsGiveMatchingClipLengths() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 100)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: -50)
        transport.sentMessages.removeAll()

        controller.startRecording()
        await controller.waitForIdle()
        let starts = sent(transport, RemoteCmd.ScheduledStartRecording.self)
        func startFire(_ p: MCPeerID) -> UInt64 {
            (starts.first { $0.peers == [p] }!.msg as! RemoteCmd.ScheduledStartRecording).fireAtCameraClockMillis
        }

        // Mark both rolling so stopRecording targets them.
        let recID = await controller.startingStateForTesting()?.id
        controller.didReceiveMessage(RemoteCmd.ScheduledRecordingAck(captureId: recID!, isStop: false), from: camA)
        controller.didReceiveMessage(RemoteCmd.ScheduledRecordingAck(captureId: recID!, isStop: false), from: camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.stopRecording()
        await controller.waitForIdle()
        let stops = sent(transport, RemoteCmd.ScheduledStopRecording.self)
        func stopFire(_ p: MCPeerID) -> UInt64 {
            (stops.first { $0.peers == [p] }!.msg as! RemoteCmd.ScheduledStopRecording).fireAtCameraClockMillis
        }

        // Per-lane clip length (stop − start) is identical across cameras: each
        // lane's offset cancels, leaving the shared (stopBase − startBase).
        let lenA = Int64(stopFire(camA)) - Int64(startFire(camA))
        let lenB = Int64(stopFire(camB)) - Int64(startFire(camB))
        XCTAssertEqual(lenA, lenB, "clip lengths must match across the rig")
        // And the per-lane fire instants differ by the offset delta (150) for
        // both start and stop.
        XCTAssertEqual(Int64(startFire(camA)) - Int64(startFire(camB)), 150)
        XCTAssertEqual(Int64(stopFire(camA)) - Int64(stopFire(camB)), 150)
    }

    func testStartAcksMarkLanesRecording() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        // All-or-nothing: collecting acks is not recording yet.
        let recID = await controller.startingStateForTesting()?.id
        XCTAssertNotNil(recID)
        var recording = await controller.recordingStateForTesting()
        XCTAssertNil(recording, "no REC until every target has acked")

        controller.didReceiveMessage(RemoteCmd.ScheduledRecordingAck(captureId: recID!, isStop: false), from: camA)
        await controller.waitForIdle()
        recording = await controller.recordingStateForTesting()
        XCTAssertNil(recording, "one ack of two is still in-flight")

        controller.didReceiveMessage(RemoteCmd.ScheduledRecordingAck(captureId: recID!, isStop: false), from: camB)
        await controller.waitForIdle()

        let recA = await controller.isRecordingForTesting(camA)
        let recB = await controller.isRecordingForTesting(camB)
        XCTAssertTrue(recA)
        XCTAssertTrue(recB)
        // Every target committed: the rig is rolling; the lane timer is
        // seeded at zero until the camera's first tick drives it.
        let stillRecording = await controller.recordingStateForTesting()
        XCTAssertEqual(stillRecording?.remaining, 0)
        let elapsed = await controller.recordingElapsedForTesting(camA)
        XCTAssertEqual(elapsed, 0)

        // Stop resolves back to monitoring.
        controller.stopRecording()
        await controller.waitForIdle()
        let stopID = await controller.stoppingStateForTesting()?.id
        controller.didReceiveMessage(RemoteCmd.ScheduledRecordingAck(captureId: stopID!, isStop: true), from: camA)
        controller.didReceiveMessage(RemoteCmd.ScheduledRecordingAck(captureId: stopID!, isStop: true), from: camB)
        await controller.waitForIdle()
        let afterStop = await controller.recordingStateForTesting()
        let stoppingAfter = await controller.stoppingStateForTesting()
        XCTAssertNil(afterStop)
        XCTAssertNil(stoppingAfter, "back to monitoring")
        let recAafter = await controller.isRecordingForTesting(camA)
        XCTAssertFalse(recAafter)
    }

    // MARK: - All-or-nothing recording protocol

    /// One refusal voids the whole take: stop goes to EVERY target (even the
    /// one whose ok-ack is already in), and the rig returns to monitoring.
    func testStartNackAbortsTheWholeTake() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()!.id
        transport.sentMessages.removeAll()

        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camA)
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false,
                                            error: NSError(domain: "late", code: 1)), from: camB)
        await controller.waitForIdle()

        let stops = sent(transport, RemoteCmd.ScheduledStopRecording.self)
        XCTAssertEqual(Set(stops.flatMap(\.peers)), [camA, camB],
                       "the abort stops every target, not just the acked ones")
        let starting = await controller.startingStateForTesting()
        let recording = await controller.recordingStateForTesting()
        XCTAssertNil(starting)
        XCTAssertNil(recording, "the take is void — back to monitoring")
        let outB = await controller.captureOutcomeForTesting(camB)
        XCTAssertEqual(outB, .failed, "the lane that broke the take is badged")
        let recA = await controller.isRecordingForTesting(camA)
        XCTAssertFalse(recA)
        let elapsed = await controller.recordingElapsedForTesting(camA)
        XCTAssertNil(elapsed)
    }

    /// A camera with its microphone off refuses the start: the take is void
    /// and the operator is told which camera and why, in their language.
    func testMicrophoneRefusalAbortsTakeAndNamesTheCamera() async {
        let (controller, transport, display) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()!.id
        transport.sentMessages.removeAll()

        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camA)
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false,
                                            refusal: .microphonedenied), from: camB)
        await controller.waitForIdle()

        let stops = sent(transport, RemoteCmd.ScheduledStopRecording.self)
        XCTAssertEqual(Set(stops.flatMap(\.peers)), [camA, camB])
        let recording = await controller.recordingStateForTesting()
        XCTAssertNil(recording)
        let outB = await controller.captureOutcomeForTesting(camB)
        XCTAssertEqual(outB, .failed)
        await pumpMainUntil { !display.transientErrors.isEmpty }
        XCTAssertEqual(display.transientErrors,
                       ["\(camB.displayName): \(NSLocalizedString("microphone_off_on_camera", comment: ""))"])
    }

    func testStartAckTimeoutAbortsTheTake() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.setCaptureAckTimeout(0.1)
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()!.id
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        // camB stays silent: wait for the start deadline to void the take.
        await eventually {
            let starting = await controller.startingStateForTesting()
            let recording = await controller.recordingStateForTesting()
            return starting == nil && recording == nil
        }
        await controller.waitForIdle()

        let stops = sent(transport, RemoteCmd.ScheduledStopRecording.self)
        XCTAssertEqual(Set(stops.flatMap(\.peers)), [camA, camB])
        let recording = await controller.recordingStateForTesting()
        XCTAssertNil(recording, "silence past the deadline voids the take")
        let outB = await controller.captureOutcomeForTesting(camB)
        XCTAssertEqual(outB, .failed)
    }

    func testTargetDisconnectDuringStartAborts() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.peerDidDisconnect(camB)
        await controller.waitForIdle()

        let starting = await controller.startingStateForTesting()
        XCTAssertNil(starting, "losing a target during the ack window aborts")
        XCTAssertFalse(sent(transport, RemoteCmd.ScheduledStopRecording.self).isEmpty)
        let outB = await controller.captureOutcomeForTesting(camB)
        XCTAssertEqual(outB, .failed)
    }

    /// A stale ack from an aborted take must not leak into a newer one.
    func testStaleStartAckFromAbortedTakeIsIgnored() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        let firstID = await controller.startingStateForTesting()!.id
        controller.startRecording() // second tap = back out of the take
        await controller.waitForIdle()
        controller.startRecording() // arm a fresh take
        await controller.waitForIdle()

        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: firstID, isStop: false), from: camA)
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: firstID, isStop: false), from: camB)
        await controller.waitForIdle()

        let starting = await controller.startingStateForTesting()
        let recording = await controller.recordingStateForTesting()
        XCTAssertEqual(starting?.remaining, 2, "old take's acks count for nothing")
        XCTAssertNil(recording)
    }

    /// All-or-nothing governs FORMING a take, never a rolling one: once every
    /// target has committed, a camera dropping degrades its own lane and
    /// nothing else — the rig keeps recording, and the eventual stop still
    /// addresses the missing lane so its clip ends properly on reconnect.
    func testEstablishedRecordingSurvivesACameraDrop() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()!.id
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camA)
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.peerDidDisconnect(camB)
        await controller.waitForIdle()

        let recording = await controller.recordingStateForTesting()
        XCTAssertNotNil(recording, "the rig keeps rolling through a lane drop")
        XCTAssertTrue(sent(transport, RemoteCmd.ScheduledStopRecording.self).isEmpty,
                      "no abort — nothing is stopped")
        let statusB = await controller.statusForTesting(camB)
        XCTAssertEqual(statusB, .reconnecting)
        let recB = await controller.isRecordingForTesting(camB)
        XCTAssertTrue(recB, "the dropped camera is still rolling on its own")

        // Stop still addresses BOTH rolling lanes, present or not, so the
        // missing camera's clip is ended the moment it can hear us.
        controller.stopRecording()
        await controller.waitForIdle()
        let stops = sent(transport, RemoteCmd.ScheduledStopRecording.self)
        XCTAssertEqual(Set(stops.flatMap(\.peers)), [camA, camB])
    }

    /// Stopping never waits on a camera the director already knows is gone:
    /// the dead lane settles at stop time and the rig resolves on the live
    /// lanes' acks alone — no 3s timeout ride.
    func testStopDoesNotWaitForADeadCamerasAck() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()!.id
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camA)
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camB)
        await controller.waitForIdle()

        controller.peerDidDisconnect(camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.stopRecording()
        await controller.waitForIdle()
        // The stop still goes to the dead lane (its camera ends the clip the
        // moment it reconnects), but only the live lane is awaited.
        let stops = sent(transport, RemoteCmd.ScheduledStopRecording.self)
        XCTAssertEqual(Set(stops.flatMap(\.peers)), [camA, camB])
        let stopping = await controller.stoppingStateForTesting()
        XCTAssertEqual(stopping?.remaining, 1, "only the live camera is awaited")

        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: stopping!.id, isStop: true), from: camA)
        await controller.waitForIdle()
        let after = await controller.stoppingStateForTesting()
        XCTAssertNil(after, "resolved on the live ack alone — no timeout ride")
    }

    /// A camera dying inside the stop-ack window settles immediately too.
    func testCameraDyingDuringStopWindowSettlesImmediately() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()!.id
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camA)
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camB)
        await controller.waitForIdle()

        controller.stopRecording()
        await controller.waitForIdle()
        let stopID = await controller.stoppingStateForTesting()!.id
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: stopID, isStop: true), from: camA)
        controller.peerDidDisconnect(camB) // dies inside the window
        await controller.waitForIdle()

        let stopping = await controller.stoppingStateForTesting()
        let recording = await controller.recordingStateForTesting()
        XCTAssertNil(stopping)
        XCTAssertNil(recording, "back to monitoring without waiting out the timeout")
    }

    /// Same smartness for photos: a lane dying in the ack window is settled as
    /// failed on the spot, not waited on.
    func testCameraDyingDuringPhotoWindowSettlesImmediately() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.capturePhoto()
        await controller.waitForIdle()
        let captureID = await controller.captureStateForTesting()!.id
        controller.didReceiveMessage(RemoteCmd.ScheduledCaptureAck(captureId: captureID), from: camA)
        controller.peerDidDisconnect(camB)
        await controller.waitForIdle()

        let capture = await controller.captureStateForTesting()
        XCTAssertNil(capture, "the shot settles on the live ack + the dead lane")
        let outB = await controller.captureOutcomeForTesting(camB)
        XCTAssertEqual(outB, .failed)
    }

    func testStopUnsticksWhenNothingIsRolling() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()!.id
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camA)
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID, isStop: false), from: camB)
        await controller.waitForIdle()

        // Both rolling lanes get torn out from under the take.
        controller.removeCamera(camA)
        controller.removeCamera(camB)
        await controller.waitForIdle()

        controller.stopRecording()
        await controller.waitForIdle()
        let recording = await controller.recordingStateForTesting()
        XCTAssertNil(recording, "stop with nothing rolling resets to monitoring")
    }

    // MARK: - Locked countdown targets

    /// The countdown plays only on the cameras that will shoot: a lane that
    /// isn't ready gets neither ticks nor the capture.
    func testCountdownTicksOnlyToArmedTargets() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: false, offsetMillis: nil)
        await controller.setTimerTickInterval(1000)
        controller.setRigTimer(2)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()
        for _ in 0..<2 {
            await controller.advanceTimerForTesting()
            await controller.waitForIdle()
        }

        let ticks = sent(transport, RemoteCmd.TimerCountdown.self)
        XCTAssertEqual(Set(ticks.flatMap(\.peers)), [camA],
                       "the non-ready camera never sees a countdown it won't shoot")
        let captures = sent(transport, RemoteCmd.ScheduledCapture.self)
        XCTAssertEqual(Set(captures.flatMap(\.peers)), [camA])
    }

    /// A camera that becomes ready mid-countdown is NOT pulled into the armed
    /// shot — the set was locked when the countdown started.
    func testLateReadyCameraIsExcludedFromArmedShot() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.setTimerTickInterval(1000)
        controller.setRigTimer(2)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle()
        // camB's capabilities arrive while the rig is counting down.
        controller.didReceiveMessage(capsWith(full4K), from: camB)
        await controller.waitForIdle()
        for _ in 0..<2 {
            await controller.advanceTimerForTesting()
            await controller.waitForIdle()
        }

        let captures = sent(transport, RemoteCmd.ScheduledCapture.self)
        XCTAssertEqual(Set(captures.flatMap(\.peers)), [camA],
                       "the shot fires on the set that was armed, nothing else")
    }

    func testNothingArmsWithoutAReadyCamera() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.setRigTimer(3)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.capturePhoto() // no lane is ready — no countdown, no ticks
        await controller.waitForIdle()

        let remaining = await controller.countdownRemainingForTesting()
        XCTAssertNil(remaining)
        XCTAssertTrue(sent(transport, RemoteCmd.TimerCountdown.self).isEmpty)
    }

    /// A target dropping mid-countdown shrinks the set; the shot still fires
    /// on the rest.
    func testArmedTargetDropShrinksTheShot() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)
        await controller.setTimerTickInterval(1000)
        controller.setRigTimer(2)
        await controller.waitForIdle()

        controller.capturePhoto()
        await controller.waitForIdle()
        controller.peerDidDisconnect(camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()
        for _ in 0..<2 {
            await controller.advanceTimerForTesting()
            await controller.waitForIdle()
        }

        let captures = sent(transport, RemoteCmd.ScheduledCapture.self)
        XCTAssertEqual(Set(captures.flatMap(\.peers)), [camA])

        // Settle the shot, then re-arm: the last armed camera dropping cancels
        // the countdown outright.
        let captureID = await controller.captureStateForTesting()!.id
        controller.didReceiveMessage(RemoteCmd.ScheduledCaptureAck(captureId: captureID), from: camA)
        await controller.waitForIdle()
        controller.capturePhoto()
        await controller.waitForIdle()
        let armed = await controller.countdownRemainingForTesting()
        XCTAssertNotNil(armed)
        controller.peerDidDisconnect(camA)
        await controller.waitForIdle()
        let remaining = await controller.countdownRemainingForTesting()
        XCTAssertNil(remaining, "an emptied target set cancels the countdown")
    }

    // MARK: - Purposeful goodbye (EndSession from a camera)

    /// A camera that leaves on purpose is dropped like the 1:1 monitor drops
    /// it: no reconnect chase. Its later re-appearance in discovery makes it
    /// an add-camera candidate, never an auto-rejoin.
    func testCameraGoodbyeRemovesLaneWithoutReconnectChase() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])

        controller.didReceiveMessage(RemoteCmd.EndSession(), from: camA)
        await controller.waitForIdle()
        let lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.map(\.peerID), [camB], "the goodbye ends the lane")

        // The transport-level disconnect that follows matches no lane…
        transport.invitedPeers.removeAll()
        controller.peerDidDisconnect(camA)
        await controller.waitForIdle()
        // …and the camera advertising again is NOT re-invited.
        controller.browserDidFindPeer(camA)
        await controller.waitForIdle()
        XCTAssertTrue(transport.invitedPeers.isEmpty,
                      "a camera that said goodbye is never chased")
        let available = await controller.availablePeersForTesting()
        XCTAssertEqual(available, [camA], "it is offered in the add-camera sheet instead")
    }

    /// Contrast: a camera that DROPS (no goodbye) is still chased — the
    /// reconnect flow only ever applies to unintentional losses.
    func testDroppedCameraIsStillReinvited() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])

        controller.peerDidDisconnect(camA)
        await controller.waitForIdle()
        transport.invitedPeers.removeAll()
        controller.browserDidFindPeer(camA)
        await controller.waitForIdle()

        XCTAssertEqual(transport.invitedPeers.map(\.peer), [camA],
                       "an unintentional drop is re-invited")
    }

    func testGoodbyeDuringStartAckWindowAbortsTheTake() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)

        controller.startRecording()
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.didReceiveMessage(RemoteCmd.EndSession(), from: camB)
        await controller.waitForIdle()

        let starting = await controller.startingStateForTesting()
        XCTAssertNil(starting, "a target's goodbye during the ack window voids the take")
        XCTAssertFalse(sent(transport, RemoteCmd.ScheduledStopRecording.self).isEmpty)
    }

    // MARK: - Removal

    func testRemoveCameraDropsTheLaneAndRefocuses() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])

        controller.removeCamera(camA)
        await controller.waitForIdle()
        let lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.map(\.peerID), [camB])
        let focusedAfter = await controller.focusedPeerForTesting()
        XCTAssertEqual(focusedAfter, camB)
    }

    // MARK: - Lane recording truth (v10)

    /// A lane's REC badge is DERIVED from the camera's state report — the one
    /// recording-truth channel. A rejoining camera that kept rolling shows
    /// REC; one whose recording died while away shows the truth too.
    func testLaneRecordingDerivedFromStateReport() async {
        let (controller, _, _) = await makeController(peers: [camA])

        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 1, state: .recording(elapsedMillis: 10_000)),
            from: camA)
        await controller.waitForIdle()
        let recWhileRolling = await controller.isRecordingForTesting(camA)
        XCTAssertTrue(recWhileRolling, "REC derives from the camera's report, not from what was commanded")

        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 2, state: .idle), from: camA)
        await controller.waitForIdle()
        let recWhenIdle = await controller.isRecordingForTesting(camA)
        XCTAssertFalse(recWhenIdle, "a camera that reports idle clears a stale REC")
    }

    /// A delayed report cannot outrank fresh truth: stale seq is dropped.
    func testStaleStateReportIsDropped() async {
        let (controller, _, _) = await makeController(peers: [camA])

        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 2, state: .idle), from: camA)
        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 1, state: .recording(elapsedMillis: 10_000)),
            from: camA)
        await controller.waitForIdle()
        let rec = await controller.isRecordingForTesting(camA)
        XCTAssertFalse(rec, "the stale seq-1 report must not resurrect a dead recording")
    }

    /// The camera DRIVES the timer: the tick's elapsed is displayed verbatim
    /// — no clock translation, no local computation, so cross-device skew
    /// cannot exist by construction.
    func testCameraTickDisplayedVerbatim() async {
        let (controller, _, display) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 5_000)

        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 1, state: .recording(elapsedMillis: 42_000)),
            from: camA)
        await controller.waitForIdle()
        await pumpMainUntil { display.recording }

        let elapsed = await controller.recordingElapsedForTesting(camA)
        XCTAssertEqual(elapsed, 42_000,
                       "the tick is stored verbatim — the 5s offset must play no part")
    }

    /// The field bug this pins: mid-take the camera stopped ON ITS OWN while
    /// unlinked; on rejoin its state report says idle. The director's take
    /// machine (intent) must yield to that unanimous fact — otherwise the
    /// rig timer keeps ticking from the LOCAL take anchor forever.
    func testTakeClearsWhenEveryLaneReportsIdle() async {
        let (controller, _, display) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)

        // Roll a real take: start → ack → .recording with a rig timer.
        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()?.id
        controller.didReceiveMessage(
            RemoteCmd.ScheduledRecordingAck(captureId: recID!, isStop: false), from: camA)
        await controller.waitForIdle()
        await pumpMainUntil { display.recording }
        let takeBefore = await controller.recordingStateForTesting()
        XCTAssertNotNil(takeBefore)

        // The camera rejoins reporting idle — it stopped while we were apart.
        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 1, state: .idle), from: camA)
        await controller.waitForIdle()
        await pumpMainUntil { !display.recording }

        let takeAfter = await controller.recordingStateForTesting()
        XCTAssertNil(takeAfter, "intent yields to fact: the take is over")
        XCTAssertFalse(display.recording, "no Stop control for a take nobody is making")
        let elapsedAfter = await controller.recordingElapsedForTesting(camA)
        XCTAssertNil(elapsedAfter, "the timer STOPS — nothing local to tick on")
    }

    /// The union: a camera reporting a live recording while the director's
    /// take machine is idle (a director that rejoined mid-take) brings back
    /// the Stop control with the camera's own start instant — and Stop
    /// actually stops that camera, straight from `.monitoring`.
    func testShutterUnionShowsStopForCameraReportedRecording() async {
        let (controller, transport, display) = await makeController(peers: [camA])

        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 1, state: .recording(elapsedMillis: 42_000)), from: camA)
        await controller.waitForIdle()
        await pumpMainUntil { display.recording }

        XCTAssertTrue(display.recording, "the shutter derives from the union of lane truth")
        let unionElapsed = await controller.recordingElapsedForTesting(camA)
        XCTAssertEqual(unionElapsed, 42_000,
                       "the lane timecode is the camera's own tick, verbatim")

        transport.sentMessages.removeAll()
        controller.stopRecording()
        await controller.waitForIdle()
        let stops = sent(transport, RemoteCmd.ScheduledStopRecording.self)
            + sent(transport, RemoteCmd.StopRecordingVideo.self)
        XCTAssertEqual(stops.flatMap(\.peers), [camA],
                       "Stop reaches the rolling camera even though no take was in flight")
    }

    // MARK: - Rig quality (intersection) + timer

    /// Caps whose current (back) camera advertises a resolution/fps matrix.
    private func capsWith(_ matrix: [VideoResolution: [VideoFrameRate]],
                          heif: Bool = true, hdr: Bool = true,
                          torch: Bool = true,
                          previewMode: Bool = false) -> RemoteCmd.CameraCapabilitiesResp {
        let info = RemoteCmd.CameraInfo(
            availableLenses: [.wideAngle], hasFlash: true, hasTorch: torch,
            zoomCapabilities: [:],
            supportedResolutions: Array(matrix.keys),
            supportedFrameRates: Array(Set(matrix.values.flatMap { $0 })),
            resolutionFrameRates: matrix, supportsHEIF: heif, supportsHDR: hdr)
        return RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: info,
            currentCamera: .back, currentLens: .wideAngle, currentZoom: 1.0,
            supportsPreviewMode: previewMode,
            supportsMulticam: true, error: nil)
    }

    private let full4K: [VideoResolution: [VideoFrameRate]] =
        [.uhd4k: [.fps30, .fps60], .hd1080p: [.fps30, .fps60]]
    private let only1080: [VideoResolution: [VideoFrameRate]] = [.hd1080p: [.fps30]]

    /// Rig standby goes only to cameras that advertised preview-mode support,
    /// surfaces in the tray snapshot, and is applied to a late joiner so the
    /// whole rig ends up in the commanded mode.
    func testRigStandbyFansOutToSupportingCamerasAndLateJoiners() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(capsWith(full4K, previewMode: true), from: camA)
        controller.didReceiveMessage(capsWith(only1080, previewMode: false), from: camB)
        await controller.waitForIdle()

        var rig = await controller.rigSettingsSnapshotForTesting()
        XCTAssertTrue(rig.standbyAvailable, "one supporting camera offers the tile")
        XCTAssertFalse(rig.standbyOn)

        transport.sentMessages.removeAll()
        controller.setRigStandby(true)
        await controller.waitForIdle()

        let sends = sent(transport, RemoteCmd.SetCameraPreviewMode.self)
        XCTAssertEqual(sends.flatMap(\.peers), [camA], "only the supporting camera is commanded")
        XCTAssertEqual((sends.first?.msg as? RemoteCmd.SetCameraPreviewMode)?.mode, .standby)
        rig = await controller.rigSettingsSnapshotForTesting()
        XCTAssertTrue(rig.standbyOn)

        // camB re-advertises with support (device switch / update) while the
        // rig is in standby — it is put there too.
        transport.sentMessages.removeAll()
        controller.didReceiveMessage(capsWith(only1080, previewMode: true), from: camB)
        await controller.waitForIdle()
        let lateSends = sent(transport, RemoteCmd.SetCameraPreviewMode.self)
        XCTAssertEqual(lateSends.flatMap(\.peers), [camB])
        XCTAssertEqual((lateSends.first?.msg as? RemoteCmd.SetCameraPreviewMode)?.mode, .standby)

        // Waking the rig reaches every supporter.
        transport.sentMessages.removeAll()
        controller.setRigStandby(false)
        await controller.waitForIdle()
        let wake = sent(transport, RemoteCmd.SetCameraPreviewMode.self)
        XCTAssertEqual(Set(wake.flatMap(\.peers)), [camA, camB])
        XCTAssertTrue(wake.allSatisfy { ($0.msg as? RemoteCmd.SetCameraPreviewMode)?.mode == .on })
    }

    func testSetVideoQualityFansOutToEveryLane() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        transport.sentMessages.removeAll()

        controller.setVideoQuality(resolution: .uhd4k, frameRate: .fps30)
        await controller.waitForIdle()

        let sends = sent(transport, RemoteCmd.SetVideoQuality.self)
        XCTAssertEqual(Set(sends.flatMap(\.peers)), [camA, camB])
        for s in sends {
            let q = s.msg as? RemoteCmd.SetVideoQuality
            XCTAssertEqual(q?.resolution, .uhd4k)
            XCTAssertEqual(q?.frameRate, .fps30)
        }
        let active = await controller.activeVideoQualityForTesting()
        XCTAssertEqual(active?.0, .uhd4k)
    }

    /// Manual toggle between two shared options fans out each time (Dario's
    /// first-class-manual requirement).
    func testManualQualityToggleFansOutEachTime() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(capsWith(full4K), from: camA)
        controller.didReceiveMessage(capsWith(full4K), from: camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.setVideoQuality(resolution: .hd1080p, frameRate: .fps30)
        controller.setVideoQuality(resolution: .uhd4k, frameRate: .fps30)
        await controller.waitForIdle()

        let sends = sent(transport, RemoteCmd.SetVideoQuality.self)
        // Two toggles × two lanes = four sends.
        XCTAssertEqual(sends.count, 4)
    }

    func testAutomaticPicksBestInIntersectionAndFansOut() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        // camA does 4K; camB only 1080p → the rig can only agree on 1080p30.
        controller.didReceiveMessage(capsWith(full4K), from: camA)
        controller.didReceiveMessage(capsWith(only1080), from: camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.applyAutomaticVideoQuality()
        await controller.waitForIdle()

        let sends = sent(transport, RemoteCmd.SetVideoQuality.self)
        XCTAssertEqual(Set(sends.flatMap(\.peers)), [camA, camB])
        let q = sends.first?.msg as? RemoteCmd.SetVideoQuality
        XCTAssertEqual(q?.resolution, .hd1080p)
        XCTAssertEqual(q?.frameRate, .fps30)
    }

    func testLateJoinerThatCannotMatchIsFlagged() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(capsWith(full4K), from: camA)
        controller.didReceiveMessage(capsWith(full4K), from: camB)
        await controller.waitForIdle()
        // Rig set to 4K30 (both can).
        controller.setVideoQuality(resolution: .uhd4k, frameRate: .fps30)
        await controller.waitForIdle()
        let flaggedBefore = await controller.needsRematchForTesting(camB)
        XCTAssertFalse(flaggedBefore)

        // camB device-switches to a 1080-only camera → can't match → flagged.
        controller.didReceiveMessage(capsWith(only1080), from: camB)
        await controller.waitForIdle()
        let flaggedAfter = await controller.needsRematchForTesting(camB)
        let camAstillOK = await controller.needsRematchForTesting(camA)
        XCTAssertTrue(flaggedAfter)
        XCTAssertFalse(camAstillOK)
    }

    /// The tray is the live intersection of the cameras actually in the rig:
    /// when the camera that was blocking an option leaves, the option unblocks
    /// on the same pump turn — no manual refresh, no stale copy anywhere.
    func testCameraDropRecomputesQualityIntersection() async {
        let (controller, _, display) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(capsWith(full4K), from: camA)
        controller.didReceiveMessage(capsWith(only1080, heif: false, hdr: false), from: camB)
        await controller.waitForIdle()

        var rig = await controller.rigSettingsSnapshotForTesting()
        XCTAssertEqual(rig.videoOptions.first { $0.resolution == .uhd4k && $0.frameRate == .fps30 }?.enabled,
                       false, "camB (1080-only) blocks 4K30")
        XCTAssertFalse(rig.heifAvailable)
        XCTAssertFalse(rig.hdrAvailable)

        controller.disconnectCamera(camB)
        await controller.waitForIdle()

        rig = await controller.rigSettingsSnapshotForTesting()
        XCTAssertEqual(rig.videoOptions.first { $0.resolution == .uhd4k && $0.frameRate == .fps30 }?.enabled,
                       true, "with camB gone the intersection is camA alone — 4K30 unblocks")
        XCTAssertTrue(rig.heifAvailable)
        XCTAssertTrue(rig.hdrAvailable)

        // And the recomputed snapshot is published to the screen, not just
        // computable on demand.
        await pumpMainUntil {
            display.rigSettings?.videoOptions
                .first { $0.resolution == .uhd4k && $0.frameRate == .fps30 }?.enabled == true
        }
        XCTAssertEqual(display.rigSettings?.videoOptions
            .first { $0.resolution == .uhd4k && $0.frameRate == .fps30 }?.enabled, true)
    }

    /// The exact first-render race: the screen is wired (and has rendered with
    /// no capabilities → torch hidden) BEFORE the camera's caps arrive. The
    /// caps must push a fresh lane snapshot to the display on the main queue,
    /// so the controls re-render with the torch.
    func testCapsArrivingAfterDisplayRepublishLanesToTheScreen() async {
        let (controller, _, display) = await makeController(peers: [camA])
        // Drain the install-time publish: the screen has rendered torchless.
        await pumpMainUntil { !display.lastLanes.isEmpty }
        XCTAssertEqual(display.lastLanes.first?.hasTorch, false,
                       "before caps the lane must read torchless")

        // Caps arrive after that first render.
        controller.didReceiveMessage(capsWith(full4K, torch: true), from: camA)
        await controller.waitForIdle()
        await pumpMainUntil { display.lastLanes.first?.hasTorch == true }

        XCTAssertEqual(display.lastLanes.first?.hasTorch, true,
                       "caps must republish the lanes so the torch appears")
    }

    /// The opposite order — caps land while no display is wired yet (the
    /// scanner installed the controller before the screen existed). Wiring the
    /// display must deliver the complete current state, torch included, not
    /// just future diffs.
    func testCapsArrivingBeforeDisplayAreDeliveredOnWiring() async {
        let controller = MulticamController()
        let transport = FakeMultipeerService()
        transport.sendResult = true
        transport.connectedPeers = [camA]
        await controller.install(transport: transport, initialPeers: [camA])
        controller.didReceiveMessage(capsWith(full4K, torch: true), from: camA)
        await controller.waitForIdle()

        let display = FakeMulticamDisplay()
        await controller.setDisplay(display)
        await controller.waitForIdle()
        await pumpMainUntil { display.lastLanes.first?.hasTorch == true }

        XCTAssertEqual(display.lastLanes.first?.hasTorch, true,
                       "a late-wired screen must receive the caps-bearing lanes")
    }

    /// Stormo first reports a peer under a hash-placeholder name and re-delivers
    /// it once the name resolves; identity is the key-hash, so the upgraded list
    /// compares equal under MCPeerID == — the publish diff must still push it,
    /// or the add-camera sheet shows "QmTQHeFE…" forever.
    func testAvailablePeerNameUpgradeReachesTheSheet() async {
        let (controller, _, display) = await makeController(peers: [camA])
        let hashed = { (name: String) in
            PeerID(keyHash: Data([0x12, 0x20]) + Data(repeating: 0x77, count: 32),
                   displayName: name)
        }
        controller.browserDidFindPeer(hashed("QmTQHeFE…"))
        await controller.waitForIdle()
        await pumpMainUntil { display.availablePeers.map(\.displayName) == ["QmTQHeFE…"] }
        XCTAssertEqual(display.availablePeers.map(\.displayName), ["QmTQHeFE…"])

        controller.browserDidFindPeer(hashed("Dario's iPhone"))
        await controller.waitForIdle()
        await pumpMainUntil { display.availablePeers.map(\.displayName) == ["Dario's iPhone"] }
        XCTAssertEqual(display.availablePeers.map(\.displayName), ["Dario's iPhone"],
                       "the resolved name must be republished to the sheet")
    }

    /// A one-shot capability request can miss (the camera's capture session
    /// may not be ready, and its reply ladder gives up after ~3s): the
    /// director must keep re-asking until capabilities actually arrive, then
    /// stop.
    func testDirectorReRequestsCapabilitiesUntilTheyArrive() async {
        let controller = MulticamController()
        let transport = FakeMultipeerService()
        transport.sendResult = true
        transport.connectedPeers = [camA]
        await controller.setCapsRetryDelay(0.05)
        await controller.install(transport: transport, initialPeers: [camA])
        await controller.waitForIdle()

        // No caps answer → the director keeps asking.
        await eventually { sent(transport, RemoteCmd.RequestCameraCapabilities.self).count >= 2 }
        await controller.waitForIdle()
        let whileMissing = sent(transport, RemoteCmd.RequestCameraCapabilities.self).count
        XCTAssertGreaterThanOrEqual(whileMissing, 2, "must re-ask while capabilities are missing")

        // Caps land → the loop stops (a leftover tick self-guards and re-sends
        // nothing).
        controller.didReceiveMessage(capsWith(full4K), from: camA)
        await controller.waitForIdle()
        let atCaps = sent(transport, RemoteCmd.RequestCameraCapabilities.self).count
        // An absence has no event to wait for: let several retry delays pass.
        try? await Task.sleep(nanoseconds: 250_000_000)
        await controller.waitForIdle()
        let after = sent(transport, RemoteCmd.RequestCameraCapabilities.self).count
        XCTAssertEqual(after, atCaps, "capabilities arrived — the retry loop must stop")
    }

    /// Each lane's `hasTorch` mirrors its current device live, so the focused
    /// camera's torch glyph follows a device switch — a camera flipping to its
    /// (torchless) front device re-advertises and the lane updates on the same
    /// pump turn.
    func testLaneHasTorchTracksCapabilityUpdates() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(capsWith(full4K, torch: true), from: camA)
        controller.didReceiveMessage(capsWith(only1080, torch: false), from: camB)
        await controller.waitForIdle()

        var lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.first { $0.peerID == camA }?.hasTorch, true)
        XCTAssertEqual(lanes.first { $0.peerID == camB }?.hasTorch, false)

        // camA switches to a torchless device and re-advertises.
        controller.didReceiveMessage(capsWith(full4K, torch: false), from: camA)
        await controller.waitForIdle()

        lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.first { $0.peerID == camA }?.hasTorch, false)
    }

    /// A camera whose version handshake is refused is out of the rig's
    /// intersection too — its constraints must not linger in the tray.
    func testVersionRefusedCameraLeavesTheIntersection() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(capsWith(full4K), from: camA)
        controller.didReceiveMessage(capsWith(only1080), from: camB)
        await controller.waitForIdle()
        var rig = await controller.rigSettingsSnapshotForTesting()
        XCTAssertEqual(rig.videoOptions.first { $0.resolution == .uhd4k && $0.frameRate == .fps30 }?.enabled, false)

        // camB announces an incompatible app major → refused (status .failed).
        guard let local = PeerAppCompatibility.localVersion else {
            return XCTFail("the test host must carry a parseable CFBundleShortVersionString")
        }
        controller.didReceiveMessage(
            RemoteCmd.PeerBecameCamera(bundleVersion: 1,
                                       shortVersion: "\(local.major + 1).0.0",
                                       platform: "iPhone"),
            from: camB)
        await controller.waitForIdle()

        rig = await controller.rigSettingsSnapshotForTesting()
        XCTAssertEqual(rig.videoOptions.first { $0.resolution == .uhd4k && $0.frameRate == .fps30 }?.enabled,
                       true, "a refused camera no longer constrains the rig")
    }

    /// The re-match badge is derived at render time: changing the rig quality
    /// to something the lane CAN do clears it with no refresh call anywhere.
    func testRematchBadgeIsDerivedFromTheActiveQuality() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(capsWith(full4K), from: camA)
        controller.didReceiveMessage(capsWith(only1080), from: camB)
        await controller.waitForIdle()

        controller.setVideoQuality(resolution: .uhd4k, frameRate: .fps30)
        await controller.waitForIdle()
        var flagged = await controller.needsRematchForTesting(camB)
        XCTAssertTrue(flagged, "a 1080-only camera can't match 4K30")

        controller.setVideoQuality(resolution: .hd1080p, frameRate: .fps30)
        await controller.waitForIdle()
        flagged = await controller.needsRematchForTesting(camB)
        XCTAssertFalse(flagged, "the badge follows the input — nothing to refresh")
    }

    /// A reconnecting camera restarted its session: its stream tier is
    /// re-pushed even though the tier didn't change (the send-dedup cache must
    /// not survive the old session).
    func testReconnectRepushesTheStreamProfile() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(multicamCaps(), from: camA)
        await controller.waitForIdle()
        let firstPushes = sent(transport, RemoteCmd.SetStreamProfile.self).count
        XCTAssertGreaterThanOrEqual(firstPushes, 1)

        controller.peerDidDisconnect(camA)
        controller.peerDidConnect(camA)
        controller.didReceiveMessage(multicamCaps(), from: camA)
        await controller.waitForIdle()

        let pushes = sent(transport, RemoteCmd.SetStreamProfile.self).count
        XCTAssertGreaterThan(pushes, firstPushes,
                             "the fresh session gets its tier again — no stale dedup")
    }

    func testRigTimerCountsDownFansOutAndFiresCapture() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        // Seed offsets so the fired capture takes the scheduled path.
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)
        // Large interval so the production tick Task never fires during the
        // test — the ticks are driven deterministically through the inbox.
        await controller.setTimerTickInterval(1000)
        controller.setRigTimer(3)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.capturePhoto()
        await controller.waitForIdle() // arms the countdown, fans tick 3
        var remaining = await controller.countdownRemainingForTesting()
        XCTAssertEqual(remaining, 3)

        // Drive the countdown 3 → 2 → 1 → 0 (fires) through the pump.
        for _ in 0..<3 {
            await controller.advanceTimerForTesting()
            await controller.waitForIdle()
        }
        remaining = await controller.countdownRemainingForTesting()
        XCTAssertNil(remaining, "countdown finished")

        let ticks = sent(transport, RemoteCmd.TimerCountdown.self).compactMap { $0.msg as? RemoteCmd.TimerCountdown }
        XCTAssertTrue(ticks.contains { $0.value == 3 })
        XCTAssertTrue(ticks.contains { $0.value == 0 })
        XCTAssertFalse(sent(transport, RemoteCmd.ScheduledCapture.self).isEmpty,
                       "expiry fired the synced capture")
    }

    // MARK: - Countdown cancel (Dario's repro: cancel raced the timer to zero
    // and the picture fired anyway)

    /// Tapping the shutter while the rig is counting down cancels the countdown
    /// — the 1:1 monitor's gesture — instead of restarting it or firing.
    func testShutterTapDuringCountdownCancelsInsteadOfCapturing() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.seedLaneForTesting(camB, supportsMulticam: true, offsetMillis: 0)
        await controller.setTimerTickInterval(1000)
        controller.setRigTimer(3)
        controller.capturePhoto()
        await controller.waitForIdle()
        var remaining = await controller.countdownRemainingForTesting()
        XCTAssertEqual(remaining, 3)
        transport.sentMessages.removeAll()

        controller.capturePhoto() // second tap = cancel
        await controller.waitForIdle()

        remaining = await controller.countdownRemainingForTesting()
        XCTAssertNil(remaining, "the countdown is cancelled, not restarted")
        // Every camera is told the countdown is off (negative tick clears its
        // overlay and restores its torch)…
        let cancels = sent(transport, RemoteCmd.TimerCountdown.self)
            .compactMap { $0.msg as? RemoteCmd.TimerCountdown }
            .filter { $0.value < 0 }
        XCTAssertEqual(cancels.count, 2)
        // …and nothing is captured, by either the scheduled or fallback path.
        XCTAssertTrue(sent(transport, RemoteCmd.ScheduledCapture.self).isEmpty)
        XCTAssertTrue(sent(transport, RemoteCmd.TakePic.self).isEmpty)
        let capture = await controller.captureStateForTesting()
        XCTAssertNil(capture)
    }

    func testShutterTapDuringRecordCountdownCancels() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.setTimerTickInterval(1000)
        controller.setRigTimer(3)
        controller.startRecording()
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.startRecording() // second tap = cancel
        await controller.waitForIdle()

        let remaining = await controller.countdownRemainingForTesting()
        XCTAssertNil(remaining)
        XCTAssertTrue(sent(transport, RemoteCmd.ScheduledStartRecording.self).isEmpty)
        XCTAssertTrue(sent(transport, RemoteCmd.StartRecordingVideo.self).isEmpty)
        let recording = await controller.recordingStateForTesting()
        XCTAssertNil(recording)
    }

    /// The fast-count-to-zero bug: a tick that was already in flight when its
    /// countdown was cancelled must be inert — it can neither resurrect the old
    /// countdown nor advance a newer one.
    func testStaleTickCannotAdvanceANewerCountdown() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        await controller.setTimerTickInterval(1000)
        controller.setRigTimer(5)
        controller.capturePhoto() // arm (generation 1)
        await controller.waitForIdle()
        controller.capturePhoto() // cancel (generation 2)
        await controller.waitForIdle()
        controller.capturePhoto() // re-arm (generation 3)
        await controller.waitForIdle()

        controller.tell(MCTimerAdvance(generation: 1)) // the late, stale tick
        await controller.waitForIdle()

        let remaining = await controller.countdownRemainingForTesting()
        XCTAssertEqual(remaining, 5, "a stale tick must not advance the countdown")
        XCTAssertTrue(sent(transport, RemoteCmd.ScheduledCapture.self).isEmpty)
    }

    func testSetPhotoQualityFansOut() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        transport.sentMessages.removeAll()
        controller.setPhotoQuality(format: .heif, hdr: .on)
        await controller.waitForIdle()
        let sends = sent(transport, RemoteCmd.SetPhotoQuality.self)
        XCTAssertEqual(Set(sends.flatMap(\.peers)), [camA, camB])
        let q = sends.first?.msg as? RemoteCmd.SetPhotoQuality
        XCTAssertEqual(q?.format, .heif)
        XCTAssertEqual(q?.hdrMode, .on)
    }

    /// Aspect is a rig setting, not an event: it fans to every lane, lands in
    /// the tray snapshot, and a camera (re)advertising while the rig is off the
    /// 16:9 camera default is cropped to match. At the default nothing is sent.
    func testSetAspectRatioFansOutAndReappliesToLateJoiners() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])

        var rig = await controller.rigSettingsSnapshotForTesting()
        XCTAssertEqual(rig.aspectRatio, .sixteenNine, "16:9 is the cameras' own default")

        transport.sentMessages.removeAll()
        controller.setAspectRatio(.fourThree)
        await controller.waitForIdle()

        let sends = sent(transport, RemoteCmd.SetAspectRatio.self)
        XCTAssertEqual(Set(sends.flatMap(\.peers)), [camA, camB])
        XCTAssertTrue(sends.allSatisfy { ($0.msg as? RemoteCmd.SetAspectRatio)?.aspectRatio == .fourThree })
        rig = await controller.rigSettingsSnapshotForTesting()
        XCTAssertEqual(rig.aspectRatio, .fourThree)

        // camB re-advertises (device switch / rejoin) — it is re-cropped.
        transport.sentMessages.removeAll()
        controller.didReceiveMessage(capsWith(only1080), from: camB)
        await controller.waitForIdle()
        let lateSends = sent(transport, RemoteCmd.SetAspectRatio.self)
        XCTAssertEqual(lateSends.flatMap(\.peers), [camB])
        XCTAssertEqual((lateSends.first?.msg as? RemoteCmd.SetAspectRatio)?.aspectRatio, .fourThree)

        // Back at the default, a re-advertising camera is not sent a no-op.
        controller.setAspectRatio(.sixteenNine)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()
        controller.didReceiveMessage(capsWith(only1080), from: camB)
        await controller.waitForIdle()
        XCTAssertTrue(sent(transport, RemoteCmd.SetAspectRatio.self).isEmpty)
    }

    // MARK: - Auto-collect

    func testVideoResourceTransferUpdatesLaneStateAndSaves() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        let progress = Progress(totalUnitCount: 100)

        controller.didStartReceivingResource(name: "RS_a_b_cam1.mov", from: camA, progress: progress)
        await controller.waitForIdle()
        var stateA = await controller.collectionStateForTesting(camA)
        XCTAssertEqual(stateA, .transferring(0))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clip.mov")
        controller.didFinishReceivingResource(name: "RS_a_b_cam1.mov", from: camA, at: url, error: nil)
        await controller.waitForIdle()
        stateA = await controller.collectionStateForTesting(camA)
        XCTAssertEqual(stateA, .collected)
        // camB untouched.
        let stateB = await controller.collectionStateForTesting(camB)
        XCTAssertEqual(stateB, .idle)
    }

    /// The ring is the remote's only word on a transfer: it follows the bytes
    /// all the way to the screen, moves only on whole percents, and a finished
    /// transfer can't be dragged back by the `Progress` it left behind.
    func testTransferProgressReachesTheLaneAndStopsWhenTheTransferEnds() async {
        let (controller, _, display) = await makeController(peers: [camA, camB])
        func published(_ peer: MCPeerID) async -> CameraLink.LaneCollectionState? {
            await controller.waitForIdle()
            // Snapshots reach the display through the main operation queue.
            await withCheckedContinuation { done in
                OperationQueue.main.addOperation { done.resume() }
            }
            return display.lastLanes.first { $0.peerID == peer }?.collection
        }
        let name = "RS_a_b_cam1.mov"
        let progress = Progress(totalUnitCount: 1_000)
        controller.didStartReceivingResource(name: name, from: camA, progress: progress)

        progress.completedUnitCount = 250
        var shown = await published(camA)
        XCTAssertEqual(shown, .transferring(0.25))
        let untouched = await published(camB)
        XCTAssertEqual(untouched, .idle, "progress belongs to the lane that is receiving")

        progress.completedUnitCount = 259
        shown = await published(camA)
        XCTAssertEqual(shown, .transferring(0.25), "under a whole percent the ring has nothing new to draw")

        progress.completedUnitCount = 900
        shown = await published(camA)
        XCTAssertEqual(shown, .transferring(0.9))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clip.mov")
        controller.didFinishReceivingResource(name: name, from: camA, at: url, error: nil)
        progress.completedUnitCount = 950
        shown = await published(camA)
        XCTAssertEqual(shown, .collected, "a settled lane ignores the old transfer's Progress")
    }

    /// A retry starts a new transfer with a new `Progress`: the ring follows
    /// that one from zero, and the dead transfer's can no longer move it.
    func testRetriedTransferFollowsItsOwnProgress() async {
        let (controller, _, _) = await makeController(peers: [camA])
        let name = "RS_a_b_cam1.mov"
        let failedTry = Progress(totalUnitCount: 100)
        controller.didStartReceivingResource(name: name, from: camA, progress: failedTry)
        failedTry.completedUnitCount = 80
        controller.didFinishReceivingResource(name: name, from: camA, at: nil,
                                              error: NSError(domain: "x", code: 1))
        await controller.waitForIdle()

        controller.retryCollection(for: camA)
        let secondTry = Progress(totalUnitCount: 100)
        controller.didStartReceivingResource(name: name, from: camA, progress: secondTry)
        secondTry.completedUnitCount = 10
        failedTry.completedUnitCount = 90
        await controller.waitForIdle()
        let state = await controller.collectionStateForTesting(camA)
        XCTAssertEqual(state, .transferring(0.1))
    }

    func testFailedTransferMarksLaneAndRetryReRequests() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didFinishReceivingResource(
            name: "RS_a_b_cam1.mov", from: camA, at: nil,
            error: NSError(domain: "x", code: 1))
        await controller.waitForIdle()
        let failed = await controller.collectionStateForTesting(camA)
        XCTAssertEqual(failed, .failed)

        transport.sentMessages.removeAll()
        controller.retryCollection(for: camA)
        await controller.waitForIdle()
        // Re-request goes to that camera, and its lane returns to transferring.
        let resends = sent(transport, RemoteCmd.RequestVideoResend.self)
        XCTAssertEqual(resends.map(\.peers), [[camA]])
        let retrying = await controller.collectionStateForTesting(camA)
        XCTAssertEqual(retrying, .transferring(0))
    }

    /// The camera holds `.cameraTransmittingVideo` — dropping every capture
    /// command — until the receiver echoes `StopRecordingVideoResp` after the
    /// clip transfer. The director must send that echo per collected clip, and
    /// on a failed transfer too (the camera returns to `.camera`, where the
    /// retry is still answered). Pins the every-command-dead-after-a-take bug.
    func testCollectedClipEchoesStopRespSoTheCameraUnblocks() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])

        let clip = FileManager.default.temporaryDirectory
            .appendingPathComponent("RS_test_\(UUID().uuidString)_cam1.mov")
        try? Data([0x00]).write(to: clip)
        transport.sentMessages.removeAll()
        controller.didFinishReceivingResource(name: "RS_a_b_cam1.mov", from: camA,
                                              at: clip, error: nil)
        await controller.waitForIdle()

        var echoes = sent(transport, RemoteCmd.StopRecordingVideoResp.self)
        XCTAssertEqual(echoes.map(\.peers), [[camA]],
                       "the collected camera must be released from its transmitting state")
        XCTAssertNil((echoes.first?.msg as? RemoteCmd.StopRecordingVideoResp)?.error)

        // A failed transfer releases the camera too, carrying the error.
        transport.sentMessages.removeAll()
        controller.didFinishReceivingResource(
            name: "RS_a_b_cam2.mov", from: camB, at: nil,
            error: NSError(domain: "x", code: 1))
        await controller.waitForIdle()

        echoes = sent(transport, RemoteCmd.StopRecordingVideoResp.self)
        XCTAssertEqual(echoes.map(\.peers), [[camB]])
        XCTAssertNotNil((echoes.first?.msg as? RemoteCmd.StopRecordingVideoResp)?.error)
    }

    /// A collected clip the director cannot move into Photos is a FAILED
    /// collection — the lane's tile shows it and offers the retry (the camera
    /// still holds the file) instead of a silent log line.
    func testClipThatFailsToImportMarksTheLaneFailed() async {
        let (controller, _, _) = await makeController(peers: [camA])
        await controller.setVideoImporter { _, _, completion in completion(.failed(nil)) }
        let clip = FileManager.default.temporaryDirectory
            .appendingPathComponent("RS_test_\(UUID().uuidString)_cam1.mov")
        try? Data([0x00]).write(to: clip)
        addTeardownBlock { try? FileManager.default.removeItem(at: clip) }

        controller.didFinishReceivingResource(name: "RS_a_b_cam1.mov", from: camA, at: clip, error: nil)
        await controller.waitForIdle()

        let state = await controller.collectionStateForTesting(camA)
        XCTAssertEqual(state, .failed)
    }

    func testReturnedPhotoMarksLaneCollected() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        // A returned still (non-nil pic, no error) is collected on the director.
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0])
        controller.didReceiveMessage(
            RemoteCmd.TakePicResp(sender: nil, pic: jpeg, error: nil), from: camB)
        await controller.waitForIdle()
        let state = await controller.collectionStateForTesting(camB)
        XCTAssertEqual(state, .collected)
    }

    // MARK: - Capture tally (the review counter)

    /// The single pure gate behind every "Rate on App Store" surface.
    func testReviewAskIsEarnedAtTheCaptureThreshold() {
        XCTAssertFalse(hasEarnedReviewAsk(captureCount: mediaCapturedBeforeRequestingReview - 1))
        XCTAssertTrue(hasEarnedReviewAsk(captureCount: mediaCapturedBeforeRequestingReview))
    }

    /// Collected media is tallied on the save's own success signal, one count
    /// per collected lane (a rig shot is N captures). Pins the regression
    /// where the counter lost its callers with the classic monitor (#236), so
    /// no install could ever earn the review ask again.
    func testCollectedPhotoAndClipAreTalliedOnVerifiedSave() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0])
        controller.didReceiveMessage(
            RemoteCmd.TakePicResp(sender: nil, pic: jpeg, error: nil), from: camA)
        await controller.waitForIdle()
        XCTAssertEqual(CaptureTally.count, 1)

        controller.didReceiveMessage(
            RemoteCmd.TakePicResp(sender: nil, pic: jpeg, error: nil), from: camB)
        await controller.waitForIdle()
        XCTAssertEqual(CaptureTally.count, 2, "each collected lane counts on its own")

        let clip = FileManager.default.temporaryDirectory
            .appendingPathComponent("RS_tally_\(UUID().uuidString)_cam1.mov")
        try? Data([0x00]).write(to: clip)
        addTeardownBlock { try? FileManager.default.removeItem(at: clip) }
        controller.didFinishReceivingResource(name: "RS_a_b_cam1.mov", from: camA, at: clip, error: nil)
        await controller.waitForIdle()
        XCTAssertEqual(CaptureTally.count, 3, "a collected clip is a capture too")
    }

    /// A save that never lands is not a capture: a refused photo save and a
    /// failed clip import count nothing.
    func testFailedSavesAreNotTallied() async {
        let (controller, _, _) = await makeController(peers: [camA])
        await controller.setPhotoSaver { _, _, completion in completion(false) }
        await controller.setVideoImporter { _, _, completion in completion(.failed(nil)) }

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0])
        controller.didReceiveMessage(
            RemoteCmd.TakePicResp(sender: nil, pic: jpeg, error: nil), from: camA)
        let clip = FileManager.default.temporaryDirectory
            .appendingPathComponent("RS_tally_\(UUID().uuidString)_cam1.mov")
        try? Data([0x00]).write(to: clip)
        addTeardownBlock { try? FileManager.default.removeItem(at: clip) }
        controller.didFinishReceivingResource(name: "RS_a_b_cam1.mov", from: camA, at: clip, error: nil)
        await controller.waitForIdle()

        XCTAssertEqual(CaptureTally.count, 0)
    }

    // MARK: - Fixtures

    private func multicamCaps() -> RemoteCmd.CameraCapabilitiesResp {
        RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: nil,
            currentCamera: .back, currentLens: .wideAngle, currentZoom: 1.0,
            supportsMulticam: true, error: nil)
    }

    /// Capabilities advertising both a front and a back camera, or only the
    /// back (`bothPositions: false`) — the flip button's enable condition.
    private func flipCaps(bothPositions: Bool) -> RemoteCmd.CameraCapabilitiesResp {
        let lens = RemoteCmd.CameraInfo(
            availableLenses: [.wideAngle], hasFlash: true, hasTorch: true,
            zoomCapabilities: [:], supportedResolutions: [.hd1080p],
            supportedFrameRates: [.fps30],
            resolutionFrameRates: [.hd1080p: [.fps30]],
            supportsHEIF: false, supportsHDR: false)
        return RemoteCmd.CameraCapabilitiesResp(
            frontCamera: bothPositions ? lens : nil, backCamera: lens,
            currentCamera: .back, currentLens: .wideAngle, currentZoom: 1.0,
            supportsMulticam: true, error: nil)
    }

    // MARK: - Camera flip (focused peer only)

    func testFlipGoesOnlyToTheFocusedCamera() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(flipCaps(bothPositions: true), from: camA)
        controller.didReceiveMessage(flipCaps(bothPositions: true), from: camB)
        await controller.setFocusedPeer(camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.flipCamera(camA)
        await controller.waitForIdle()

        let flips = sent(transport, RemoteCmd.ToggleCamera.self)
        XCTAssertEqual(flips.map(\.peers), [[camA]],
                       "framing is per-camera: only the focused peer flips")
    }

    func testFlipResponseUpdatesOnlyThatLane() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(flipCaps(bothPositions: true), from: camA)
        controller.didReceiveMessage(flipCaps(bothPositions: true), from: camB)
        await controller.waitForIdle()

        // The camera flipped to a body that exposes only its back camera; its
        // refreshed capabilities ride the response.
        controller.didReceiveMessage(reply(flipCaps(bothPositions: false), to: .togglecamera), from: camA)
        await controller.waitForIdle()

        let lanes = await controller.lanesForTesting()
        let laneA = lanes.first { $0.peerID == camA }
        let laneB = lanes.first { $0.peerID == camB }
        XCTAssertEqual(laneA?.canFlipCamera, false, "only the responder's lane updates")
        XCTAssertEqual(laneB?.canFlipCamera, true, "the other lane is untouched")
    }

    /// The flip is ungated by advertised positions (mirroring the 1:1 monitor):
    /// a linked focused camera is always flipped, and the camera itself decides
    /// whether it does anything. It is only suppressed when no camera is linked.
    func testFlipSendsWheneverTheFocusedCameraIsLinked() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(flipCaps(bothPositions: false), from: camA)
        await controller.setFocusedPeer(camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.flipCamera(camA)
        await controller.waitForIdle()

        XCTAssertEqual(sent(transport, RemoteCmd.ToggleCamera.self).map(\.peers), [[camA]],
                      "a linked camera is flipped regardless of advertised positions")
    }

    func testFlipIsSuppressedWhenTheFocusedCameraIsNotLinked() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        await controller.setFocusedPeer(camA)
        // The focused camera drops → its lane goes .reconnecting, not .linked.
        transport.connectedPeers = [camB]
        controller.peerDidDisconnect(camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.flipCamera(camA)
        await controller.waitForIdle()

        XCTAssertTrue(sent(transport, RemoteCmd.ToggleCamera.self).isEmpty,
                      "a focused camera that is reconnecting is never flipped")
    }

    // MARK: - Zoom (focused peer only)

    /// Capabilities whose back camera carries a real zoom range, so the lane's
    /// pill has something to draw.
    private func zoomCaps(maxZoom: CGFloat, wideAngle: CGFloat = 1.0,
                          currentZoom: CGFloat? = nil) -> RemoteCmd.CameraCapabilitiesResp {
        let info = RemoteCmd.CameraInfo(
            availableLenses: [.wideAngle], hasFlash: true, hasTorch: true,
            zoomCapabilities: [.wideAngle: RemoteCmd.ZoomRange(minZoom: wideAngle, maxZoom: maxZoom)],
            supportedResolutions: [.hd1080p], supportedFrameRates: [.fps30],
            resolutionFrameRates: [.hd1080p: [.fps30]], supportsHEIF: false, supportsHDR: false,
            zoomStops: [wideAngle, wideAngle * 2], wideAngleZoomFactor: wideAngle)
        return RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: info,
            currentCamera: .back, currentLens: .wideAngle, currentZoom: currentZoom ?? wideAngle,
            supportsMulticam: true, error: nil)
    }

    func testZoomGoesOnlyToTheFocusedCamera() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(zoomCaps(maxZoom: 8), from: camA)
        controller.didReceiveMessage(zoomCaps(maxZoom: 8), from: camB)
        await controller.setFocusedPeer(camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.setZoom(3.0, on: camA)
        await controller.waitForIdle()

        let zooms = sent(transport, RemoteCmd.SetZoom.self)
        XCTAssertEqual(zooms.map(\.peers), [[camA]], "zoom drives only the focused camera")
    }

    func testZoomResponseUpdatesOnlyThatLanesRange() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(zoomCaps(maxZoom: 8, wideAngle: 1.0), from: camA)
        controller.didReceiveMessage(zoomCaps(maxZoom: 8, wideAngle: 1.0), from: camB)
        await controller.waitForIdle()

        controller.didReceiveMessage(reply(zoomCaps(maxZoom: 6, currentZoom: 4.0), to: .setzoom), from: camA)
        await controller.waitForIdle()

        let lanes = await controller.lanesForTesting()
        let a = lanes.first { $0.peerID == camA }
        let b = lanes.first { $0.peerID == camB }
        XCTAssertEqual(a?.zoomFactor, 4.0, "the responder's lane tracks the new factor")
        // Range 1–6 clamps to the 5×wide-angle display ceiling, like the 1:1 monitor.
        XCTAssertEqual(a?.maxZoomFactor, 5.0, "its ceiling is capped at 5×wide")
        XCTAssertEqual(b?.zoomFactor, 1.0, "the other lane is untouched")
    }

    // MARK: - Tap-to-focus (focused peer only)

    private func focusCaps(supportsFocus: Bool) -> RemoteCmd.CameraCapabilitiesResp {
        let info = RemoteCmd.CameraInfo(
            availableLenses: [.wideAngle], hasFlash: true, hasTorch: true,
            zoomCapabilities: [:], supportedResolutions: [.hd1080p],
            supportedFrameRates: [.fps30], resolutionFrameRates: [.hd1080p: [.fps30]],
            supportsHEIF: false, supportsHDR: false)
        return RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: info,
            currentCamera: .back, currentLens: .wideAngle, currentZoom: 1.0,
            supportsFocusPoint: supportsFocus, supportsMulticam: true, error: nil)
    }

    /// The lane snapshot projects `supportsFocusPoint`, so the viewfinder can
    /// withhold the focus tap (no reticle, no paywall) for a camera that can't.
    func testLaneProjectsSupportsFocusPoint() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(focusCaps(supportsFocus: true), from: camA)
        controller.didReceiveMessage(focusCaps(supportsFocus: false), from: camB)
        await controller.waitForIdle()

        let lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.first { $0.peerID == camA }?.supportsFocusPoint, true)
        XCTAssertEqual(lanes.first { $0.peerID == camB }?.supportsFocusPoint, false)
    }

    func testFocusGoesOnlyToTheFocusedCameraWithMappedCoords() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(focusCaps(supportsFocus: true), from: camA)
        controller.didReceiveMessage(focusCaps(supportsFocus: true), from: camB)
        await controller.setFocusedPeer(camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.focusCamera(camA, x: 0.25, y: 0.75)
        await controller.waitForIdle()

        let focuses = sent(transport, RemoteCmd.FocusAtPoint.self)
        XCTAssertEqual(focuses.map(\.peers), [[camA]],
                       "tap-to-focus drives only the focused camera")
        let focus = focuses.first?.msg as? RemoteCmd.FocusAtPoint
        XCTAssertEqual(focus?.x, 0.25)
        XCTAssertEqual(focus?.y, 0.75)
    }

    func testFocusIsDroppedWhenTheFocusedPeerLacksSupport() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(focusCaps(supportsFocus: false), from: camA)
        await controller.setFocusedPeer(camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.focusCamera(camA, x: 0.5, y: 0.5)
        await controller.waitForIdle()

        XCTAssertTrue(sent(transport, RemoteCmd.FocusAtPoint.self).isEmpty,
                      "a peer that never advertised focus support is never sent the command")
    }

    /// A tap is a request, not a fact: the glyph waits for the camera's
    /// answer, and the control counts as in flight until it lands.
    func testTorchWaitsForTheCamerasAnswer() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(multicamCaps(), from: camA)
        controller.didReceiveMessage(multicamCaps(), from: camB)
        await controller.setFocusedPeer(camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.toggleTorch(on: camA)
        await controller.waitForIdle()

        XCTAssertEqual(sent(transport, RemoteCmd.ToggleTorch.self).map(\.peers), [[camA]],
                       "torch drives only the focused camera")
        var lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.first { $0.peerID == camA }?.torchOn, false, "nothing is guessed from the tap")
        XCTAssertEqual(lanes.first { $0.peerID == camA }?.inFlight, [.toggletorch])
        let pending = await controller.pendingForTesting(camA, .toggletorch)
        XCTAssertEqual(pending, 1)

        let answer = RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
            supportsMulticam: true, torchOn: true, inReplyTo: .toggletorch, error: nil)
        controller.didReceiveMessage(answer, from: camA)
        await controller.waitForIdle()

        lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.first { $0.peerID == camA }?.torchOn, true, "the camera said so")
        XCTAssertEqual(lanes.first { $0.peerID == camA }?.inFlight, [])
        XCTAssertEqual(lanes.first { $0.peerID == camB }?.torchOn, false, "no other lane is touched")
    }

    /// The mode pre-warm is sent only to a camera that REPORTS a mode
    /// (presence is the capability, like exposure), and a camera joining
    /// with a different mode is brought in line — settings, not events.
    func testSetCameraModeIsGatedOnTheReportedModeAndReconciled() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        func caps(_ mode: RecordingMode?) -> RemoteCmd.CameraCapabilitiesResp {
            RemoteCmd.CameraCapabilitiesResp(
                frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
                supportsMulticam: true, cameraMode: mode, error: nil)
        }
        // Old peer: no reported mode, no command — ever.
        controller.didReceiveMessage(caps(nil), from: camA)
        await controller.waitForIdle()
        controller.setCameraMode(.Video)
        await controller.waitForIdle()
        XCTAssertTrue(sent(transport, RemoteCmd.SetCameraMode.self).isEmpty, "no reported mode, no command")

        // Reporting peer whose mode disagrees with the rig: reconciled on receipt.
        controller.didReceiveMessage(caps(.Photo), from: camA)
        await controller.waitForIdle()
        let modes = sent(transport, RemoteCmd.SetCameraMode.self).compactMap { ($0.msg as? RemoteCmd.SetCameraMode)?.mode }
        XCTAssertEqual(modes, [.Video], "the rig's mode wins on join")
    }

    /// Portrait is offered only when every camera reports it, and a camera
    /// that can't take it drops a Portrait rig back to Photo.
    func testPortraitNeedsEveryCameraAndFallsBackToPhoto() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        func caps(portrait: Bool) -> RemoteCmd.CameraCapabilitiesResp {
            RemoteCmd.CameraCapabilitiesResp(
                frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
                supportsMulticam: true, cameraMode: .Photo,
                portrait: portrait ? PortraitState(aperture: 4.5, minAperture: 1.4, maxAperture: 16) : nil,
                error: nil)
        }
        controller.didReceiveMessage(caps(portrait: true), from: camA)
        await controller.waitForIdle()
        var settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertFalse(settings.portraitAvailable, "camB hasn't said it can")

        controller.didReceiveMessage(caps(portrait: true), from: camB)
        await controller.waitForIdle()
        settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertTrue(settings.portraitAvailable, "every camera can")

        controller.setCameraMode(.Portrait)
        await controller.waitForIdle()
        let before = sent(transport, RemoteCmd.SetCameraMode.self).count

        // camB flips to a lens without depth.
        controller.didReceiveMessage(caps(portrait: false), from: camB)
        await controller.waitForIdle()
        settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertFalse(settings.portraitAvailable)
        let modes = sent(transport, RemoteCmd.SetCameraMode.self).dropFirst(before)
            .compactMap { ($0.msg as? RemoteCmd.SetCameraMode)?.mode }
        XCTAssertFalse(modes.isEmpty, "the rig is told to leave Portrait")
        XCTAssertTrue(modes.allSatisfy { $0 == .Photo }, "and drops to Photo, never Portrait")
    }

    /// Exposure is sent only to a camera whose state carries the block, and
    /// Manual only when the block says the device accepts it.
    func testExposureIsGatedOnTheLanesExposureBlock() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        func caps(_ exposure: ExposureState?) -> RemoteCmd.CameraCapabilitiesResp {
            RemoteCmd.CameraCapabilitiesResp(
                frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
                supportsMulticam: true, exposure: exposure, error: nil)
        }
        controller.didReceiveMessage(caps(nil), from: camA)
        await controller.waitForIdle()
        controller.setExposure(.auto(bias: 1), on: camA)
        await controller.waitForIdle()
        XCTAssertTrue(sent(transport, RemoteCmd.SetExposure.self).isEmpty, "no block, no command")

        let biasOnly = ExposureState(
            mode: .auto, bias: 0, minBias: -2, maxBias: 2, targetOffset: 0, supportsManual: false,
            durationSeconds: 0, iso: 0, minDurationSeconds: 0, maxDurationSeconds: 0, minISO: 0, maxISO: 0)
        controller.didReceiveMessage(caps(biasOnly), from: camA)
        await controller.waitForIdle()
        controller.setExposure(.manual(durationSeconds: 0.01, iso: 100), on: camA)
        controller.setExposure(.auto(bias: 1), on: camA)
        await controller.waitForIdle()
        let intents = sent(transport, RemoteCmd.SetExposure.self).compactMap { ($0.msg as? RemoteCmd.SetExposure)?.intent }
        XCTAssertEqual(intents, [.auto(bias: 1)], "bias only: Manual is dropped, Auto goes")
        let pending = await controller.pendingForTesting(camA, .setexposure)
        XCTAssertEqual(pending, 1, "counted in flight like every control command")
    }

    /// A ruler drag asks far faster than a camera applies. One SetExposure
    /// is in flight at a time; everything asked meanwhile folds into one
    /// queued intent, sent when the camera answers — so the camera never
    /// works through a backlog of stale values.
    func testExposureIsLatestWinsOneInFlight() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        let manual = ExposureState(
            mode: .manual, bias: 0, minBias: -8, maxBias: 8, targetOffset: 0, supportsManual: true,
            durationSeconds: 0.01, iso: 100, minDurationSeconds: 1.0 / 8000, maxDurationSeconds: 1,
            minISO: 32, maxISO: 3200)
        func caps(replyingTo action: RemoteShutter_CommandAction) -> RemoteCmd.CameraCapabilitiesResp {
            let caps = RemoteCmd.CameraCapabilitiesResp(
                frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
                supportsMulticam: true, exposure: manual, error: nil)
            caps.inReplyTo = action
            return caps
        }
        func intents() -> [ExposureIntent] {
            sent(transport, RemoteCmd.SetExposure.self).compactMap { ($0.msg as? RemoteCmd.SetExposure)?.intent }
        }
        controller.didReceiveMessage(caps(replyingTo: .requestcapabilities), from: camA)
        await controller.waitForIdle()

        controller.setExposure(.manual(durationSeconds: 1.0 / 125, iso: 0), on: camA)
        controller.setExposure(.manual(durationSeconds: 1.0 / 100, iso: 0), on: camA)
        controller.setExposure(.manual(durationSeconds: 1.0 / 80, iso: 0), on: camA)
        controller.setExposure(.manual(durationSeconds: 0, iso: 800), on: camA)
        await controller.waitForIdle()
        XCTAssertEqual(intents(), [.manual(durationSeconds: 1.0 / 125, iso: 0)], "the rest wait for the answer")

        controller.didReceiveMessage(caps(replyingTo: .setexposure), from: camA)
        await controller.waitForIdle()
        XCTAssertEqual(intents().last, .manual(durationSeconds: 1.0 / 80, iso: 800),
                       "one command carries the newest shutter and the newest ISO")
        XCTAssertEqual(intents().count, 2)

        controller.didReceiveMessage(caps(replyingTo: .setexposure), from: camA)
        await controller.waitForIdle()
        XCTAssertEqual(intents().count, 2, "nothing queued, nothing more sent")
        let pending = await controller.pendingForTesting(camA, .setexposure)
        XCTAssertEqual(pending, 0)

        // Hiding the controls mid-drag: Auto replaces the Manual still queued.
        controller.setExposure(.manual(durationSeconds: 1.0 / 60, iso: 0), on: camA)
        controller.setExposure(.manual(durationSeconds: 1.0 / 50, iso: 0), on: camA)
        controller.setExposureControls(false)
        controller.didReceiveMessage(caps(replyingTo: .setexposure), from: camA)
        await controller.waitForIdle()
        XCTAssertEqual(intents().last, .auto(bias: 0))
        XCTAssertEqual(intents().count, 4, "1/50 never goes out")
    }

    /// A send the transport refuses is settled on the spot: not in flight,
    /// and the operator is told.
    func testControlSendFailureIsReportedAndNotLeftInFlight() async {
        let (controller, transport, display) = await makeController(peers: [camA])
        controller.didReceiveMessage(multicamCaps(), from: camA)
        await controller.waitForIdle()
        transport.sendResult = false

        controller.setZoom(2.0, on: camA)
        await controller.waitForIdle()

        let pending = await controller.pendingForTesting(camA, .setzoom)
        XCTAssertEqual(pending, 0)
        await pumpMainUntil { !display.transientErrors.isEmpty }
        XCTAssertEqual(display.transientErrors.count, 1)
    }

    /// A camera that never answers is not waited on forever: the deadline
    /// clears the in-flight count and reports it, leaving the last reported
    /// state untouched.
    func testUnansweredControlExpiresWithAnError() async {
        let (controller, _, display) = await makeController(peers: [camA])
        controller.didReceiveMessage(multicamCaps(), from: camA)
        await controller.setControlReplyTimeout(0.05)
        await controller.waitForIdle()

        controller.toggleFlash(on: camA)
        await controller.waitForIdle()
        var pending = await controller.pendingForTesting(camA, .toggleflash)
        XCTAssertEqual(pending, 1)

        await pumpMainUntil { !display.transientErrors.isEmpty }
        await controller.waitForIdle()
        pending = await controller.pendingForTesting(camA, .toggleflash)
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(display.transientErrors.count, 1)
        let lane = await controller.lanesForTesting().first { $0.peerID == camA }
        XCTAssertEqual(lane?.flashOn, false, "no answer, no change")
    }

    /// Rig settings are re-applied from what the camera REPORTS, so a reply
    /// that confirms the setting never triggers the command again (no
    /// request/reply loop), while a camera that reports otherwise is brought
    /// back in line.
    func testRigSettingIsReappliedOnlyWhenTheCameraReportsOtherwise() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        controller.didReceiveMessage(multicamCaps(), from: camA)
        await controller.waitForIdle()
        controller.setAspectRatio(.fourThree)
        await controller.waitForIdle()
        XCTAssertEqual(sent(transport, RemoteCmd.SetAspectRatio.self).count, 1)

        func caps(_ aspect: AspectRatio) -> RemoteCmd.CameraCapabilitiesResp {
            RemoteCmd.CameraCapabilitiesResp(
                frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
                supportsMulticam: true, aspectRatio: aspect, error: nil)
        }
        controller.didReceiveMessage(reply(caps(.fourThree), to: .setaspectratio), from: camA)
        await controller.waitForIdle()
        XCTAssertEqual(sent(transport, RemoteCmd.SetAspectRatio.self).count, 1, "confirmed: nothing to re-send")

        controller.didReceiveMessage(caps(.sixteenNine), from: camA)   // the camera reset on its own
        await controller.waitForIdle()
        XCTAssertEqual(sent(transport, RemoteCmd.SetAspectRatio.self).count, 2, "brought back in line once")
    }

    // MARK: - Portrait rig settings (aperture + output)

    private func portraitCaps(_ portrait: PortraitState?,
                              replyingTo action: RemoteShutter_CommandAction = .requestcapabilities)
        -> RemoteCmd.CameraCapabilitiesResp {
        RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: nil, currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
            supportsMulticam: true, portrait: portrait, inReplyTo: action, error: nil)
    }

    private func portraitState(_ aperture: Float = 4.5, min: Float = 1.4, max: Float = 16) -> PortraitState {
        PortraitState(aperture: aperture, minAperture: min, maxAperture: max)
    }

    private func sentPortraits(_ transport: FakeMultipeerService) -> [(peer: MCPeerID, aperture: Float)] {
        sent(transport, RemoteCmd.SetPortrait.self).flatMap { entry -> [(MCPeerID, Float)] in
            guard let cmd = entry.msg as? RemoteCmd.SetPortrait else { return [] }
            return entry.peers.map { ($0, cmd.aperture) }
        }
    }

    /// The aperture is a rig setting: one drag reaches every Portrait
    /// camera in the rig, 1, 2 or 4 of them, and never a camera without the
    /// block. Each send is counted in flight until that camera answers.
    func testPortraitApertureFansOutToEveryPortraitCamera() async {
        let camC = MCPeerID(displayName: "CameraC")
        let camD = MCPeerID(displayName: "CameraD")
        let rigs: [(peers: [MCPeerID], withoutPortrait: Set<MCPeerID>)] = [
            ([camA], []),
            ([camA, camB], []),
            ([camA, camB, camC, camD], [camC])
        ]
        for rig in rigs {
            let (controller, transport, _) = await makeController(peers: rig.peers)
            for peer in rig.peers {
                controller.didReceiveMessage(
                    portraitCaps(rig.withoutPortrait.contains(peer) ? nil : portraitState()), from: peer)
            }
            await controller.waitForIdle()
            XCTAssertTrue(sentPortraits(transport).isEmpty, "every camera already matches the rig")

            controller.setPortrait(aperture: 2.8)
            await controller.waitForIdle()

            let expected = rig.peers.filter { !rig.withoutPortrait.contains($0) }
            let sends = sentPortraits(transport)
            XCTAssertEqual(sends.map(\.peer), expected, "\(rig.peers.count) cameras: the Portrait ones, once each")
            XCTAssertTrue(sends.allSatisfy { $0.aperture == 2.8 })
            for peer in rig.peers {
                let pending = await controller.pendingForTesting(peer, .setportrait)
                XCTAssertEqual(pending, rig.withoutPortrait.contains(peer) ? 0 : 1)
            }

            // Each camera answers with what it applied: nothing left in flight,
            // nothing re-sent.
            for peer in expected {
                controller.didReceiveMessage(portraitCaps(portraitState(2.8), replyingTo: .setportrait), from: peer)
            }
            await controller.waitForIdle()
            XCTAssertEqual(sentPortraits(transport).count, expected.count, "a confirming reply sends nothing")
            for peer in rig.peers {
                let pending = await controller.pendingForTesting(peer, .setportrait)
                XCTAssertEqual(pending, 0)
            }
            let settings = await controller.rigSettingsSnapshotForTesting()
            XCTAssertEqual(settings.portrait?.aperture, 2.8, "the ruler reads the cameras' report")
            controller.stop()
        }
    }

    /// A camera that joins, or swaps lens and comes back at its default, is
    /// brought to the rig's aperture; the screen shows the reports, never
    /// the tap.
    func testPortraitCameraJoiningOrSwappingLensIsBroughtInLine() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(portraitCaps(portraitState()), from: camA)
        await controller.waitForIdle()
        var intent = await controller.rigPortraitForTesting()
        XCTAssertEqual(intent, RigPortraitIntent(aperture: 4.5),
                       "the rig opens at what the first camera reports")

        controller.setPortrait(aperture: 2.8)
        await controller.waitForIdle()
        XCTAssertEqual(sentPortraits(transport).map(\.peer), [camA])
        var settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertEqual(settings.portrait?.aperture, 4.5, "nothing is guessed from the tap")

        controller.didReceiveMessage(portraitCaps(portraitState(2.8), replyingTo: .setportrait), from: camA)
        await controller.waitForIdle()
        settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertEqual(settings.portrait?.aperture, 2.8)

        // camB joins at the camera default.
        controller.didReceiveMessage(portraitCaps(portraitState()), from: camB)
        await controller.waitForIdle()
        var sends = sentPortraits(transport)
        XCTAssertEqual(sends.count, 2)
        XCTAssertEqual(sends.last?.peer, camB)
        XCTAssertEqual(sends.last?.aperture, 2.8)

        controller.didReceiveMessage(portraitCaps(portraitState(2.8), replyingTo: .setportrait), from: camB)
        await controller.waitForIdle()
        XCTAssertEqual(sentPortraits(transport).count, 2)

        // camB swaps lens and pushes a state back at its default.
        controller.didReceiveMessage(portraitCaps(portraitState(), replyingTo: .switchlens), from: camB)
        await controller.waitForIdle()
        sends = sentPortraits(transport)
        XCTAssertEqual(sends.count, 3)
        XCTAssertEqual(sends.last?.peer, camB)
        XCTAssertEqual(sends.last?.aperture, 2.8)
        intent = await controller.rigPortraitForTesting()
        XCTAssertEqual(intent, RigPortraitIntent(aperture: 2.8))
    }

    /// Mid-drag, a camera's replies trail the ruler. While a SetPortrait is
    /// in flight its replies re-send nothing; the last one settles it.
    func testPortraitRepliesMidDragDoNotResend() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        controller.didReceiveMessage(portraitCaps(portraitState()), from: camA)
        await controller.waitForIdle()
        controller.setPortrait(aperture: 4)
        controller.setPortrait(aperture: 3.5)
        controller.setPortrait(aperture: 2.8)
        await controller.waitForIdle()
        XCTAssertEqual(sentPortraits(transport).map(\.aperture), [4, 3.5, 2.8])

        controller.didReceiveMessage(portraitCaps(portraitState(4), replyingTo: .setportrait), from: camA)
        controller.didReceiveMessage(portraitCaps(portraitState(3.5), replyingTo: .setportrait), from: camA)
        await controller.waitForIdle()
        XCTAssertEqual(sentPortraits(transport).count, 3, "older answers are not corrected")

        controller.didReceiveMessage(portraitCaps(portraitState(2.8), replyingTo: .setportrait), from: camA)
        await controller.waitForIdle()
        XCTAssertEqual(sentPortraits(transport).count, 3)
        let pending = await controller.pendingForTesting(camA, .setportrait)
        XCTAssertEqual(pending, 0)
    }

    /// The ruler spans what every camera accepts. A camera with a narrower
    /// range narrows the rig, and every camera follows, so they all shoot
    /// the same blur.
    func testPortraitRangeIsTheIntersectionAndNarrowsTheRig() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(portraitCaps(portraitState()), from: camA)
        await controller.waitForIdle()
        controller.setPortrait(aperture: 1.4)
        controller.didReceiveMessage(portraitCaps(portraitState(1.4), replyingTo: .setportrait), from: camA)
        await controller.waitForIdle()
        XCTAssertEqual(sentPortraits(transport).count, 1)

        controller.didReceiveMessage(portraitCaps(portraitState(4.5, min: 2, max: 11)), from: camB)
        await controller.waitForIdle()
        let settings = await controller.rigSettingsSnapshotForTesting()
        XCTAssertEqual(settings.portrait?.minAperture, 2)
        XCTAssertEqual(settings.portrait?.maxAperture, 11)
        let sends = sentPortraits(transport).dropFirst()
        XCTAssertEqual(Set(sends.map(\.peer)), [camA, camB], "both cameras move to f/2")
        XCTAssertTrue(sends.allSatisfy { $0.aperture == 2 })
        let intent = await controller.rigPortraitForTesting()
        XCTAssertEqual(intent.aperture, 2)
    }

    func testPortraitCorrectionIsTheReachableApertureOrNothing() {
        let reported = PortraitState(aperture: 4.5, minAperture: 2, maxAperture: 11)
        XCTAssertNil(RigPortraitIntent().correction(for: reported), "no intent yet, nothing to say")
        XCTAssertNil(RigPortraitIntent(aperture: 2.8).correction(for: nil), "no block: never sent")
        XCTAssertNil(RigPortraitIntent(aperture: 4.505).correction(for: reported),
                     "within a rounding hair is a match")
        XCTAssertEqual(RigPortraitIntent(aperture: 2.8).correction(for: reported), 2.8)
        XCTAssertEqual(RigPortraitIntent(aperture: 1.4).correction(for: reported), 2,
                       "clamped into what the camera accepts")
        XCTAssertNil(RigPortraitIntent(aperture: 1.4)
                        .correction(for: PortraitState(aperture: 2, minAperture: 2, maxAperture: 11)),
                     "a camera already at its end is not asked again")
    }

    func testPortraitReportIntersectsRanges() {
        XCTAssertNil(RigPortraitReport(states: []))
        let wide = PortraitState(aperture: 1.4, minAperture: 1.4, maxAperture: 16)
        let narrow = PortraitState(aperture: 4.5, minAperture: 2, maxAperture: 11)
        let report = RigPortraitReport(states: [wide, narrow])
        XCTAssertEqual(report?.minAperture, 2)
        XCTAssertEqual(report?.maxAperture, 11)
        XCTAssertEqual(report?.aperture, 2, "the first camera's value, inside the shared range")
        XCTAssertNil(RigPortraitReport(states: [
            PortraitState(aperture: 2, minAperture: 1.4, maxAperture: 2),
            PortraitState(aperture: 4, minAperture: 4, maxAperture: 16)
        ]), "no shared value, no ruler")
    }

    // MARK: - Add-camera list name resolution (shared with the scanner)

    /// A key-hashed peer, re-deliverable with an upgraded name (same identity).
    private func hashedPeer(_ tag: UInt8, name: String) -> MCPeerID {
        PeerID(keyHash: Data([0x12, 0x20]) + Data(repeating: tag, count: 32), displayName: name)
    }

    func testAvailableListUpgradesReDeliveredPeerName() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        // Found first as a hash placeholder, then re-delivered resolved.
        controller.browserDidFindPeer(hashedPeer(0xCD, name: "QmQqML3n…"))
        await controller.waitForIdle()
        controller.browserDidFindPeer(hashedPeer(0xCD, name: "iPad"))
        await controller.waitForIdle()

        let available = await controller.availablePeersForTesting()
        XCTAssertEqual(available.count, 1, "the re-delivery upgrades in place, not a duplicate")
        XCTAssertEqual(available.first?.displayName, "iPad",
                       "the sheet shows the resolved name, not the hash placeholder")
    }

    func testCameraAddedMidSessionGetsResolvedLaneLabel() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        controller.browserDidFindPeer(hashedPeer(0xEF, name: "Qm7z…"))
        await controller.waitForIdle()
        let resolved = hashedPeer(0xEF, name: "iPhone 15")
        controller.browserDidFindPeer(resolved)
        await controller.waitForIdle()

        // Invite it from the sheet and let it connect.
        controller.inviteCamera(resolved)
        transport.connectedPeers = [camA, resolved]
        controller.peerDidConnect(resolved)
        await controller.waitForIdle()

        let lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.first { $0.peerID == resolved }?.displayName, "iPhone 15",
                       "the mid-session lane label is the resolved name")
    }

    // MARK: - Per-camera disconnect

    func testDisconnectSendsEndSessionToOnlyThatCameraAndRemovesItsLane() async {
        let (controller, transport, display) = await makeController(peers: [camA, camB])
        await controller.setFocusedPeer(camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.disconnectCamera(camA)
        await controller.waitForIdle()

        let goodbyes = sent(transport, RemoteCmd.EndSession.self)
        XCTAssertEqual(goodbyes.map(\.peers), [[camA]],
                       "the goodbye addresses only the disconnected camera")
        let lanes = await controller.lanesForTesting()
        XCTAssertEqual(lanes.map(\.peerID), [camB], "its lane is dropped")
        // Focus moved off the removed camera to the remaining one.
        let focused = await controller.focusedPeerForTesting()
        XCTAssertEqual(focused, camB)
        XCTAssertFalse(display.didExit, "the rig still has a camera, so it stays open")
    }

    func testDisconnectingTheLastCameraExitsTheDirector() async {
        let (controller, _, display) = await makeController(peers: [camA])
        await controller.waitForIdle()

        controller.disconnectCamera(camA)
        await controller.waitForIdle()

        let lanes = await controller.lanesForTesting()
        XCTAssertTrue(lanes.isEmpty)
        // exitMulticam() is posted to the main queue; wait for that hop before
        // reading the display flag (waitForIdle only drains the actor inbox).
        await eventuallyOnMain { display.didExit }
        XCTAssertTrue(display.didExit, "disconnecting the last camera leaves the director")
    }

    private func sendFrame() -> RemoteCmd.SendFrame {
        RemoteCmd.SendFrame(data: Data([1, 2, 3]), sender: nil,
                            fps: 30, camPosition: .back, camOrientation: .portrait,
                            codec: .vp9, sequenceNumber: 1)
    }

    // MARK: - Recording truth and clip arrival (the 1:1 monitor's invariants, on the director)

    /// A clip is a fact outside the protocol: one that lands after the take
    /// has already settled to monitoring is still imported.
    func testClipArrivingAfterTheTakeSettledIsStillImported() async {
        let (controller, _, _) = await makeController(peers: [camA])
        let imported = Locked<[URL]>([])
        await controller.setVideoImporter { url, _, completion in
            imported.mutate { $0.append(url) }
            completion(.saved)
        }
        let settled = await controller.recordingStateForTesting()
        XCTAssertNil(settled)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("late-clip.mov")
        controller.didFinishReceivingResource(name: "RS_a_b_cam1.mov", from: camA, at: url, error: nil)
        await controller.waitForIdle()

        XCTAssertEqual(imported.value, [url])
        let state = await controller.collectionStateForTesting(camA)
        XCTAssertEqual(state, .collected)
    }

    /// A clip landing while a photo ack window is open is imported, and the
    /// shot in flight is untouched.
    func testClipLandingDuringAPhotoWindowIsStillImported() async {
        let (controller, _, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        let imported = Locked<[URL]>([])
        await controller.setVideoImporter { url, _, completion in
            imported.mutate { $0.append(url) }
            completion(.saved)
        }
        controller.capturePhoto()
        await controller.waitForIdle()
        let inFlight = await controller.captureStateForTesting()
        XCTAssertNotNil(inFlight)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mid-shot-clip.mov")
        controller.didFinishReceivingResource(name: "RS_a_b_cam1.mov", from: camA, at: url, error: nil)
        await controller.waitForIdle()

        XCTAssertEqual(imported.value, [url])
        let stillInFlight = await controller.captureStateForTesting()
        XCTAssertEqual(stillInFlight?.id, inFlight?.id, "the landed clip does not disturb the shot in flight")
    }

    /// The arming window is a state, not a flag: a camera reporting idle while
    /// its pipeline arms is what starting means. The take is not aborted, and
    /// the ack still confirms it.
    func testIdleReportDuringStartWindowDoesNotAbortTheTake() async {
        let (controller, _, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        controller.startRecording()
        await controller.waitForIdle()
        let recID = await controller.startingStateForTesting()?.id
        XCTAssertNotNil(recID)

        controller.didReceiveMessage(RemoteCmd.CameraStateReport(seq: 1, state: .idle), from: camA)
        await controller.waitForIdle()
        let stillStarting = await controller.startingStateForTesting()?.id
        XCTAssertEqual(stillStarting, recID, "an idle report during arming is no news")

        controller.didReceiveMessage(RemoteCmd.ScheduledRecordingAck(captureId: recID!, isStop: false), from: camA)
        await controller.waitForIdle()
        let recording = await controller.recordingStateForTesting()
        XCTAssertNotNil(recording, "the ack confirms the take")
    }

    /// Stop → restart back to back: the stale idle must not eat the new take's
    /// tick. The lane shows the restart's elapsed time and the shutter agrees.
    func testRapidStopRestartKeepsTimerAndShutterInAgreement() async {
        let (controller, _, display) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 1, state: .recording(elapsedMillis: 10_000)), from: camA)
        controller.didReceiveMessage(RemoteCmd.CameraStateReport(seq: 2, state: .idle), from: camA)
        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 3, state: .recording(elapsedMillis: 2_000)), from: camA)
        await controller.waitForIdle()
        await pumpMainUntil { display.lastLanes.first?.recordingElapsedMillis == 2_000 }

        XCTAssertEqual(display.lastLanes.first?.recordingElapsedMillis, 2_000,
                       "the new take's tick survives the stale idle")
        XCTAssertEqual(display.lastLanes.first?.isRecording, true)
        XCTAssertTrue(display.recording, "dot and timer agree, always")
    }

    /// A camera that re-announces restarted its session and its report
    /// sequence: the cursor is zeroed so its next report — seq 1 again —
    /// lands, and the lane re-derives the camera's truth instead of dropping
    /// it as stale.
    func testReannounceResetsTheReportCursorSoTruthIsRePulled() async {
        let (controller, _, _) = await makeController(peers: [camA])
        await controller.seedLaneForTesting(camA, supportsMulticam: true, offsetMillis: 0)
        controller.didReceiveMessage(
            RemoteCmd.CameraStateReport(seq: 7, state: .recording(elapsedMillis: 5_000)), from: camA)
        await controller.waitForIdle()
        var recording = await controller.isRecordingForTesting(camA)
        XCTAssertTrue(recording)

        controller.didReceiveMessage(RemoteCmd.PeerBecameCamera.createWithDefaults(), from: camA)
        controller.didReceiveMessage(RemoteCmd.CameraStateReport(seq: 1, state: .idle), from: camA)
        await controller.waitForIdle()
        recording = await controller.isRecordingForTesting(camA)
        XCTAssertFalse(recording, "the fresh session's first report lands")
    }

    // MARK: - Camera device selection (a Mac's several cameras)

    private func deviceCaps(_ ids: [String], active: String) -> RemoteCmd.CameraCapabilitiesResp {
        let lens = RemoteCmd.CameraInfo(
            availableLenses: [.wideAngle], hasFlash: false, hasTorch: false,
            zoomCapabilities: [:], supportedResolutions: [.hd1080p],
            supportedFrameRates: [.fps30],
            resolutionFrameRates: [.hd1080p: [.fps30]],
            supportsHEIF: false, supportsHDR: false)
        return RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: lens,
            currentCamera: .back, currentLens: .wideAngle, currentZoom: 1.0,
            cameraDevices: ids.map {
                RemoteCmd.CameraDeviceEntry(uniqueID: $0, localizedName: $0, positionRaw: 0,
                                            isActive: $0 == active, isSuspended: false, info: nil)
            },
            activeDeviceID: active, supportsMulticam: true, error: nil)
    }

    func testSelectCameraDeviceGoesOnlyToThatPeer() async {
        let (controller, transport, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(deviceCaps(["builtin", "usb"], active: "builtin"), from: camA)
        controller.didReceiveMessage(deviceCaps(["builtin", "usb"], active: "builtin"), from: camB)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.selectCameraDevice("usb", on: camA)
        await controller.waitForIdle()

        let sends = sent(transport, RemoteCmd.SelectCameraDevice.self)
        XCTAssertEqual(sends.map(\.peers), [[camA]], "routing is a parameter of the command")
        XCTAssertEqual((sends.first?.msg as? RemoteCmd.SelectCameraDevice)?.uniqueID, "usb")
    }

    /// The gate: a peer that advertised no device list (a phone) is never sent
    /// a device selection — there is nothing on it to select.
    func testSelectCameraDeviceIsDroppedWhenThePeerAdvertisedNoDevices() async {
        let (controller, transport, _) = await makeController(peers: [camA])
        controller.didReceiveMessage(flipCaps(bothPositions: true), from: camA)
        await controller.waitForIdle()
        transport.sentMessages.removeAll()

        controller.selectCameraDevice("usb", on: camA)
        await controller.waitForIdle()

        XCTAssertTrue(sent(transport, RemoteCmd.SelectCameraDevice.self).isEmpty)
    }

    /// The camera answers with its refreshed capabilities; only that lane's
    /// device list and active device move.
    func testSelectDeviceResponseUpdatesOnlyThatLane() async {
        let (controller, _, _) = await makeController(peers: [camA, camB])
        controller.didReceiveMessage(deviceCaps(["builtin", "usb", "continuity"], active: "builtin"), from: camA)
        controller.didReceiveMessage(deviceCaps(["builtin", "usb"], active: "builtin"), from: camB)
        await controller.waitForIdle()

        controller.didReceiveMessage(
            reply(deviceCaps(["builtin", "usb", "continuity"], active: "usb"), to: .selectcameradevice),
            from: camA)
        await controller.waitForIdle()

        let lanes = await controller.lanesForTesting()
        let laneA = lanes.first { $0.peerID == camA }
        let laneB = lanes.first { $0.peerID == camB }
        XCTAssertEqual(laneA?.activeDeviceID, "usb")
        XCTAssertEqual(laneA?.switchControl, .deviceMenu, "three cameras: a menu")
        XCTAssertEqual(laneB?.activeDeviceID, "builtin")
        XCTAssertEqual(laneB?.switchControl, .flipButton, "two cameras: a flip")
    }

    func testSelectDeviceErrorSurfacesATransientError() async {
        let (controller, _, display) = await makeController(peers: [camA])
        controller.didReceiveMessage(deviceCaps(["builtin", "usb", "obs"], active: "builtin"), from: camA)
        await controller.waitForIdle()

        controller.didReceiveMessage(
            reply(deviceCaps(["builtin", "usb", "obs"], active: "builtin"), to: .selectcameradevice,
                  error: NSError(domain: "OBS Virtual Camera delivers no frames", code: 0)),
            from: camA)
        await controller.waitForIdle()
        await pumpMainUntil { !display.transientErrors.isEmpty }

        XCTAssertTrue(display.transientErrors.first?.hasSuffix("OBS Virtual Camera delivers no frames") ?? false)
        let lane = await controller.lanesForTesting().first { $0.peerID == camA }
        XCTAssertEqual(lane?.activeDeviceID, "builtin", "a refused switch leaves the device alone")
    }
}
