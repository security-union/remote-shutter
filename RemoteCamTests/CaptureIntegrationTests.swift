//
//  CaptureIntegrationTests.swift
//  RemoteShutterTests
//
//  Drives the REAL camera stack — CameraRig, watchdog included — against the
//  machine's physical cameras. The product invariant under test is not
//  "every device delivers frames" (a Mac always has junk virtual cameras and
//  suspended built-ins that enumerate but never deliver); it is:
//
//      frames are flowing within a bounded time after every action,
//      no matter which device was picked — via fallback if necessary.
//
//  Skips itself where no camera exists (iOS simulator, CI). Run for real:
//    xcodebuild test -workspace RemoteShutter.xcworkspace -scheme RemoteCam \
//      -destination 'platform=macOS,variant=Mac Catalyst' \
//      -only-testing:RemoteShutterTests/CaptureIntegrationTests
//

import XCTest
import AVFoundation
import ImageIO

@testable import RemoteShutter

final class CaptureIntegrationTests: XCTestCase {

    /// Worst case: junk initial device (5s watchdog) + fallback attach
    /// (Continuity Camera needs ~3s wireless attach).
    private static let framesDeadline: TimeInterval = 15

    private var rig: CameraRig!
    private let interruptions = Locked<[String]>([])
    private var interruptionObserver: NSObjectProtocol?
    private let recordingFailure = Locked<String?>(nil)
    private struct ProbeFailure: Error, CustomStringConvertible { let description: String }
    #if targetEnvironment(macCatalyst)
    private var savedPreferredCamera: AVCaptureDevice?
    #endif

    override func setUp() async throws {
        try await super.setUp()
        try Self.skipIfHeadless()
        #if targetEnvironment(macCatalyst)
        if #available(macCatalyst 17.0, *) {
            // selectCameraDevice writes the SYSTEM-WIDE preference (Apple's
            // manual mode) — save it so tests don't repoint FaceTime et al.
            savedPreferredCamera = AVCaptureDevice.userPreferredCamera
        }
        #endif
    }

    override func tearDown() async throws {
        rig?.stopSession()
        rig = nil
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        await MainActor.run { UIApplication.shared.isIdleTimerDisabled = false }
        #if targetEnvironment(macCatalyst)
        if #available(macCatalyst 17.0, *) {
            AVCaptureDevice.userPreferredCamera = savedPreferredCamera
        }
        #endif
        try await super.tearDown()
    }

    /// Skips the whole suite before ANY AVFoundation call on machines that
    /// cannot answer a TCC prompt. `requestAccess(for: .video)` on a fresh
    /// headless runner posts a prompt no one can click — the await never
    /// resumes and the CI job hangs forever (run 29173204289). The skip must
    /// therefore happen up front, not after probing the camera.
    /// GitHub Actions sets `CI=true`; ios-ci.yml forwards it to the test
    /// process as `TEST_RUNNER_CI` (xcodebuild strips the prefix). Local
    /// interactive runs keep the real TCC prompt.
    private static func skipIfHeadless() throws {
        if ProcessInfo.processInfo.environment["CI"] != nil {
            throw XCTSkip("headless CI — no camera, and a TCC prompt could never be answered")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("iOS simulator has no cameras")
        #endif
    }

    /// Timestamp source the rig's own watchdog uses.
    private var lastFrameAt: TimeInterval {
        rig.streamingCoordinator.lastVideoFrameAt
    }

    /// Waits until a frame newer than `since` arrives. Suspends (never
    /// spins): the rig's completion and fallback paths hop through the main
    /// queue, which cannot drain while a main-actor test is busy-waiting.
    private func waitForFrames(since: TimeInterval,
                               timeout: TimeInterval = CaptureIntegrationTests.framesDeadline) async -> TimeInterval? {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if lastFrameAt > since { return Date().timeIntervalSince(start) }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    /// Builds the real rig and starts the camera as the camera screen does,
    /// or skips (simulator/CI have no cameras; TCC denied means this
    /// environment can't run it).
    @MainActor
    private func startRealRig() async throws {
        var status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            status = await AVCaptureDevice.requestAccess(for: .video) ? .authorized : .denied
        }
        guard status == .authorized else {
            throw XCTSkip("no camera permission in this environment")
        }

        // A test that must observe the session before it starts builds the rig itself.
        if rig == nil {
            rig = CameraRig(session: SessionCoordinator(), frameSender: FrameSender())
        }
        rig.startCameraOnce()

        // Wait for the engine to finish configuration (isBusy clears via a
        // main-queue hop — suspend, don't spin, or it can never land).
        let deadline = Date().addingTimeInterval(10)
        while rig.cameraViewModel.isBusy && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard rig.cameraViewModel.previewSession != nil else {
            throw XCTSkip("no camera on this machine (simulator/CI)")
        }
        let initial = await rig.currentCameraDevice()
        var preferred = "n/a"
        #if targetEnvironment(macCatalyst)
        if #available(macCatalyst 17.0, *) {
            preferred = AVCaptureDevice.systemPreferredCamera?.localizedName ?? "nil"
        }
        #endif
        print("📸 startup: initial=\(initial?.localizedName ?? "none") systemPreferred=\(preferred)")
    }

    /// Session-state dump for failures — the difference between "device never
    /// delivered" and "session isn't even running" is the whole diagnosis.
    private func diagnostics() async -> String {
        let session = rig.engine.captureSession
        let device = await rig.currentCameraDevice()
        return "isRunning=\(session.isRunning) interrupted=\(session.isInterrupted) "
            + "inputs=\(session.inputs.count) outputs=\(session.outputs.count) "
            + "active=\(device?.localizedName ?? "none") suspended=\(device?.isSuspended ?? false) "
            + "lastFrameAt=\(lastFrameAt)"
    }

    /// The exposure hardware probe (Docs/pro-controls.md): what this camera
    /// advertises, and that Manual / Auto-with-bias actually land on the
    /// device and are reported back. Prints the block so a run on a real
    /// iPhone answers the range and lens-hop questions a code read cannot.
    func testExposureProbeAppliesAndReportsTruth() async throws {
        let t0 = Date()
        try await startRealRig()
        print("🌗 probe: rig up in \(Int(Date().timeIntervalSince(t0)))s")
        guard await waitForFrames(since: 0) != nil else {
            throw XCTSkip("camera delivers no frames here — \(await diagnostics())")
        }
        print("🌗 probe: frames in \(Int(Date().timeIntervalSince(t0)))s")
        // Every Apple support query, raw, so a run on new hardware is a
        // complete record even when the block below is absent.
        if let av = rig.engine.currentDevice() {
            print("🌗 probe: raw \(av.localizedName) custom=\(av.isExposureModeSupported(.custom)) "
                  + "continuous=\(av.isExposureModeSupported(.continuousAutoExposure)) "
                  + "autoExpose=\(av.isExposureModeSupported(.autoExpose)) locked=\(av.isExposureModeSupported(.locked)) "
                  + "current=\(av.exposureMode.rawValue) poi=\(av.isExposurePointOfInterestSupported) "
                  + "bias=\(av.minExposureTargetBias)…\(av.maxExposureTargetBias) type=\(av.deviceType.rawValue)")
        }
        guard let before = await rig.gatherCurrentCameraCapabilities()?.exposure else {
            throw XCTSkip("this camera offers neither EV bias nor manual exposure")
        }
        let device = await rig.currentCameraDevice()
        print("🌗 probe: \(device?.localizedName ?? "?") \(before)")

        if before.maxBias > before.minBias {
            let t1 = Date()
            try await rig.setExposure(.auto(bias: 1))
            print("🌗 probe: setExposure(bias 1) returned in \(Int(Date().timeIntervalSince(t1) * 1000))ms")
            // The bias lands asynchronously (AVFoundation's completion handler
            // reports when); poll a little before judging it.
            var biased = await rig.gatherCurrentCameraCapabilities()?.exposure
            for _ in 0..<40 where (biased?.bias ?? 0) < 0.99 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                biased = await rig.gatherCurrentCameraCapabilities()?.exposure
            }
            print("🌗 probe: bias reads \(biased?.bias ?? -99) after \(Int(Date().timeIntervalSince(t1) * 1000))ms")
            XCTAssertEqual(biased?.mode, .auto)
            XCTAssertEqual(biased?.bias ?? 0, 1, accuracy: 0.01, "the bias must land on the device")
        }

        guard before.supportsManual else {
            try await rig.setExposure(.auto(bias: 0))
            throw XCTSkip("no manual exposure on \(device?.localizedName ?? "this camera") — bias verified")
        }
        let logicalBefore = device?.uniqueID
        try await rig.setExposure(.manual(durationSeconds: 1.0 / 250, iso: min(400, before.maxISO)))
        let manualFrames = await waitForFrames(since: lastFrameAt)
        XCTAssertNotNil(manualFrames, "frames must keep flowing in manual")
        let manual = await rig.gatherCurrentCameraCapabilities()
        XCTAssertEqual(manual?.exposure?.mode, .manual)
        XCTAssertEqual(manual?.exposure?.durationSeconds ?? 0, 1.0 / 250, accuracy: 1.0 / 2000)
        // Within 1%: the iPhone 18 Pro lands 400 as 398.77 (its gain steps).
        XCTAssertEqual(manual?.exposure?.iso ?? 0, min(400, before.maxISO), accuracy: min(400, before.maxISO) / 100)
        XCTAssertEqual(manual?.activeDeviceID, logicalBefore, "a lens hop never leaks into the logical device")
        print("🌗 probe: manual landed — \(manual?.exposure.map { "\($0)" } ?? "nil") active=\(manual?.activeDeviceID ?? "?")")

        // A focus tap must not throw the manual setting away.
        try await rig.focusAtPoint(x: 0.5, y: 0.5)
        let afterFocus = await rig.gatherCurrentCameraCapabilities()?.exposure?.mode
        XCTAssertEqual(afterFocus, .manual)

        try await rig.setExposure(.auto(bias: 0))
        let autoFrames = await waitForFrames(since: lastFrameAt)
        XCTAssertNotNil(autoFrames, "frames must keep flowing after auto")
        let auto = await rig.gatherCurrentCameraCapabilities()
        XCTAssertEqual(auto?.exposure?.mode, .auto)
        XCTAssertEqual(auto?.activeDeviceID, logicalBefore, "auto returns to the chosen device")
    }

    func testCameraStartsAndFramesFlowWithinDeadline() async throws {
        try await startRealRig()

        guard let latency = await waitForFrames(since: 0) else {
            return XCTFail("no frames within \(Self.framesDeadline)s — \(await diagnostics())")
        }
        let device = await rig.currentCameraDevice()
        print("📸 startup: frames from \(device?.localizedName ?? "?") in \(Int(latency * 1000))ms")
    }

    /// Selecting ANY healthy-looking device must end with frames flowing —
    /// from that device, or from the watchdog's fallback if it turned out to
    /// be a zero-frame source (suspended, sandboxed-out virtual camera).
    func testEverySelectionEndsWithFramesFlowing() async throws {
        try await startRealRig()
        guard await waitForFrames(since: 0) != nil else {
            return XCTFail("startup never delivered frames — \(await diagnostics())")
        }

        let candidates = await rig.availableCameraDevices().filter { !$0.isSuspended }
        print("📸 candidates: \(candidates.map(\.localizedName))")

        for device in candidates {
            let mark = Date().timeIntervalSinceReferenceDate
            _ = try? await rig.selectCameraDevice(uniqueID: device.uniqueID)

            guard let latency = await waitForFrames(since: mark) else {
                let active = await rig.currentCameraDevice()
                return XCTFail("selected \(device.localizedName): no frames within \(Self.framesDeadline)s (active: \(active?.localizedName ?? "none"))")
            }
            let active = await rig.currentCameraDevice()
            let outcome = active?.uniqueID == device.uniqueID
                ? "delivers" : "fell back to \(active?.localizedName ?? "?")"
            print("📸 \(device.localizedName): \(outcome), frames in \(Int(latency * 1000))ms")
        }
    }

    // MARK: - Recording

    /// Counts audio sample buffers straight off the capture stack.
    private final class AudioProbe: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        let samples = Locked(0)
        func captureOutput(_ output: AVCaptureOutput,
                           didOutput sampleBuffer: CMSampleBuffer,
                           from connection: AVCaptureConnection) {
            samples.mutate { $0 += 1 }
        }
    }

    /// A missing mic TCC grant produces "no audio samples" for a reason that has
    /// nothing to do with the recording bug. Skip loudly rather than fail, so a
    /// permission problem can never be mistaken for the capture problem.
    private static func skipUnlessMicAuthorized() async throws {
        var status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            status = await AVCaptureDevice.requestAccess(for: .audio) ? .authorized : .denied
        }
        guard status == .authorized else {
            throw XCTSkip("""
                no microphone permission for the test host (status \(status.rawValue)) — grant it \
                under System Settings > Privacy & Security > Microphone. Until then this run says \
                nothing about recording.
                """)
        }
    }

    /// `configureAudioForRecording` is the value `RecordingPipeline` trusts to decide
    /// whether a recording can proceed. If it reports success without actually
    /// attaching audio, the pipeline arms a recording that can never start: no audio
    /// sample ⇒ `readyToRecordAudio` never flips ⇒ `isRecording` never flips ⇒ stop
    /// silently no-ops and both devices hang. So its verdict must match reality.
    func testAudioConfigurationVerdictMatchesReality() async throws {
        try await startRealRig()
        try await Self.skipUnlessMicAuthorized()
        guard await waitForFrames(since: 0) != nil else {
            return XCTFail("startup never delivered frames — \(await diagnostics())")
        }

        print("🎙 default audio device: \(AVCaptureDevice.default(for: .audio)?.localizedName ?? "NONE")")

        let verdict = rig.engine.configureAudioForRecording(delegate: AudioProbe())

        let session = rig.engine.captureSession
        let input = session.inputs
            .compactMap { $0 as? AVCaptureDeviceInput }
            .first { $0.device.hasMediaType(.audio) }
        let output = session.outputs.first { $0 is AVCaptureAudioDataOutput }

        print("""
            🎙 verdict=\(verdict) \
            input=\(input?.device.localizedName ?? "NOT ATTACHED") \
            output=\(output == nil ? "NOT ATTACHED" : "attached") \
            connection=\(rig.engine.audioConnection == nil ? "nil" : "live")
            """)

        XCTAssertEqual(verdict, input != nil && output != nil, """
            configureAudioForRecording returned \(verdict) but audio input attached=\(input != nil), \
            output attached=\(output != nil). A false success is what strands the recording.
            """)
    }

    /// Attaching audio isn't enough: the pipeline only becomes ready on a real audio
    /// sample buffer (RecordingPipeline `readyToRecordAudio`). If the device attaches
    /// but never delivers, the symptom is identical to a failed attach.
    func testAudioSamplesActuallyArrive() async throws {
        try await startRealRig()
        try await Self.skipUnlessMicAuthorized()
        guard await waitForFrames(since: 0) != nil else {
            return XCTFail("startup never delivered frames — \(await diagnostics())")
        }

        let probe = AudioProbe()
        guard rig.engine.configureAudioForRecording(delegate: probe) else {
            throw XCTSkip("audio could not be configured at all — testAudioConfigurationVerdictMatchesReality has the detail")
        }

        let deadline = Date().addingTimeInterval(5)
        while probe.samples.value == 0 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        print("🎙 audio sample buffers in 5s: \(probe.samples.value)")
        XCTAssertGreaterThan(probe.samples.value, 0, """
            no audio sample buffers within 5s. readyToRecordAudio can therefore never flip, so \
            recording never starts and stopRecording silently does nothing — the hang.
            """)
    }

    private func scratchWriter() throws -> AVAssetWriter {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("probe-\(UUID().uuidString).mov")
        return try AVAssetWriter(outputURL: url, fileType: .mov)
    }

    /// Pinpoints WHICH asset-writer input can't be configured on this machine.
    /// `setupAssetWriterVideoInput` and `setupAssetWriterAudioInput` both return false
    /// silently when `canApply`/`canAdd` rejects their settings, and a false from
    /// either leaves its ready flag off forever — which is precisely what strands the
    /// recording and hangs both devices.
    func testAssetWriterInputsConfigureOnThisHardware() async throws {
        try await startRealRig()
        try await Self.skipUnlessMicAuthorized()
        guard await waitForFrames(since: 0) != nil else {
            return XCTFail("startup never delivered frames — \(await diagnostics())")
        }
        // The real AVFoundation device, not the app's descriptor — we need its format.
        guard let device = rig.engine.captureSession.inputs
            .compactMap({ $0 as? AVCaptureDeviceInput })
            .first(where: { $0.device.hasMediaType(.video) })?.device else {
            return XCTFail("no video device input on the session — \(await diagnostics())")
        }
        print("🎬 video device: \(device.localizedName)")

        // What the capture stack recommends, and whether forcing HEVC onto it survives.
        let recommended = rig.engine.videoDataOutput.recommendedVideoSettingsForAssetWriter(writingTo: .mov)
        print("🎬 recommended video settings: \(recommended.map { String(describing: $0) } ?? "NIL")")

        var withHEVC = recommended
        withHEVC?[AVVideoCodecKey] = AVVideoCodecType.hevc
        var withH264 = recommended
        withH264?[AVVideoCodecKey] = AVVideoCodecType.h264

        let probe = try scratchWriter()
        print("""
            🎬 canApply: recommended=\(probe.canApply(outputSettings: recommended, forMediaType: .video)) \
            +hevc=\(probe.canApply(outputSettings: withHEVC, forMediaType: .video)) \
            +h264=\(probe.canApply(outputSettings: withH264, forMediaType: .video))
            """)

        // Is HEVC itself unsupported here, or only HEVC *merged into* the recommended
        // settings (whose compression properties are keyed to the recommended codec)?
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let bareHEVC: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(dims.width),
            AVVideoHeightKey: Int(dims.height)
        ]
        let recommendedForHEVC = rig.engine.videoDataOutput
            .recommendedVideoSettings(forVideoCodecType: .hevc, assetWriterOutputFileType: .mov)
        print("""
            🎬 canApply: bare-hevc=\(probe.canApply(outputSettings: bareHEVC, forMediaType: .video)) \
            hevc-recommended=\(recommendedForHEVC.map { probe.canApply(outputSettings: $0, forMediaType: .video) }.map(String.init) ?? "NIL-SETTINGS")
            """)
        print("🎬 recommendedVideoSettings(forVideoCodecType: .hevc) = \(recommendedForHEVC.map { String(describing: $0) } ?? "NIL")")

        // The real code path, with this machine's real format description.
        let videoOK = rig.pipeline.setupAssetWriterVideoInput(device.activeFormat.formatDescription,
                                                              assetWriter: try scratchWriter())
        print("🎬 setupAssetWriterVideoInput → \(videoOK)")

        var audioOK: Bool?
        if let audioFormat = AVCaptureDevice.default(for: .audio)?.activeFormat.formatDescription {
            audioOK = rig.pipeline.setupAssetWriterAudioInput(audioFormat, assetWriter: try scratchWriter())
            print("🎙 setupAssetWriterAudioInput → \(audioOK!)")
        }

        XCTAssertTrue(videoOK, """
            the VIDEO asset-writer input could not be configured on this hardware, so \
            readyToRecordVideo can never flip and recording can never start.
            """)
        XCTAssertNotEqual(audioOK, false, """
            the AUDIO asset-writer input could not be configured on this hardware, so \
            readyToRecordAudio can never flip and recording can never start.
            """)
    }

    /// The product invariant, end to end on real hardware: a recording starts, and
    /// stopping it resolves the protocol with a StopRecordingVideoResp — the message
    /// the monitor blocks on in `.monitorWaitingForVideo`.
    func testRecordingStartsAndStopEmitsAResponse() async throws {
        try await startRealRig()
        try await Self.skipUnlessMicAuthorized()
        guard await waitForFrames(since: 0) != nil else {
            return XCTFail("startup never delivered frames — \(await diagnostics())")
        }

        // Intercept the pipeline's outbound messages: this is exactly what the
        // session coordinator (and so the monitor) waits for.
        let responded = expectation(description: "StopRecordingVideoResp")
        responded.assertForOverFulfill = false
        var startAcked = false
        rig.pipeline.sendMessage = { msg in
            if msg is RemoteCmd.StartRecordingVideoAck { startAcked = true }
            if msg is RemoteCmd.StopRecordingVideoResp { responded.fulfill() }
        }

        rig.startRecordingVideo()

        let deadline = Date().addingTimeInterval(10)
        while !rig.isRecording && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let diag = await diagnostics()
        XCTAssertTrue(rig.isRecording, """
            recording never started within 10s (startAcked=\(startAcked)). \(diag)
            """)

        try? await Task.sleep(nanoseconds: 1_000_000_000)  // ~1s of footage

        // false = don't ship the movie to a peer; the pipeline then answers directly
        // instead of going through a resource transfer that needs a live peer.
        rig.stopRecordingVideo(false)

        await fulfillment(of: [responded], timeout: 15)
    }

    func testToggleKeepsFramesFlowing() async throws {
        try await startRealRig()
        guard await waitForFrames(since: 0) != nil else {
            return XCTFail("startup never delivered frames — \(await diagnostics())")
        }

        let healthy = await rig.availableCameraDevices().filter { !$0.isSuspended }
        guard healthy.count > 1 else {
            throw XCTSkip("only one healthy camera — nothing to toggle between")
        }

        let before = await rig.currentCameraDevice()
        let mark = Date().timeIntervalSinceReferenceDate
        _ = try? await rig.toggleCamera()

        guard let latency = await waitForFrames(since: mark) else {
            return XCTFail("no frames within \(Self.framesDeadline)s after toggle")
        }
        let after = await rig.currentCameraDevice()
        XCTAssertFalse(after?.isSuspended ?? true, "toggle must never land on a suspended device")
        print("📸 toggle \(before?.localizedName ?? "?") → \(after?.localizedName ?? "?"): frames in \(Int(latency * 1000))ms")
    }

    // MARK: - Photo quality (full-sensor stills)

    /// Captures one still through the engine and hands back its bytes.
    /// Rewires `onPicture` away from the session — fine, the rig is torn
    /// down after every test.
    private func captureStill(timeout: TimeInterval = 30) async throws -> Data {
        let photoDelivered = expectation(description: "photo delivered")
        let delivered = Locked<(Data?, Error?)>((nil, nil))
        rig.engine.onPicture = { data, error in
            delivered.value = (data, error)
            photoDelivered.fulfill()
        }
        rig.engine.takePicture(false)
        await fulfillment(of: [photoDelivered], timeout: timeout)
        let (data, error) = delivered.value
        if let data { return data }
        throw error ?? NSError(domain: "no photo delivered", code: 0, userInfo: nil)
    }

    private func stillDimensions(_ data: Data) throws -> (width: Int, height: Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (try XCTUnwrap(properties[kCGImagePropertyPixelWidth] as? Int),
                try XCTUnwrap(properties[kCGImagePropertyPixelHeight] as? Int))
    }

    /// THE invariant this branch exists for: in photo mode a still is the
    /// active format's full photo resolution — never a frame lifted from a
    /// video format. Native-ratio shot must match the format's photo ceiling
    /// exactly; any other ratio must be a crop of that full capture
    /// (`cropRect` is the oracle — it is what the engine applies).
    func testPhotoModeStillIsTheFormatsFullPhotoResolution() async throws {
        try await startRealRig()
        guard await waitForFrames(since: 0) != nil else {
            throw XCTSkip("camera delivers no frames here — \(await diagnostics())")
        }
        guard #available(macCatalyst 16.0, iOS 16.0, *) else {
            throw XCTSkip("maxPhotoDimensions needs OS 16")
        }
        let device = try XCTUnwrap(rig.engine.currentDevice())
        let ceiling = try XCTUnwrap(device.activeFormat.supportedMaxPhotoDimensions
            .max { Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height) })
        let ceilingW = Int(ceiling.width), ceilingH = Int(ceiling.height)
        print("📸 fullres: \(device.localizedName) photo ceiling \(ceilingW)x\(ceilingH) "
              + "format \(device.activeFormat.formatDescription)")

        // Shoot at the sensor's own ratio first: no crop may apply.
        let native = Double(ceilingW) / Double(ceilingH)
        let nativeAspect: AspectRatio? = abs(native - 4.0 / 3.0) < 0.05 ? .fourThree
            : abs(native - 16.0 / 9.0) < 0.05 ? .sixteenNine : nil
        if let nativeAspect {
            _ = await rig.engine.setAspectRatio(nativeAspect)
            let dims = try stillDimensions(try await captureStill())
            print("📸 fullres: native \(nativeAspect.displayName) still \(dims.width)x\(dims.height)")
            XCTAssertEqual(Set([dims.width, dims.height]), Set([ceilingW, ceilingH]),
                           "a native-ratio still must be the format's full photo resolution")
        }

        // Any other ratio is a crop OF THE FULL CAPTURE: cropRect on the
        // ceiling predicts the exact output dimensions.
        let croppedAspect: AspectRatio = nativeAspect == .fourThree ? .sixteenNine : .fourThree
        _ = await rig.engine.setAspectRatio(croppedAspect)
        let dims = try stillDimensions(try await captureStill())
        print("📸 fullres: cropped \(croppedAspect.displayName) still \(dims.width)x\(dims.height)")
        let expected = CaptureEngine.cropRect(
            sourceWidth: CGFloat(ceilingW), sourceHeight: CGFloat(ceilingH),
            aspectRatio: croppedAspect)?.size
            ?? CGSize(width: ceilingW, height: ceilingH)
        let sorted = [dims.width, dims.height].sorted()
        let expectedSorted = [Int(expected.width), Int(expected.height)].sorted()
        XCTAssertEqual(sorted[1], expectedSorted[1], accuracy: 2,
                       "the crop must come from the full-resolution capture")
        XCTAssertEqual(sorted[0], expectedSorted[0], accuracy: 2,
                       "the crop must come from the full-resolution capture")
    }

    /// The engine's session configuration follows the rig's mode — and both
    /// directions keep frames flowing (the preview encoder survives the
    /// 4:3 ↔ 16:9 dimension cut).
    func testCaptureModeFollowsTheRigAndFramesKeepFlowing() async throws {
        try await startRealRig()
        guard await waitForFrames(since: 0) != nil else {
            throw XCTSkip("camera delivers no frames here — \(await diagnostics())")
        }

        var mark = Date().timeIntervalSinceReferenceDate
        rig.currentCameraMode = .Video
        guard let toVideo = await waitForFrames(since: mark) else {
            return XCTFail("no frames after →video — \(await diagnostics())")
        }
        mark = Date().timeIntervalSinceReferenceDate
        rig.currentCameraMode = .Photo
        guard let toPhoto = await waitForFrames(since: mark) else {
            return XCTFail("no frames after →photo — \(await diagnostics())")
        }
        print("📸 mode flip: →video frames in \(Int(toVideo * 1000))ms, →photo in \(Int(toPhoto * 1000))ms")

        let data = try await captureStill()
        XCTAssertFalse(data.isEmpty, "a still must capture after round-tripping the modes")
    }

    /// Whether a still's file carries an HDR gain map (Apple's or ISO's).
    private static func hasGainMap(_ source: CGImageSource) -> Bool {
        var types = [kCGImageAuxiliaryDataTypeHDRGainMap]
        if #available(iOS 18.0, macCatalyst 18.0, *) { types.append(kCGImageAuxiliaryDataTypeISOGainMap) }
        return types.contains { CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, $0) != nil }
    }

    /// Portrait on real hardware. A camera that advertises it turns depth and
    /// the mattes on, and the still is the capture file itself: depth and the
    /// person matte embedded, within the 24MP ceiling, the native ratio even
    /// with 16:9 selected (a crop would re-encode and drop the depth), and
    /// whatever gain map the camera wrote. Frames keep flowing both ways. The
    /// still is attached so Photos' Depth Control can be checked by hand.
    func testPortraitStillIsTheCaptureFileWithDepthWithin24MPAndFramesKeepFlowing() async throws {
        try await startRealRig()
        guard await waitForFrames(since: 0) != nil else {
            throw XCTSkip("camera delivers no frames here — \(await diagnostics())")
        }
        let device = try XCTUnwrap(rig.engine.currentDevice())
        guard CaptureEngine.supportsPortrait(device) else {
            throw XCTSkip("\(device.localizedName) delivers no depth")
        }
        _ = await rig.engine.setAspectRatio(.fourThree)
        let photo = try await captureStill()
        attach(photo, named: "photo-mode")
        let photoHasGainMap = Self.hasGainMap(
            try XCTUnwrap(CGImageSourceCreateWithData(photo as CFData, nil)))
        let zoomBefore = (device.minAvailableVideoZoomFactor, device.maxAvailableVideoZoomFactor)

        var mark = Date().timeIntervalSinceReferenceDate
        rig.currentCameraMode = .Portrait
        let output = rig.engine.photoOutput
        await eventually { output.isDepthDataDeliveryEnabled }
        XCTAssertTrue(output.isDepthDataDeliveryEnabled, "Portrait turns depth on")
        guard await waitForFrames(since: mark) != nil else {
            return XCTFail("no frames after →portrait — \(await diagnostics())")
        }
        print("📸 portrait: \(device.localizedName) matte=\(output.isPortraitEffectsMatteDeliveryEnabled) "
              + "semantic=\(output.enabledSemanticSegmentationMatteTypes.map(\.rawValue)) "
              + "of \(output.availableSemanticSegmentationMatteTypes.map(\.rawValue)) "
              + "zoom \(zoomBefore) → (\(device.minAvailableVideoZoomFactor), \(device.maxAvailableVideoZoomFactor))")
        XCTAssertEqual(Set(output.enabledSemanticSegmentationMatteTypes),
                       Set(CaptureEngine.portraitMatteTypes(available: output.availableSemanticSegmentationMatteTypes)),
                       "Portrait asks for every offered hair/skin/teeth/glasses matte")
        if #available(iOS 16.0, macCatalyst 16.0, *) {
            let dims = output.maxPhotoDimensions
            print("📸 portrait: photo ceiling \(dims.width)x\(dims.height) of "
                  + "\(device.activeFormat.supportedMaxPhotoDimensions.map { "\($0.width)x\($0.height)" })")
            XCTAssertLessThanOrEqual(Int64(dims.width) * Int64(dims.height), CaptureEngine.portraitMaxPhotoPixels)
        }

        // The still: the capture file, untouched.
        _ = await rig.engine.setAspectRatio(.sixteenNine)
        let still = try await captureStill()
        attach(still, named: "portrait")
        let stillSource = try XCTUnwrap(CGImageSourceCreateWithData(still as CFData, nil))
        XCTAssertNotNil(CGImageSourceCopyAuxiliaryDataInfoAtIndex(stillSource, 0, kCGImageAuxiliaryDataTypeDisparity)
                        ?? CGImageSourceCopyAuxiliaryDataInfoAtIndex(stillSource, 0, kCGImageAuxiliaryDataTypeDepth),
                        "the still carries its depth for Photos' Depth Control")
        if output.isPortraitEffectsMatteDeliveryEnabled {
            XCTAssertNotNil(CGImageSourceCopyAuxiliaryDataInfoAtIndex(
                stillSource, 0, kCGImageAuxiliaryDataTypePortraitEffectsMatte))
        }
        let stillDims = try stillDimensions(still)
        XCTAssertNil(CaptureEngine.cropRect(sourceWidth: CGFloat(stillDims.width),
                                            sourceHeight: CGFloat(stillDims.height),
                                            aspectRatio: .fourThree),
                     "the still is the native 4:3 capture, not a 16:9 re-encode")
        XCTAssertLessThanOrEqual(Int64(stillDims.width) * Int64(stillDims.height), CaptureEngine.portraitMaxPhotoPixels)
        XCTAssertEqual(Self.hasGainMap(stillSource), photoHasGainMap,
                       "the capture file keeps whatever gain map the camera wrote")
        print("📸 portrait: \(stillDims.width)x\(stillDims.height), \(still.count) bytes")
        _ = await rig.engine.setAspectRatio(.fourThree)

        mark = Date().timeIntervalSinceReferenceDate
        rig.currentCameraMode = .Photo
        await eventually { !output.isDepthDataDeliveryEnabled }
        XCTAssertFalse(output.isDepthDataDeliveryEnabled, "Photo turns depth off")
        XCTAssertTrue(output.enabledSemanticSegmentationMatteTypes.isEmpty, "Photo turns the mattes off")
        guard await waitForFrames(since: mark) != nil else {
            return XCTFail("no frames after →photo — \(await diagnostics())")
        }
    }

    private func attach(_ data: Data, named name: String) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.heic")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A fresh session starts on the best format the hardware encodes.
    func testDefaultPhotoFormatMatchesTheHardware() async throws {
        try await startRealRig()
        let (_, _, format, _) = rig.engine.statusSnapshot()
        let hevcAvailable = rig.engine.photoOutput.availablePhotoCodecTypes.contains(.hevc)
        XCTAssertEqual(format, CaptureEngine.defaultPhotoFormat(hevcAvailable: hevcAvailable))
        print("📸 default format: \(format) (hevc \(hevcAvailable))")
    }

    /// Diagnostic for the current Mac and any attached Continuity Camera.
    /// Run on the Mac with the iPhone connected and unlocked; this prints the
    /// discovered device identities plus the HEVC photo codec exposed by a
    /// photo output configured against each device.
    func testProbePhotoCodecsForConnectedCameras() async throws {
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        if auth == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard granted else { throw XCTSkip("camera permission denied") }
        } else if auth != .authorized {
            throw XCTSkip("camera permission is not authorized")
        }

        var types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera,
            .builtInDualCamera, .builtInDualWideCamera, .builtInTripleCamera
        ]
        if #available(iOS 17.0, macCatalyst 17.0, *) { types.append(.external) }
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: .unspecified
        ).devices
        XCTAssertFalse(devices.isEmpty, "No video capture devices discovered")

        for device in devices {
            let session = AVCaptureSession()
            let output = AVCapturePhotoOutput()
            do {
                session.beginConfiguration()
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input), session.canAddOutput(output) else {
                    session.commitConfiguration()
                    print("HEIF PROBE device=\(device.localizedName) type=\(device.deviceType.rawValue) cannot configure")
                    continue
                }
                session.addInput(input)
                session.addOutput(output)
                session.commitConfiguration()
                print("HEIF PROBE device=\(device.localizedName) type=\(device.deviceType.rawValue) position=\(device.position.rawValue) codecs=\(output.availablePhotoCodecTypes.map(\.rawValue)) hevc=\(output.availablePhotoCodecTypes.contains(.hevc))")
            } catch {
                if session.isRunning { session.stopRunning() }
                print("HEIF PROBE device=\(device.localizedName) type=\(device.deviceType.rawValue) error=\(error)")
            }
        }
    }

    /// The production ordering: the coordinator asks for capabilities on
    /// `BecomeCamera` (camera screen `viewDidLoad`), before the rig configures
    /// the capture session (`viewDidAppear` -> `startCameraOnce`). The
    /// invariant: what the camera reports about HEIF equals what its live
    /// photo output says.
    @MainActor
    func testHEIFReportMatchesLiveOutputAcrossSetup() async throws {
        var status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            status = await AVCaptureDevice.requestAccess(for: .video) ? .authorized : .denied
        }
        guard status == .authorized else {
            throw XCTSkip("no camera permission in this environment")
        }

        rig = CameraRig(session: SessionCoordinator(), frameSender: FrameSender())

        // 1. The BecomeCamera probe, before any session configuration.
        await rig.gatherAllCameraCapabilities()
        let earlyCodecs = rig.engine.photoOutput.availablePhotoCodecTypes
        let earlyResp = await rig.gatherCurrentCameraCapabilities()
        print("HEIF ORDERING early: codecs=\(earlyCodecs.map(\.rawValue)) "
              + "resp=\(earlyResp == nil ? "nil" : "present") "
              + "front=\(String(describing: earlyResp?.frontCamera?.supportsHEIF)) "
              + "back=\(String(describing: earlyResp?.backCamera?.supportsHEIF))")

        // 2. The camera screen appears and configures the session.
        rig.startCameraOnce()
        let deadline = Date().addingTimeInterval(10)
        while rig.cameraViewModel.isBusy && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard rig.cameraViewModel.previewSession != nil else {
            throw XCTSkip("no camera on this machine (simulator/CI)")
        }

        // 3. What the remote is now told, against the live truth.
        await rig.gatherAllCameraCapabilities()
        let liveHEVC = rig.engine.photoOutput.availablePhotoCodecTypes.contains(.hevc)
        guard let resp = await rig.gatherCurrentCameraCapabilities() else {
            return XCTFail("no capabilities after setup")
        }
        let reported = resp.getCurrentCameraInfo()?.supportsHEIF
        print("HEIF ORDERING after setup: liveHEVC=\(liveHEVC) "
              + "reported=\(String(describing: reported)) "
              + "currentPhotoFormat=\(resp.currentPhotoFormat) "
              + "front=\(String(describing: resp.frontCamera?.supportsHEIF)) "
              + "back=\(String(describing: resp.backCamera?.supportsHEIF))")

        XCTAssertEqual(reported, liveHEVC,
                       "remote is told HEIF=\(String(describing: reported)) "
                       + "while the photo output says \(liveHEVC)")
    }

    /// What one capabilities reply costs. Every control command is answered
    /// with the camera's full state (Docs/control-plane.md), so this is the
    /// per-command price on the camera. Prints gather vs encode separately,
    /// so the AVFoundation lookups and the FlatBuffer are blamed apart.
    @MainActor
    func testCapabilitiesMessageCost() async throws {
        try await startRealRig()
        guard let warm = await rig.gatherCurrentCameraCapabilities() else {
            return XCTFail("no capabilities after setup")
        }
        let iterations = 200

        var t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations { _ = await rig.gatherCurrentCameraCapabilities() }
        let gatherMicros = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000 / Double(iterations)

        t0 = DispatchTime.now().uptimeNanoseconds
        var bytes = 0
        for _ in 0..<iterations { bytes = warm.toFlatBuffer().count }
        let encodeMicros = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000 / Double(iterations)

        print(String(format: "CAPS COST: gather=%.0fµs encode=%.0fµs total=%.0fµs bytes=%d devices=%d",
                     gatherMicros, encodeMicros, gatherMicros + encodeMicros, bytes, warm.cameraDevices.count))
    }

    /// HEIF in, HEIF out: the aspect crop must not silently convert to JPEG.
    func testHEICSurvivesAspectCrop() async throws {
        try await startRealRig()
        guard await waitForFrames(since: 0) != nil else {
            throw XCTSkip("camera delivers no frames here — \(await diagnostics())")
        }
        guard await rig.engine.setPhotoQuality(format: .heif, hdrMode: .off) != nil else {
            throw XCTSkip("no HEIF on this camera")
        }
        // Force a crop: shoot an aspect that can't match the sensor.
        _ = await rig.engine.setAspectRatio(.oneOne)
        let data = try await captureStill()
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let type = try XCTUnwrap(CGImageSourceGetType(source) as String?)
        print("📸 heic: cropped still type \(type), \(data.count) bytes")
        XCTAssertTrue(type.contains("heic") || type.contains("heif"),
                      "the crop must keep the HEIF container, got \(type)")
    }

    // MARK: - Frame rate under preview load

    /// The hardware gate for clip sync: a synced take, written by the real
    /// recorder from a real camera, carries its first and last frame pinned
    /// to the director's clock, and the two pins agree with the clip's length.
    func testASyncedTakePinsItsFirstAndLastFrameToTheDirectorsClock() async throws {
        _ = try await startVideoRig(resolution: .hd1080p)
        // The director's clock reads 250 s less than this camera's at the
        // start, and has slipped 4 ms further by the stop.
        let startOffset: Int64 = 250_000, stopOffset: Int64 = 250_004

        let asked = SyncClock.nowMillis()
        let finished = try await startRecording(clockOffsetMillis: startOffset)
        let rolling = SyncClock.nowMillis()
        try await Task.sleep(nanoseconds: 4_000_000_000)
        let stopAsked = SyncClock.nowMillis()
        await stopRecording(finished, clockOffsetMillis: stopOffset)

        let asset = AVURLAsset(url: movieUrl())
        let clip = try await ClipSyncTrack.timeline(of: asset)
        let timeline = try XCTUnwrap(clip, "the take has no sync points")
        let movie = try await Self.videoTrackSummary(at: movieUrl())
        // Back on this camera's clock, to compare with when things happened here.
        let firstFrame = SyncClock.cameraMillis(atDirector: timeline.first.directorMillis, offsetMillis: startOffset)
        let lastFrame = SyncClock.cameraMillis(atDirector: timeline.last.directorMillis, offsetMillis: stopOffset)
        print("""
            🎞 clip sync: first frame \(Int64(firstFrame) - Int64(asked)) ms after the start was asked, \
            last frame \(Int64(lastFrame) - Int64(stopAsked)) ms after the stop was asked, \
            pins \(lastFrame - firstFrame) ms apart over \(timeline.last.clipSeconds) clip seconds, \
            video track \(movie.seconds) s in \(movie.frames) frames
            """)

        XCTAssertEqual(timeline.first.clipSeconds, 0, accuracy: 0.001, "the first pin is the clip's time zero")
        XCTAssertGreaterThanOrEqual(firstFrame, asked, "the first frame was captured after the start was asked")
        XCTAssertLessThanOrEqual(firstFrame, rolling + 50, "and before the recorder reported it was rolling")
        XCTAssertEqual(Double(lastFrame), Double(stopAsked), accuracy: 1_000, "the last pin is where the take stopped")
        XCTAssertEqual(Double(lastFrame - firstFrame) / 1000, timeline.last.clipSeconds, accuracy: 0.003,
                       "the two pins are as far apart as the clip is long")

        // The same take carries timecode for editors: the first frame's time
        // of day on the director's wall clock, here the moment the test named.
        let label = try await TimeSyncTests.firstTimecode(of: asset)
        let length = try await asset.load(.duration).seconds
        print("🎞 timecode: first frame is frame \(label) of the day, clip \(length) s")
        XCTAssertGreaterThan(label, 0)
        XCTAssertEqual(length, movie.seconds, accuracy: 0.1, "the clip is as long as its picture")
        XCTAssertEqual(timeline.last.clipSeconds, movie.seconds, accuracy: 0.1, "and the clip ends at its last pin")
    }

    /// The gate for issue #251: a 4K30 take must write a 30 fps movie while the
    /// monitor preview encodes every frame. No peer is needed — with no session
    /// the FrameSender spends no credit, so the preview encoder runs flat out
    /// and the result is discarded at the sender. `TEST_RUNNER_RECORD_SECONDS`
    /// (default 60) and `TEST_RUNNER_RECORD_RESOLUTION=1080p` tune the take.
    func testMovieKeepsTheSelectedFrameRateAt4K30UnderPreviewLoad() async throws {
        let environment = ProcessInfo.processInfo.environment
        let resolution: VideoResolution = environment["RECORD_RESOLUTION"] == "1080p" ? .hd1080p : .uhd4k
        let seconds = environment["RECORD_SECONDS"].flatMap(Double.init) ?? 60
        let (device, dims) = try await startVideoRig(resolution: resolution)

        let coordinator = rig.streamingCoordinator
        let lane = coordinator.previewLane
        let finished = try await startRecording()
        let delivered0 = coordinator.videoFramesDelivered
        let dropped0 = coordinator.videoFramesDropped
        let encoded0 = lane.encoded
        let skipped0 = lane.skipped
        let started = Date()
        while Date().timeIntervalSince(started) < seconds {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let wall = Date().timeIntervalSince(started)
        let delivered = coordinator.videoFramesDelivered - delivered0
        let dropped = coordinator.videoFramesDropped - dropped0
        let encoded = lane.encoded - encoded0
        let skipped = lane.skipped - skipped0
        await stopRecording(finished)

        let movie = try await Self.videoTrackSummary(at: movieUrl())
        let writtenFPS = Double(movie.frames) / movie.seconds
        let dedicated = rig.engine.isPreviewOutputAttached
        let previewSize = coordinator.lastPreviewFrameSize
        let recordingSize = coordinator.lastRecordingFrameSize
        print("""
            🎞 \(device.localizedName): \(dims.width)x\(dims.height) @ 30 fps for \(String(format: "%.0f", wall)) s, \
            thermal \(ProcessInfo.processInfo.thermalState.rawValue), interruptions \(interruptions.value)
            🎞   camera   delivered \(delivered), discarded \(dropped) (\(coordinator.lastDropReason.value ?? "none"))
            🎞   preview  encoded \(encoded) (\(String(format: "%.1f", Double(encoded) / wall)) fps), skipped \(skipped)
            🎞   outputs  dedicated preview \(dedicated), hardware cost \(rig.engine.hardwareCostSnapshot()), \
            preview buffer \(Int(previewSize.width))x\(Int(previewSize.height)) \(coordinator.lastPreviewPixelFormat), \
            recording buffer \(Int(recordingSize.width))x\(Int(recordingSize.height)) \(coordinator.lastRecordingPixelFormat), \
            preview discarded \(coordinator.previewFramesDiscarded)
            🎞   movie    \(movie.frames) frames / \(String(format: "%.1f", movie.seconds)) s = \(String(format: "%.2f", writtenFPS)) fps
            """)
        if dedicated {
            XCTAssertLessThanOrEqual(max(previewSize.width, previewSize.height), CGFloat(rig.engine.previewLongEdge),
                                     "the preview output must deliver preview-sized buffers")
            XCTAssertEqual(Int(max(recordingSize.width, recordingSize.height)), Int(max(dims.width, dims.height)),
                           "the recording output must keep the full format")
        }

        XCTAssertEqual(dropped, 0, "the camera discarded \(dropped) frames — each is a hole in the movie")
        XCTAssertGreaterThanOrEqual(writtenFPS, 0.97 * 30, """
            the movie averages \(String(format: "%.2f", writtenFPS)) fps for a 30 fps take \
            (\(delivered) delivered, \(dropped) discarded, \(movie.frames) written)
            """)
    }

    /// The question a choppy preview during a take asks: does the camera keep
    /// streaming at the capture rate while the movie writer shares the
    /// hardware encoder? Three phases, preview only / recording / preview
    /// again, each `TEST_RUNNER_PROBE_SECONDS` (default 20) long. Same
    /// resolution switch as the movie probe.
    func testPreviewFrameRateHoldsWhileRecording() async throws {
        let environment = ProcessInfo.processInfo.environment
        let resolution: VideoResolution = environment["RECORD_RESOLUTION"] == "1080p" ? .hd1080p : .uhd4k
        let seconds = environment["PROBE_SECONDS"].flatMap(Double.init) ?? 20
        let (device, dims) = try await startVideoRig(resolution: resolution)
        try? await Task.sleep(nanoseconds: 2_000_000_000) // the lazy encoder builds on the first frames

        let idle = await measurePreview("idle     ", seconds: seconds)
        let finished = try await startRecording()
        let recording = await measurePreview("recording", seconds: seconds)
        await stopRecording(finished)
        let after = await measurePreview("after    ", seconds: seconds)

        print("""
            🎞 \(device.localizedName): \(dims.width)x\(dims.height) @ 30 fps, \
            dedicated preview \(rig.engine.isPreviewOutputAttached), hardware cost \(rig.engine.hardwareCostSnapshot()), \
            buffers preview \(rig.streamingCoordinator.lastPreviewPixelFormat) recording \(rig.streamingCoordinator.lastRecordingPixelFormat), \
            thermal \(ProcessInfo.processInfo.thermalState.rawValue), interruptions \(interruptions.value)
            🎞   \(idle)
            🎞   \(recording)
            🎞   \(after)
            """)
        XCTAssertGreaterThanOrEqual(recording.sentFPS, 0.9 * idle.sentFPS, String(format:
            "the preview slowed from %.1f to %.1f fps while recording", idle.sentFPS, recording.sentFPS))
    }

    private struct PreviewPhase: CustomStringConvertible {
        let name: String, wall: Double, delivered: Int, laneBusy: Int, discarded: Int
        let encoder: HEVCFrameEncoder.Stats?
        var sentFPS: Double { Double(encoder?.encoded ?? 0) / wall }
        var description: String {
            String(format: "%@ %4.1f s: preview output delivered %d (%.1f fps), lane busy %d, discarded late %d; sent %.1f fps; %@",
                   name, wall, delivered, Double(delivered) / wall, laneBusy, discarded, sentFPS,
                   encoder?.description ?? "no HEVC encoder")
        }
    }

    private func measurePreview(_ name: String, seconds: Double) async -> PreviewPhase {
        let coordinator = rig.streamingCoordinator, lane = coordinator.previewLane
        let encoded0 = lane.encoded, skipped0 = lane.skipped, discarded0 = coordinator.previewFramesDiscarded
        let stats0 = coordinator.previewEncoderStats
        let started = Date()
        while Date().timeIntervalSince(started) < seconds { try? await Task.sleep(nanoseconds: 250_000_000) }
        let wall = Date().timeIntervalSince(started)
        let stats = coordinator.previewEncoderStats
        return PreviewPhase(name: name, wall: wall,
                            delivered: lane.encoded + lane.skipped - encoded0 - skipped0,
                            laneBusy: lane.skipped - skipped0,
                            discarded: coordinator.previewFramesDiscarded - discarded0,
                            encoder: stats0.flatMap { earlier in stats?.since(earlier) } ?? stats)
    }

    /// A take's worth of setup: auto-lock held off (a locked screen interrupts
    /// capture), interruptions observed, the rig started in video mode at
    /// `resolution` 30 fps with frames flowing. Skips if the camera lacks the format.
    private func startVideoRig(resolution: VideoResolution) async throws -> (device: AVCaptureDevice, dims: CMVideoDimensions) {
        await MainActor.run { UIApplication.shared.isIdleTimerDisabled = true }
        #if targetEnvironment(macCatalyst)
        // A suspended virtual camera (OBS) as the system's preferred camera
        // delivers nothing; start on a live one. tearDown restores the preference.
        if #available(macCatalyst 17.0, *) {
            let cameras = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                mediaType: .video, position: .unspecified).devices
            print("📸 cameras: \(cameras.map { "\($0.localizedName)\($0.isSuspended ? " (suspended)" : "")" })")
            if AVCaptureDevice.systemPreferredCamera?.isSuspended != false,
               let live = cameras.first(where: { !$0.isSuspended }) {
                AVCaptureDevice.userPreferredCamera = live
            }
        }
        #endif
        rig = CameraRig(session: SessionCoordinator(), frameSender: FrameSender())
        let interruptions = self.interruptions
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionWasInterrupted, object: rig.engine.captureSession, queue: nil) { note in
            interruptions.mutate { $0.append("\(note.userInfo?[AVCaptureSessionInterruptionReasonKey] ?? "?")") }
        }
        try await startRealRig()
        try await Self.skipUnlessMicAuthorized()
        guard await waitForFrames(since: 0) != nil else {
            throw ProbeFailure(description: "startup never delivered frames — \(await diagnostics()) interruptions=\(interruptions.value)")
        }
        rig.currentCameraMode = .Video
        guard let applied = await rig.setVideoQuality(resolution: resolution, frameRate: .fps30),
              applied.0 == resolution, applied.1 == .fps30 else {
            throw XCTSkip("this camera does not offer \(resolution.displayName) at 30 fps")
        }
        guard await waitForFrames(since: Date().timeIntervalSinceReferenceDate) != nil else {
            throw ProbeFailure(description: "no frames after switching to \(resolution.displayName) — \(await diagnostics())")
        }
        let device = try XCTUnwrap(rig.engine.captureSession.inputs
            .compactMap({ $0 as? AVCaptureDeviceInput })
            .first(where: { $0.device.hasMediaType(.video) })?.device)
        return (device, CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription))
    }

    /// Starts a take and returns once frames are being written. The expectation
    /// fulfils when the take has finalized (or failed; see `stopRecording`).
    private func startRecording(clockOffsetMillis: Int64 = 0) async throws -> XCTestExpectation {
        // A synced take is COPIED into Photos, not moved, so the file stays readable here.
        rig.setVideoSyncMetadata(CaptureSyncMetadata(
            sessionID: "fps-probe", captureID: UUID().uuidString, cameraIndex: 1,
            anchorMillis: 0, clockOffsetMillis: clockOffsetMillis, roundTripMillis: 0,
            fileName: CaptureFileName.make(cameraName: "fps probe", firedAt: Date()),
            firedAtUnixMillis: UInt64(Date().timeIntervalSince1970 * 1000)))
        let finished = expectation(description: "recording finalized")
        finished.assertForOverFulfill = false
        let failure = recordingFailure
        rig.pipeline.sendMessage = { message in
            if message is RemoteCmd.StopRecordingVideoResp { finished.fulfill() }
            if let terminated = message as? UICmd.RecordingTerminated {
                failure.value = terminated.error.localizedDescription
                finished.fulfill()
            }
        }
        rig.startRecordingVideo()
        let armDeadline = Date().addingTimeInterval(10)
        while !rig.isRecording && Date() < armDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard rig.isRecording else {
            throw ProbeFailure(description: "recording never started within 10s — \(await diagnostics())")
        }
        return finished
    }

    private func stopRecording(_ finished: XCTestExpectation, clockOffsetMillis: Int64? = nil) async {
        rig.stopRecordingVideo(false, clockOffsetMillis: clockOffsetMillis)
        await fulfillment(of: [finished], timeout: 30)
        XCTAssertNil(recordingFailure.value, "recording ended in failure: \(recordingFailure.value ?? "")")
    }

    /// Samples in the file's video track: frames ÷ duration is the fps
    /// QuickTime shows for a variable-rate file.
    private static func videoTrackSummary(at url: URL) async throws -> (frames: Int, seconds: Double) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first, "movie has no video track")
        let seconds = try await track.load(.timeRange).duration.seconds
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? NSError(domain: "fps-probe", code: 1) }
        var frames = 0
        while output.copyNextSampleBuffer() != nil { frames += 1 }
        return (frames, seconds)
    }
}

extension CaptureIntegrationTests {

    /// Portrait's live preview blur on real hardware: entering Portrait
    /// attaches the depth output and maps arrive, preview frames keep flowing
    /// through the blur (fps and per-frame blur cost logged), and leaving
    /// Portrait detaches the output and drops the map.
    func testPortraitPreviewIsBlurredFromLiveDepth() async throws {
        try await startRealRig()
        guard await waitForFrames(since: 0) != nil else {
            throw XCTSkip("camera delivers no frames here — \(await diagnostics())")
        }
        let device = try XCTUnwrap(rig.engine.currentDevice())
        guard CaptureEngine.supportsPortrait(device) else {
            throw XCTSkip("\(device.localizedName) delivers no depth")
        }
        let engine = rig.engine, coordinator = rig.streamingCoordinator
        let session = engine.captureSession, depthOutput = engine.depthPreviewOutput
        XCTAssertFalse(session.outputs.contains(depthOutput), "no depth output outside Portrait")

        rig.currentCameraMode = .Portrait
        await eventually { engine.liveDepth.isStreaming }
        XCTAssertTrue(session.outputs.contains(depthOutput), "Portrait attaches the depth output")
        await eventually { engine.liveDepth.latest != nil }
        let map = try XCTUnwrap(engine.liveDepth.latest, "a depth map arrives in Portrait").depthDataMap
        let mapWidth = CVPixelBufferGetWidth(map), mapHeight = CVPixelBufferGetHeight(map)

        let seconds = ProcessInfo.processInfo.environment["PROBE_SECONDS"].flatMap(Double.init) ?? 10
        let lane = coordinator.previewLane, encoded0 = lane.encoded, skipped0 = lane.skipped
        let blur0 = coordinator.portraitBlurStats, depth0 = engine.liveDepth.delivered
        let started = Date()
        while Date().timeIntervalSince(started) < seconds { try? await Task.sleep(nanoseconds: 250_000_000) }
        let wall = Date().timeIntervalSince(started)
        let blur = coordinator.portraitBlurStats
        let previewFPS = Double(lane.encoded - encoded0) / wall
        let depthFPS = Double(engine.liveDepth.delivered - depth0) / wall
        let blurredFPS = Double(blur.frames - blur0.frames) / wall
        print("📸 portrait preview: \(device.localizedName) depth \(mapWidth)x\(mapHeight) "
              + String(format: "%.1f fps; preview %.1f fps, lane busy %d; blurred %.1f fps at %.2f ms/frame (f/%.1f); ",
                       depthFPS, previewFPS, lane.skipped - skipped0, blurredFPS, blur.averageMillis,
                       engine.portraitAperture)
              + "dedicated preview \(engine.isPreviewOutputAttached), hardware cost \(engine.hardwareCostSnapshot()), "
              + "frames \(coordinator.lastPreviewPixelFormat) \(coordinator.lastPreviewFrameSize)")
        XCTAssertGreaterThan(depthFPS, 0, "depth keeps arriving in Portrait")
        XCTAssertGreaterThan(previewFPS, 20, "the preview keeps flowing in Portrait")
        XCTAssertGreaterThan(blur.frames, blur0.frames, "Portrait frames go through the blur")

        let mark = Date().timeIntervalSinceReferenceDate
        rig.currentCameraMode = .Photo
        await eventually { !session.outputs.contains(depthOutput) }
        XCTAssertFalse(session.outputs.contains(depthOutput), "leaving Portrait detaches the depth output")
        XCTAssertFalse(engine.liveDepth.isStreaming)
        XCTAssertNil(engine.liveDepth.latest, "no stale map after Portrait")
        guard await waitForFrames(since: mark) != nil else {
            return XCTFail("no frames after →photo — \(await diagnostics())")
        }
    }
}
