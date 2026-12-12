//
//  DualCameraHardwareTests.swift
//  RemoteShutterTests
//
//  Both cameras of a real phone at once, through the real rig: the part no
//  fake can stand in for. Skips where the hardware cannot run two cameras
//  together (a Mac, the simulator, CI). Run on a phone:
//    xcodebuild test -workspace RemoteShutter.xcworkspace -scheme RemoteCam \
//      -destination 'id=<device UDID>' \
//      -only-testing:RemoteShutterTests/DualCameraHardwareTests
//

import XCTest
import AVFoundation
import ImageIO

@testable import RemoteShutter

final class DualCameraHardwareTests: XCTestCase {

    private var rig: CameraRig!

    override func setUp() async throws {
        try await super.setUp()
        if ProcessInfo.processInfo.environment["CI"] != nil {
            throw XCTSkip("headless CI: no camera, and a TCC prompt could never be answered")
        }
        guard DualCameraSession.isSupported else {
            throw XCTSkip("this hardware cannot run two cameras at once")
        }
        var status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            status = await AVCaptureDevice.requestAccess(for: .video) ? .authorized : .denied
        }
        guard status == .authorized else { throw XCTSkip("no camera permission in this environment") }
    }

    override func tearDown() async throws {
        rig?.stopSession()
        rig = nil
        try await super.tearDown()
    }

    /// The rig as the camera screen starts it, on a connection that can
    /// carry a second lane (nobody is on the other end: this is about
    /// capture, and `DualCameraLoopbackTests` covers the session).
    @MainActor
    private func startRig() async throws {
        let session = SessionCoordinator()
        await session.setMultipeerService(LaneMux(LoopbackMultipeerService(peerName: "Probe")))
        rig = CameraRig(session: session, frameSender: FrameSender())
        rig.startCameraOnce()
        let deadline = Date().addingTimeInterval(10)
        while rig.cameraViewModel.isBusy && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        try XCTSkipIf(rig.cameraViewModel.previewSession == nil, "no camera on this machine")
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    private static func dimensions(_ data: Data) -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return "?" }
        return "\(props[kCGImagePropertyPixelWidth] ?? "?")x\(props[kCGImagePropertyPixelHeight] ?? "?")"
    }

    private static func videoTrack(at url: URL) async throws -> (frames: Int, seconds: Double, size: CGSize) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first, "movie has no video track")
        let seconds = try await track.load(.timeRange).duration.seconds
        let size = try await track.load(.naturalSize)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? NSError(domain: "dual-probe", code: 1) }
        var frames = 0
        while output.copyNextSampleBuffer() != nil { frames += 1 }
        return (frames, seconds, size)
    }

    /// The whole promise on real hardware: both cameras deliver frames at
    /// once, each takes its own still, each writes its own movie, and going
    /// back to one camera brings the ordinary camera back.
    func testBothCamerasPreviewShootAndRecordTwoFiles() async throws {
        try await startRig()
        let offered = await rig.gatherCurrentCameraCapabilities()?.dualCamera
        XCTAssertEqual(offered, DualCameraState(enabled: false), "a capable phone reports the switch, off")

        // On: the rig hands over to the back camera, and both deliver frames.
        let switchedAt = Date().timeIntervalSinceReferenceDate
        try await rig.setDualCamera(true)
        let dual = try XCTUnwrap(rig.dualCamera.value)
        XCTAssertTrue(rig.activeControl === dual.back)
        let lanes = [("back", dual.back), ("front", dual.front)]
        for (name, lane) in lanes {
            let flowing = await waitUntil(10) { lane.streamingCoordinator.lastVideoFrameAt > switchedAt }
            XCTAssertTrue(flowing, "\(name) camera delivered no frame within 10s")
            let caps = await lane.gatherCurrentCameraCapabilities()
            XCTAssertNotNil(caps, "\(name) camera reports no state")
            XCTAssertEqual(caps?.currentVideoResolution, DualCameraSession.resolution)
            print("📸 dual \(name): zoom \(String(describing: caps?.currentZoom)) torch=\(String(describing: caps?.torchOn))")
        }
        let reported = await dual.back.gatherCurrentCameraCapabilities()?.dualCamera
        XCTAssertEqual(reported, DualCameraState(enabled: true))
        let frontSwitch = await dual.front.gatherCurrentCameraCapabilities()?.dualCamera
        XCTAssertNil(frontSwitch, "the switch lives on the device's own lane")

        // A still from each, at the same moment.
        let stills = Locked<[String: Data]>([:])
        let stillErrors = Locked<[String]>([])
        for (name, lane) in lanes {
            lane.source.onPicture = { data, error in
                if let data { stills.mutate { $0[name] = data } }
                if let error { stillErrors.mutate { $0.append("\(name): \(error.localizedDescription)") } }
            }
            lane.takePicture(false)
        }
        let shot = await waitUntil(20) { stills.value.count + stillErrors.value.count == 2 }
        XCTAssertTrue(shot, "stills never came back")
        XCTAssertEqual(stillErrors.value, [])
        for (name, data) in stills.value { print("📸 dual still \(name): \(Self.dimensions(data)), \(data.count) bytes") }
        XCTAssertEqual(Set(stills.value.keys), ["back", "front"])

        // A movie from each, rolling together.
        let finished = Locked<Set<String>>([])
        let failures = Locked<[String]>([])
        let urls = Locked<[String: URL]>([:])
        for (index, (name, lane)) in lanes.enumerated() {
            // A synced take is COPIED into Photos, so the file stays readable here.
            lane.setVideoSyncMetadata(CaptureSyncMetadata(
                sessionID: "dual-probe", captureID: UUID().uuidString, cameraIndex: index + 1,
                anchorMillis: 0, clockOffsetMillis: 0, roundTripMillis: 0,
                fileName: CaptureFileName.make(cameraName: "dual probe \(name)", firedAt: Date()),
                firedAtUnixMillis: UInt64(Date().timeIntervalSince1970 * 1000)))
            lane.pipeline.sendMessage = { message in
                if message is RemoteCmd.StopRecordingVideoResp { finished.mutate { _ = $0.insert(name) } }
                if let send = message as? UICmd.SendVideoResource { urls.mutate { $0[name] = send.videoURL } }
                if let terminated = message as? UICmd.RecordingTerminated {
                    failures.mutate { $0.append("\(name): \(terminated.error.localizedDescription)") }
                    finished.mutate { _ = $0.insert(name) }
                }
            }
            lane.startRecordingVideo()
        }
        let rolling = await waitUntil(10) { dual.back.isRecording && dual.front.isRecording }
        XCTAssertTrue(rolling, "both cameras never started recording (back=\(dual.back.isRecording) front=\(dual.front.isRecording)) \(failures.value)")
        XCTAssertTrue(rig.isRecording)
        try await Task.sleep(nanoseconds: 4_000_000_000)
        // The preview keeps flowing from both while both record.
        let midTake = Date().timeIntervalSinceReferenceDate
        for (name, lane) in lanes {
            let flowing = await waitUntil(3) { lane.streamingCoordinator.lastVideoFrameAt > midTake }
            XCTAssertTrue(flowing, "\(name) preview stalled while recording")
        }
        for (_, lane) in lanes { lane.stopRecordingVideo(false, clockOffsetMillis: 0) }
        let done = await waitUntil(30) { finished.value.count == 2 }
        XCTAssertTrue(done, "takes never finalized: \(finished.value)")
        XCTAssertEqual(failures.value, [])

        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
        for (name, _) in lanes {
            let url = urls.value[name] ?? temp.appendingPathComponent("remoteshutter_video_\(name).mov")
            guard FileManager.default.fileExists(atPath: url.path) else {
                XCTFail("\(name) camera left no movie at \(url.lastPathComponent)")
                continue
            }
            let track = try await Self.videoTrack(at: url)
            let fps = track.seconds > 0 ? Double(track.frames) / track.seconds : 0
            print("📸 dual movie \(name): \(Int(track.size.width))x\(Int(track.size.height)) \(track.frames) frames / \(String(format: "%.2f", track.seconds))s = \(String(format: "%.1f", fps)) fps")
            XCTAssertGreaterThan(track.seconds, 3, "\(name) movie is too short")
            XCTAssertGreaterThan(fps, 27, "\(name) movie dropped frames")
        }

        // Off: one camera again, delivering frames, switch reported off.
        let backAt = Date().timeIntervalSinceReferenceDate
        try await rig.setDualCamera(false)
        XCTAssertNil(rig.dualCamera.value)
        XCTAssertTrue(rig.activeControl === rig)
        let resumed = await waitUntil(10) { self.rig.streamingCoordinator.lastVideoFrameAt > backAt }
        XCTAssertTrue(resumed, "the single camera never came back")
        let after = await rig.gatherCurrentCameraCapabilities()?.dualCamera
        XCTAssertEqual(after, DualCameraState(enabled: false))

        // And on again: the hand-over works more than once.
        let againAt = Date().timeIntervalSinceReferenceDate
        try await rig.setDualCamera(true)
        let again = try XCTUnwrap(rig.dualCamera.value)
        let both = await waitUntil(10) {
            again.back.streamingCoordinator.lastVideoFrameAt > againAt
                && again.front.streamingCoordinator.lastVideoFrameAt > againAt
        }
        XCTAssertTrue(both, "both cameras did not come back the second time")
    }
}
