//
//  DualCameraTests.swift
//  RemoteShutterTests
//
//  A phone shooting with both cameras, end to end without the cameras: the
//  lane naming, the wire, and a director with a two-lane phone connected
//  through the real `LaneMux` on both sides of a loopback transport.
//

import XCTest
import MPCCompat
import Stormo
import AVFoundation
@testable import RemoteShutter

// MARK: - Lane naming

final class LanePeerTests: XCTestCase {

    func testLaneZeroIsTheDevice() {
        let device = MCPeerID(displayName: "Phone")
        XCTAssertEqual(LanePeer.peer(device, lane: 0), device)
        XCTAssertEqual(LanePeer.split(device).lane, 0)
        XCTAssertEqual(LanePeer.split(device).device, device)
    }

    func testALaneIsItsOwnPeerAndSplitsBackToItsDevice() {
        let device = MCPeerID(displayName: "Phone")
        let front = LanePeer.peer(device, lane: 1)
        XCTAssertNotEqual(front, device)
        XCTAssertEqual(front, LanePeer.peer(device, lane: 1), "the same lane is the same peer every time")
        XCTAssertEqual(LanePeer.split(front).device, device)
        XCTAssertEqual(LanePeer.split(front).lane, 1)
    }

    func testTheSecondCameraIsNamedAfterItsDeviceAndFitsTheNameLimit() {
        XCTAssertEqual(LanePeer.name("Phone", lane: 1), "Phone Front")
        let long = String(repeating: "N", count: DeviceNamePreference.maxLength)
        let name = LanePeer.name(long, lane: 1)
        XCTAssertEqual(name.count, DeviceNamePreference.maxLength)
        XCTAssertTrue(name.hasSuffix(" Front"))
        XCTAssertNotEqual(CaptureFileName.component(name), CaptureFileName.component(long),
                          "the two cameras must never share a file-name field")
    }

    func testAResourceNameCarriesItsLane() {
        XCTAssertEqual(LanePeer.resourceName("clip.mov", lane: 0), "clip.mov")
        let wire = LanePeer.resourceName("clip.mov", lane: 1)
        XCTAssertEqual(LanePeer.splitResourceName(wire).name, "clip.mov")
        XCTAssertEqual(LanePeer.splitResourceName(wire).lane, 1)
        // A name that merely looks like one is left alone.
        XCTAssertEqual(LanePeer.splitResourceName("lane~x.mov").lane, 0)
        XCTAssertEqual(LanePeer.splitResourceName("lanes.mov").name, "lanes.mov")
    }
}

// MARK: - Wire

final class DualCameraWireTests: XCTestCase {

    private func roundTrip(_ message: Message) -> Message? {
        serializeToFlatBuffer(message).flatMap { RemoteCmd.fromFlatBuffer($0) }
    }

    func testSetDualCameraRoundTrips() {
        XCTAssertEqual((roundTrip(RemoteCmd.SetDualCamera(enabled: true)) as? RemoteCmd.SetDualCamera)?.enabled, true)
        XCTAssertEqual((roundTrip(RemoteCmd.SetDualCamera(enabled: false)) as? RemoteCmd.SetDualCamera)?.enabled, false)
    }

    func testTheDualCameraBlockIsPresentOnlyWhenTheCameraHasTheSwitch() {
        let caps = RemoteCmd.CameraCapabilitiesResp(frontCamera: nil, backCamera: nil, currentCamera: .back,
                                                    currentLens: .wideAngle, currentZoom: 1, error: nil)
        XCTAssertNil((roundTrip(caps) as? RemoteCmd.CameraCapabilitiesResp)?.dualCamera)
        caps.dualCamera = DualCameraState(enabled: false)
        XCTAssertEqual((roundTrip(caps) as? RemoteCmd.CameraCapabilitiesResp)?.dualCamera,
                       DualCameraState(enabled: false))
        caps.dualCamera = DualCameraState(enabled: true)
        caps.inReplyTo = .setdualcamera
        let reply = roundTrip(caps) as? RemoteCmd.CameraCapabilitiesResp
        XCTAssertEqual(reply?.dualCamera, DualCameraState(enabled: true))
        XCTAssertEqual(reply?.inReplyTo, .setdualcamera)
    }

    func testEveryEnvelopeKindCarriesItsLane() {
        // A command, a response and a frame: the three envelope builders.
        let command = roundTrip(RemoteCmd.OnLane(lane: 1, message: RemoteCmd.TakePic(sender: nil, sendMediaToPeer: true)))
        XCTAssertEqual((command as? RemoteCmd.OnLane)?.lane, 1)
        XCTAssertTrue((command as? RemoteCmd.OnLane)?.message is RemoteCmd.TakePic)

        let response = roundTrip(RemoteCmd.OnLane(lane: 1, message: RemoteCmd.TakePicAck(sender: nil)))
        XCTAssertEqual((response as? RemoteCmd.OnLane)?.lane, 1)
        XCTAssertTrue((response as? RemoteCmd.OnLane)?.message is RemoteCmd.TakePicAck)

        let frame = RemoteCmd.SendFrame(data: Data([1, 2, 3]), sender: nil, fps: 30, camPosition: .front,
                                        camOrientation: .portrait)
        let framed = roundTrip(RemoteCmd.OnLane(lane: 1, message: frame))
        XCTAssertEqual((framed as? RemoteCmd.OnLane)?.lane, 1)
        XCTAssertEqual(((framed as? RemoteCmd.OnLane)?.message as? RemoteCmd.SendFrame)?.data, Data([1, 2, 3]))

        // Lane 0 is the plain message, and the lane does not leak past the
        // message it was set for.
        XCTAssertTrue(roundTrip(RemoteCmd.TakePic(sender: nil, sendMediaToPeer: true)) is RemoteCmd.TakePic)
    }
}

// MARK: - A two-lane phone and its director

/// The phone's rig, without cameras: it reports the switch, and turning it
/// on brings a second camera session up on lane 1 exactly as `CameraRig`
/// does (`DualCamera.joinFront`), with a fake camera behind it.
private final class FakeDualRig: LoopbackFakeCamera, @unchecked Sendable {
    var mux: LaneMux?
    let dualOn = Locked(false)
    let front = Locked<(session: SessionCoordinator, camera: LoopbackFakeCamera, lobby: FakeScannerLobby)?>(nil)
    private var frontTransport: (any MultipeerServiceProtocol)?

    override func gatherCurrentCameraCapabilities() async -> RemoteCmd.CameraCapabilitiesResp? {
        let capabilities = await super.gatherCurrentCameraCapabilities()
        capabilities?.dualCamera = DualCameraState(enabled: dualOn.value)
        return capabilities
    }

    override func setDualCamera(_ enabled: Bool) async throws {
        if enabled {
            guard front.value == nil, let transport = mux?.openLane(DualCamera.frontLane) else { return }
            let session = SessionCoordinator()
            let camera = LoopbackFakeCamera()
            camera.coordinator = session
            camera.photoBytes = Data([0xFF, 0xD8, 0xF2, 0x0F])
            let lobby = FakeScannerLobby()
            lobby.role = .camera
            await session.setAlertPresenter(FakeAlertPresenter())
            frontTransport = transport
            front.value = (session, camera, lobby)
            dualOn.value = true
            await session.joinAsCameraLane(transport: transport, lobby: lobby, ctrl: camera)
        } else {
            guard let front = front.value else { return }
            self.front.value = nil
            dualOn.value = false
            await front.session.leaveAsCameraLane()
            front.session.stop()
            mux?.closeLane(DualCamera.frontLane)
            frontTransport = nil
        }
    }
}

final class DualCameraLoopbackTests: XCTestCase {

    private var director: MulticamController!
    private var directorTransport: LoopbackMultipeerService!
    private var directorMux: LaneMux!
    private var directorDisplay: FakeMulticamDisplay!
    private var imports: Locked<[String]>!
    private var stills: Locked<[String]>!

    private var cameraCoordinator: SessionCoordinator!
    private var cameraTransport: LoopbackMultipeerService!
    private var cameraMux: LaneMux!
    private var rig: FakeDualRig!
    private var lobby: FakeScannerLobby!

    private var backPeer: MCPeerID { cameraTransport.localPeerID }
    private var frontPeer: MCPeerID { LanePeer.peer(cameraTransport.localPeerID, lane: DualCamera.frontLane) }

    override func setUp() async throws {
        try await super.setUp()
        for key in [TimerPreference.key, RigStandbyPreference.key, RigModePreference.key, SendMediaPreference.key] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        director = MulticamController()
        cameraCoordinator = SessionCoordinator()
        directorTransport = LoopbackMultipeerService(peerName: "DirectorDevice")
        cameraTransport = LoopbackMultipeerService(peerName: "Phone")
        directorTransport.remote = cameraTransport
        cameraTransport.remote = directorTransport

        // The production composition: the mux is the transport both roles hold.
        directorMux = LaneMux(directorTransport)
        cameraMux = LaneMux(cameraTransport)
        directorMux.delegate = director
        cameraMux.delegate = cameraCoordinator
        await cameraCoordinator.setMultipeerService(cameraMux)
        await cameraCoordinator.setAlertPresenter(FakeAlertPresenter())

        directorDisplay = FakeMulticamDisplay()
        await director.setDisplay(directorDisplay)
        imports = Locked<[String]>([])
        stills = Locked<[String]>([])
        let imports = imports!, stills = stills!
        await director.setVideoImporter { url, name, completion in
            imports.mutate { $0.append(name) }
            try? FileManager.default.removeItem(at: url)
            completion(.saved)
        }
        await director.setPhotoSaver { _, name, completion in
            stills.mutate { $0.append(name) }
            completion(true)
        }
        useScratchCaptureTally()
        await director.setCapsRetryDelay(60)
        await director.setReconnectRetryDelay(60)

        // The phone, as the scanner leaves it, in the camera role; then the
        // director takes over its side of the connection and handshakes.
        lobby = FakeScannerLobby()
        await cameraCoordinator.seed(state: .connected, lobby: WeakScannerLobby(lobby),
                                     peer: directorTransport.localPeerID)
        rig = FakeDualRig()
        rig.mux = cameraMux
        rig.coordinator = cameraCoordinator
        cameraCoordinator.tell(UICmd.BecomeCamera(sender: nil, ctrl: rig))
        await settle()
        await director.install(transport: directorMux, initialPeers: [backPeer])
        await settle()
    }

    override func tearDown() async throws {
        await settle()
        director.stop()
        cameraCoordinator.stop()
        rig.front.value?.session.stop()
        director = nil
        cameraCoordinator = nil
        rig = nil
        directorMux = nil
        cameraMux = nil
        directorTransport = nil
        cameraTransport = nil
        UserDefaults.standard.removeObject(forKey: SendMediaPreference.key)
        try await super.tearDown()
    }

    private func settle(hops: Int = 6) async {
        for _ in 0..<hops {
            await director.waitForIdle()
            await cameraCoordinator.waitForIdle()
            await rig?.front.value?.session.waitForIdle()
            await MainActor.run { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02)) }
        }
    }

    @discardableResult
    private func waitUntil(timeout: TimeInterval = 10, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if await condition() { return true }
            await settle(hops: 1)
        }
        return await condition()
    }

    private func lanes() async -> [MulticamLaneInfo] { await director.lanesForTesting() }

    /// The DUAL tile, and the wait for the phone's second camera to link.
    private func turnOnBothCameras() async {
        director.setDualCamera(true)
        let linked = await waitUntil {
            let front = await self.director.statusForTesting(self.frontPeer)
            let back = await self.director.rigSettingsSnapshotForTesting().dualCameraOn
            return front == .linked && back
        }
        XCTAssertTrue(linked, "the phone's second camera never linked")
        await settle()
    }

    // MARK: The switch

    func testTheTileIsOfferedOnlyWhenACameraReportsTheSwitch() async {
        let offered = await director.rigSettingsSnapshotForTesting()
        XCTAssertTrue(offered.dualCameraAvailable)
        XCTAssertFalse(offered.dualCameraOn)
        XCTAssertEqual(RigTray.items(mode: .photo, standbyAvailable: false,
                                     dualCameraAvailable: true).contains(.dualCamera), true)
        XCTAssertEqual(RigTray.items(mode: .photo, standbyAvailable: false).contains(.dualCamera), false)
    }

    func testTurningItOnAddsThePhonesSecondCameraToTheRig() async {
        let before = await director.cameraCountForTesting()
        XCTAssertEqual(before, 1)
        let wouldBe = await director.cameraCountWithBothCameras()
        XCTAssertEqual(wouldBe, 2, "what the tier cap is held against before the mode turns on")

        await turnOnBothCameras()

        let lanes = await lanes()
        XCTAssertEqual(lanes.map(\.peerID), [backPeer, frontPeer])
        XCTAssertEqual(lanes.last?.displayName, "Phone Front")
        // Read back from the camera, never from the tap.
        let snapshot = await director.rigSettingsSnapshotForTesting()
        XCTAssertTrue(snapshot.dualCameraOn)
        let pending = await director.pendingForTesting(backPeer, .setdualcamera)
        XCTAssertEqual(pending, 0)
        let count = await director.cameraCountWithBothCameras()
        XCTAssertEqual(count, 2, "a phone already shooting with both adds no more")
        // The scanner on the phone never heard of a second camera.
        XCTAssertEqual(lobby.returnsToLobby, 0)
        XCTAssertTrue(directorDisplay.transientErrors.isEmpty)
    }

    func testTurningItOffRemovesTheSecondCameraAndKeepsThePhone() async {
        await turnOnBothCameras()
        director.setDualCamera(false)
        await waitUntil { await self.director.cameraCountForTesting() == 1 }
        await settle()

        let lanes = await lanes()
        XCTAssertEqual(lanes.map(\.peerID), [backPeer])
        let status = await director.statusForTesting(backPeer)
        XCTAssertEqual(status, .linked)
        let snapshot = await director.rigSettingsSnapshotForTesting()
        XCTAssertFalse(snapshot.dualCameraOn)
        XCTAssertTrue(snapshot.dualCameraAvailable)
        let state = await cameraCoordinator.currentStateName()
        XCTAssertEqual(state, .camera)
    }

    func testACameraWithoutTheSwitchIsNeverAsked() async {
        // The front camera reports no switch of its own.
        await turnOnBothCameras()
        directorTransport.sentMessages.removeAll()
        director.setDualCamera(false)
        await waitUntil { await self.director.cameraCountForTesting() == 1 }
        let asked = directorTransport.sentMessages.compactMap { message -> UInt8? in
            if message is RemoteCmd.SetDualCamera { return 0 }
            if let onLane = message as? RemoteCmd.OnLane, onLane.message is RemoteCmd.SetDualCamera { return onLane.lane }
            return nil
        }
        XCTAssertEqual(asked, [0], "only the device's own lane has the switch")
    }

    // MARK: Shots

    func testAPhotoComesBackFromBothCamerasUnderTwoNames() async {
        await turnOnBothCameras()
        guard let front = rig.front.value else { return XCTFail("no front camera") }

        director.capturePhoto()
        await waitUntil { self.stills.value.count == 2 }
        await waitUntil { await self.director.captureStateForTesting() == nil }

        XCTAssertEqual(rig.takePictureCalls.count, 1)
        XCTAssertEqual(front.camera.takePictureCalls.count, 1)
        let names = stills.value.sorted()
        XCTAssertEqual(names.count, 2)
        XCTAssertEqual(Set(names).count, 2, "two files, never one overwriting the other: \(names)")
        XCTAssertTrue(names.contains { $0.hasPrefix("RS_\(CaptureFileName.component("Phone"))_") }, "\(names)")
        XCTAssertTrue(names.contains { $0.hasPrefix("RS_\(CaptureFileName.component("Phone Front"))_") }, "\(names)")
        let back = await director.captureOutcomeForTesting(backPeer)
        let frontOutcome = await director.captureOutcomeForTesting(frontPeer)
        XCTAssertEqual(back, .captured)
        XCTAssertEqual(frontOutcome, .captured)
        XCTAssertTrue(directorDisplay.transientErrors.isEmpty)
    }

    func testAVideoComesBackFromBothCamerasAsTwoFiles() async {
        SendMediaPreference.isEnabled = true
        await turnOnBothCameras()
        guard let front = rig.front.value else { return XCTFail("no front camera") }

        director.startRecording()
        await waitUntil {
            let back = await self.director.isRecordingForTesting(self.backPeer)
            let front = await self.director.isRecordingForTesting(self.frontPeer)
            return back && front
        }
        XCTAssertEqual(rig.startRecordingCalls, 1)
        XCTAssertEqual(front.camera.startRecordingCalls, 1)

        director.stopRecording()
        await waitUntil { self.imports.value.count == 2 }
        await waitUntil { await self.director.stoppingStateForTesting() == nil }

        // Both clips crossed the one connection; the front camera's travelled
        // under its lane and landed under its own name.
        let wireNames = cameraTransport.sentResources.value.map(\.name)
        XCTAssertEqual(wireNames.count, 2)
        XCTAssertEqual(wireNames.filter { LanePeer.splitResourceName($0).lane == 1 }.count, 1, "\(wireNames)")
        let names = imports.value.sorted()
        XCTAssertEqual(Set(names).count, 2, "\(names)")
        XCTAssertTrue(names.contains { $0.hasPrefix("RS_\(CaptureFileName.component("Phone"))_") }, "\(names)")
        XCTAssertTrue(names.contains { $0.hasPrefix("RS_\(CaptureFileName.component("Phone Front"))_") }, "\(names)")
        XCTAssertFalse(names.contains { $0.hasPrefix("lane") }, "the lane never reaches a file name: \(names)")

        await settle()
        let backState = await cameraCoordinator.currentStateName()
        let frontState = await front.session.currentStateName()
        XCTAssertEqual(backState, .camera)
        XCTAssertEqual(frontState, .camera)
        XCTAssertTrue(directorDisplay.transientErrors.isEmpty)
    }

    // MARK: The connection

    func testBothCamerasDropAndComeBackWithTheConnection() async {
        await turnOnBothCameras()

        // The connection drops: both of the phone's cameras degrade together.
        directorMux.peerDidDisconnect(backPeer)
        cameraMux.peerDidDisconnect(directorTransport.localPeerID)
        await settle()
        let droppedBack = await director.statusForTesting(backPeer)
        let droppedFront = await director.statusForTesting(frontPeer)
        XCTAssertEqual(droppedBack, .reconnecting)
        XCTAssertEqual(droppedFront, .reconnecting)

        // It comes back: the device reconnects, the director greets it, and
        // the second camera announces itself again on its own.
        cameraMux.peerDidConnect(directorTransport.localPeerID)
        directorMux.peerDidConnect(backPeer)
        let relinked = await waitUntil {
            let back = await self.director.statusForTesting(self.backPeer)
            let front = await self.director.statusForTesting(self.frontPeer)
            return back == .linked && front == .linked
        }
        XCTAssertTrue(relinked)
        let count = await director.cameraCountForTesting()
        XCTAssertEqual(count, 2, "the same two cameras, not a third")
    }

    /// Leaving the director screen and opening it again builds a new
    /// director on the connection that is already up. The phone's second
    /// camera has to introduce itself to that one too.
    func testANewDirectorOnTheSameConnectionFindsBothCameras() async {
        await turnOnBothCameras()
        director.stop()
        director = MulticamController()
        directorMux.delegate = director
        await director.setDisplay(directorDisplay)
        await director.setCapsRetryDelay(60)
        await director.setReconnectRetryDelay(60)
        await director.install(transport: directorMux, initialPeers: [backPeer])

        let both = await waitUntil {
            let back = await self.director.statusForTesting(self.backPeer)
            let front = await self.director.statusForTesting(self.frontPeer)
            return back == .linked && front == .linked
        }
        XCTAssertTrue(both)
        let snapshot = await director.rigSettingsSnapshotForTesting()
        XCTAssertTrue(snapshot.dualCameraOn)
    }

    func testRemovingThePhoneRemovesBothOfItsCameras() async {
        await turnOnBothCameras()
        director.disconnectCamera(backPeer)
        await waitUntil { await self.director.cameraCountForTesting() == 0 }
        let count = await director.cameraCountForTesting()
        XCTAssertEqual(count, 0, "a second camera cannot outlive its phone in the rig")
    }

    func testRemovingTheSecondCameraLeavesThePhone() async {
        await turnOnBothCameras()
        director.disconnectCamera(frontPeer)
        await waitUntil { await self.director.cameraCountForTesting() == 1 }
        let lanes = await lanes()
        XCTAssertEqual(lanes.map(\.peerID), [backPeer])
        // The phone's second camera was told goodbye and left the camera role.
        await waitUntil { self.rig.front.value?.lobby.returnsToLobby == 1 }
        XCTAssertEqual(rig.front.value?.lobby.returnsToLobby, 1)
    }
}
