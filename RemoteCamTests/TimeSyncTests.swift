//
//  TimeSyncTests.swift
//  RemoteShutterTests
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import XCTest
@testable import RemoteShutter

/// The time sync protocol, end to end, in a simulated world where the true
/// time is known: phones whose clocks start apart and tick at slightly
/// different speeds, joined by a link with uneven delays. The director is the
/// base clock. Everything between the simulated clocks is production code:
/// the offset estimator, the scheduled commands, the clock conversions and
/// the clip timeline.
final class TimeSyncTests: XCTestCase {

    // MARK: - The simulated world

    /// A phone's millisecond clock. It read `bootMillis` when the world
    /// began, and gains `driftPPM` microseconds on every true second.
    private struct SimClock {
        let bootMillis: Double
        let driftPPM: Double

        func millis(atWorld seconds: Double) -> UInt64 {
            UInt64((bootMillis + seconds * 1000 * (1 + driftPPM / 1_000_000)).rounded())
        }
    }

    /// A link whose delay differs on every message: a few milliseconds
    /// normally, and now and then a message that sat in a queue.
    private struct SimLink {
        private var state: UInt64
        let spikes: Bool

        init(seed: UInt64, spikes: Bool = false) {
            state = seed
            self.spikes = spikes
        }

        /// 0..<1, from a fixed sequence so a failure repeats.
        private mutating func random() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }

        mutating func delaySeconds() -> Double {
            let queued = spikes && random() < 0.3 ? 0.05 + random() * 0.2 : 0
            return 0.002 + random() * 0.004 + queued
        }
    }

    /// One camera as the director sees it: its clock, the link to it and the
    /// director's running estimate of the gap between the two clocks.
    private struct SimLane {
        let camera: SimClock
        var link: SimLink
        var estimator = ClockOffsetEstimator()

        /// One ping and its pong, sent at world time `seconds`.
        mutating func ping(from director: SimClock, atWorld seconds: Double) {
            let out = link.delaySeconds(), back = link.delaySeconds()
            estimator.recordExchange(t0Millis: director.millis(atWorld: seconds),
                                     cameraClockMillis: camera.millis(atWorld: seconds + out),
                                     t3Millis: director.millis(atWorld: seconds + out + back))
        }

        /// Camera clock − director clock, as it truly is at `seconds`.
        func trueOffset(from director: SimClock, atWorld seconds: Double) -> Double {
            Double(camera.millis(atWorld: seconds)) - Double(director.millis(atWorld: seconds))
        }
    }

    private let director = SimClock(bootMillis: 40_000, driftPPM: 0)
    /// The director pings every camera this often (`MulticamController`).
    private let pingEvery = 2.0

    // MARK: - Estimating the offset

    func testEstimateMatchesTheTrueOffsetOnACleanLink() throws {
        var lane = SimLane(camera: SimClock(bootMillis: 9_000_000, driftPPM: 0), link: SimLink(seed: 1))
        for index in 0..<ClockOffsetEstimator.windowSize {
            lane.ping(from: director, atWorld: Double(index) * pingEvery)
        }
        let best = try XCTUnwrap(lane.estimator.best)
        XCTAssertEqual(Double(best.offsetMillis), lane.trueOffset(from: director, atWorld: 0), accuracy: 3)
    }

    /// The estimate is never further off than half the round trip it came
    /// from: that is the whole guarantee, and why the fastest exchange wins.
    func testErrorNeverExceedsHalfTheRoundTrip() throws {
        for seed in UInt64(1)...200 {
            var lane = SimLane(camera: SimClock(bootMillis: 123_456, driftPPM: 0),
                               link: SimLink(seed: seed, spikes: true))
            lane.ping(from: director, atWorld: 10)
            let sample = try XCTUnwrap(lane.estimator.best)
            let error = abs(Double(sample.offsetMillis) - lane.trueOffset(from: director, atWorld: 10))
            // One more millisecond for the three clock readings, each rounded.
            XCTAssertLessThanOrEqual(error, Double(sample.roundTripMillis) / 2 + 1.5, "seed \(seed)")
        }
    }

    /// Messages that sat in a queue give answers hundreds of milliseconds
    /// off. Averaging would let them in; trusting the fastest keeps them out.
    func testQueuedMessagesDoNotMoveTheEstimate() throws {
        for seed in UInt64(1)...50 {
            var lane = SimLane(camera: SimClock(bootMillis: 7_000, driftPPM: 0),
                               link: SimLink(seed: seed, spikes: true))
            for index in 0..<ClockOffsetEstimator.windowSize {
                lane.ping(from: director, atWorld: Double(index) * pingEvery)
            }
            let truth = lane.trueOffset(from: director, atWorld: 0)
            let best = try XCTUnwrap(lane.estimator.best)
            XCTAssertEqual(Double(best.offsetMillis), truth, accuracy: 4, "seed \(seed)")

            let mean = lane.estimator.samples.map { Double($0.offsetMillis) }.reduce(0, +)
                / Double(lane.estimator.samples.count)
            XCTAssertLessThanOrEqual(abs(Double(best.offsetMillis) - truth), abs(mean - truth) + 1,
                                     "seed \(seed): the fastest exchange is at least as good as the average")
        }
    }

    /// A camera whose clock runs fast drifts away from the director all take
    /// long. The window is short enough that the estimate keeps up.
    func testEstimateFollowsADriftingCameraForThreeHours() throws {
        var lane = SimLane(camera: SimClock(bootMillis: 500_000, driftPPM: 20), link: SimLink(seed: 7, spikes: true))
        let threeHours = 3.0 * 3600
        var worst = 0.0
        for index in 0...Int(threeHours / pingEvery) {
            let now = Double(index) * pingEvery
            lane.ping(from: director, atWorld: now)
            guard index >= ClockOffsetEstimator.windowSize else { continue }
            let best = try XCTUnwrap(lane.estimator.best)
            worst = max(worst, abs(Double(best.offsetMillis) - lane.trueOffset(from: director, atWorld: now)))
        }
        XCTAssertGreaterThan(lane.trueOffset(from: director, atWorld: threeHours)
                                - lane.trueOffset(from: director, atWorld: 0), 200,
                             "the clocks really did move apart: about 216 ms")
        XCTAssertLessThanOrEqual(worst, 5, "and the estimate was never more than a few ms behind")
    }

    // MARK: - The offset a command carries

    /// A scheduled command names its instant on both clocks, so the camera
    /// reads the director's estimate out of it and remembers nothing.
    func testACommandCarriesTheOffsetTheDirectorMeasured() {
        for offset: Int64 in [0, 1_500, -42_000, 9_000_000] {
            let anchor: UInt64 = 50_000_000
            let stop = RemoteCmd.ScheduledStopRecording(
                fireAtCameraClockMillis: SyncClock.cameraMillis(atDirector: anchor, offsetMillis: offset),
                anchorMillis: anchor, captureId: "C", sessionId: "S", cameraIndex: 1)
            XCTAssertEqual(stop.clockOffsetMillis, offset)
        }
    }

    func testClockConversionsUndoEachOther() {
        for offset: Int64 in [0, 777, -31_000, 86_400_000] {
            let director: UInt64 = 100_000_000
            let camera = SyncClock.cameraMillis(atDirector: director, offsetMillis: offset)
            XCTAssertEqual(Int64(camera) - Int64(director), offset)
            XCTAssertEqual(SyncClock.directorMillis(atCamera: camera, offsetMillis: offset), director)
        }
    }

    /// A frame's timestamp and the sync exchange must be read on one clock,
    /// or pinning a frame to the director's clock means nothing.
    func testFrameTimestampsAndTheSyncClockAreOneClock() {
        let host = CMClockGetHostTimeClock()
        let now = SyncClock.nowMillis()
        let frameTime = CMClockGetTime(host)
        XCTAssertEqual(Double(SyncClock.millis(of: frameTime, on: nil)), Double(now), accuracy: 20)
        XCTAssertEqual(Double(SyncClock.millis(of: frameTime, on: host)), Double(now), accuracy: 20)
    }

    // MARK: - A whole take

    /// What a camera's recorder does with a synced start and stop, on the
    /// simulated clocks: pin its real first frame and its last frame to the
    /// director's clock, using the offset each command carried.
    private func record(_ lane: SimLane, firstFrameAtWorld first: Double, lastFrameAtWorld last: Double,
                        startOffset: Int64, stopOffset: Int64?) -> [ClipSyncPoint] {
        let firstFrame = lane.camera.millis(atWorld: first), lastFrame = lane.camera.millis(atWorld: last)
        var points = [ClipSyncPoint(
            clipSeconds: 0,
            directorMillis: SyncClock.directorMillis(atCamera: firstFrame, offsetMillis: startOffset))]
        if let stopOffset {
            // A clip's own timeline runs on the clock of the camera that shot it.
            points.append(ClipSyncPoint(
                clipSeconds: Double(lastFrame - firstFrame) / 1000,
                directorMillis: SyncClock.directorMillis(atCamera: lastFrame, offsetMillis: stopOffset)))
        }
        return points
    }

    /// The offset a camera reads out of a command the director sends at `seconds`.
    private func offsetSent(to lane: SimLane, atWorld seconds: Double) throws -> Int64 {
        let anchor = director.millis(atWorld: seconds)
        let estimate = try XCTUnwrap(lane.estimator.best).offsetMillis
        return RemoteCmd.ScheduledStopRecording(
            fireAtCameraClockMillis: SyncClock.cameraMillis(atDirector: anchor, offsetMillis: estimate),
            anchorMillis: anchor, captureId: "C", sessionId: "S", cameraIndex: 1).clockOffsetMillis
    }

    /// Two cameras, three hours. They started at different moments, their
    /// clocks began hours apart and tick at different speeds. A clap partway
    /// through must land on the same instant in both clips.
    func testTwoCamerasAgreeOnAnInstantThreeHoursIn() throws {
        var guitar = SimLane(camera: SimClock(bootMillis: 11_000_000, driftPPM: 20), link: SimLink(seed: 3, spikes: true))
        var drums = SimLane(camera: SimClock(bootMillis: 90_000, driftPPM: -15), link: SimLink(seed: 4, spikes: true))
        let start = 600.0, stop = start + 3 * 3600
        // Each recorder takes its own time to write a first frame.
        let guitarFirstFrame = start + 0.180, drumsFirstFrame = start + 0.420

        var guitarPoints: [ClipSyncPoint] = [], drumsPoints: [ClipSyncPoint] = []
        var guitarStart: Int64 = 0, drumsStart: Int64 = 0
        var now = 0.0
        while now <= stop {
            guitar.ping(from: director, atWorld: now)
            drums.ping(from: director, atWorld: now)
            if now == start {
                guitarStart = try offsetSent(to: guitar, atWorld: now)
                drumsStart = try offsetSent(to: drums, atWorld: now)
            }
            if now == stop {
                guitarPoints = record(guitar, firstFrameAtWorld: guitarFirstFrame, lastFrameAtWorld: stop,
                                      startOffset: guitarStart, stopOffset: try offsetSent(to: guitar, atWorld: now))
                drumsPoints = record(drums, firstFrameAtWorld: drumsFirstFrame, lastFrameAtWorld: stop,
                                     startOffset: drumsStart, stopOffset: try offsetSent(to: drums, atWorld: now))
            }
            now += pingEvery
        }
        let guitarClip = try XCTUnwrap(ClipTimeline(points: guitarPoints))
        let drumsClip = try XCTUnwrap(ClipTimeline(points: drumsPoints))

        for clap in [start + 1, start + 1800, start + 5821.5, stop - 2] {
            // Where the clap sits in each clip, by that camera's own clock.
            let inGuitar = Double(guitar.camera.millis(atWorld: clap)
                                    - guitar.camera.millis(atWorld: guitarFirstFrame)) / 1000
            let inDrums = Double(drums.camera.millis(atWorld: clap)
                                    - drums.camera.millis(atWorld: drumsFirstFrame)) / 1000
            // Both clips place it at one moment on the director's clock...
            let truth = Double(director.millis(atWorld: clap))
            XCTAssertEqual(guitarClip.directorMillis(atClipSeconds: inGuitar), truth, accuracy: 6)
            XCTAssertEqual(drumsClip.directorMillis(atClipSeconds: inDrums), truth, accuracy: 6)
            // ...so a player showing that moment shows the clap in both.
            XCTAssertEqual(guitarClip.clipSeconds(atDirectorMillis: truth), inGuitar, accuracy: 0.006)
            XCTAssertEqual(drumsClip.clipSeconds(atDirectorMillis: truth), inDrums, accuracy: 0.006)
        }

        // Why the last frame is pinned too. With the first frame alone the
        // two clips walk apart by the difference in their drift: 35 parts in
        // a million, over three hours, is more than ten frames.
        let guitarStartOnly = try XCTUnwrap(ClipTimeline(points: [guitarPoints[0]]))
        let drumsStartOnly = try XCTUnwrap(ClipTimeline(points: [drumsPoints[0]]))
        let late = stop - 2
        let apart = guitarStartOnly.directorMillis(
            atClipSeconds: Double(guitar.camera.millis(atWorld: late)
                                    - guitar.camera.millis(atWorld: guitarFirstFrame)) / 1000)
            - drumsStartOnly.directorMillis(
                atClipSeconds: Double(drums.camera.millis(atWorld: late)
                                        - drums.camera.millis(atWorld: drumsFirstFrame)) / 1000)
        XCTAssertGreaterThan(abs(apart), 300)
    }

    // MARK: - The clip timeline

    func testATimelineWithOnePointAssumesTheClocksTickAlike() throws {
        let clip = try XCTUnwrap(ClipTimeline(points: [ClipSyncPoint(clipSeconds: 0, directorMillis: 5_000)]))
        XCTAssertEqual(clip.directorMillis(atClipSeconds: 2.5), 7_500)
        XCTAssertEqual(clip.clipSeconds(atDirectorMillis: 7_500), 2.5)
    }

    func testATimelineStretchesBetweenItsFirstAndLastPoint() throws {
        // 100 clip seconds took 100.01 director seconds: this camera runs slow.
        let clip = try XCTUnwrap(ClipTimeline(points: [
            ClipSyncPoint(clipSeconds: 100, directorMillis: 1_100_010),
            ClipSyncPoint(clipSeconds: 0, directorMillis: 1_000_000),
        ]))
        XCTAssertEqual(clip.directorMillis(atClipSeconds: 50), 1_050_005, accuracy: 0.001)
        XCTAssertEqual(clip.clipSeconds(atDirectorMillis: 1_100_010), 100, accuracy: 0.000_001)
    }

    func testAClipWithoutPointsHasNoTimeline() {
        XCTAssertNil(ClipTimeline(points: []))
    }

    /// Two points on one frame (a take one frame long) must not divide by zero.
    func testTwoPointsAtOneMomentStillMakeATimeline() throws {
        let clip = try XCTUnwrap(ClipTimeline(points: [
            ClipSyncPoint(clipSeconds: 0, directorMillis: 9_000),
            ClipSyncPoint(clipSeconds: 0, directorMillis: 9_002),
        ]))
        XCTAssertEqual(clip.directorMillis(atClipSeconds: 1), 10_000)
    }

    // MARK: - In a real movie file

    /// The points go through a real QuickTime file: written as a metadata
    /// track beside the video, read back as a timeline.
    func testSyncPointsSurviveARealMovieFile() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TimeSyncTests-\(UUID().uuidString).mov")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 128,
        ])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 128, kCVPixelBufferHeightKey as String: 128,
        ])
        writer.add(video)
        // As the recorder writes: in fragments, so a cut-short take still plays.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        let sync = try XCTUnwrap(ClipSyncWriter(writer: writer))

        // As a camera stamps its frames: host time, in nanoseconds.
        func time(ofFrame index: Int) -> CMTime {
            CMTime(value: CMTimeValue(9_000_000_000_000 + index * 33_333_333), timescale: 1_000_000_000)
        }
        let lastFrame = 30 * 17
        XCTAssertTrue(writer.startWriting(), "\(String(describing: writer.error))")
        writer.startSession(atSourceTime: time(ofFrame: 0))
        XCTAssertTrue(sync.mark(at: time(ofFrame: 0), directorMillis: 5_000_000))
        for index in 0...lastFrame {
            while !video.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(frames.pixelBufferPool), &buffer)
            XCTAssertTrue(frames.append(try XCTUnwrap(buffer), withPresentationTime: time(ofFrame: index)))
        }
        XCTAssertTrue(sync.mark(at: time(ofFrame: lastFrame), directorMillis: 5_001_967, endsTheTake: true))
        video.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")

        let clip = try await ClipSyncTrack.timeline(of: AVURLAsset(url: url))
        let timeline = try XCTUnwrap(clip, "the file has no sync points")
        XCTAssertEqual(timeline.first, ClipSyncPoint(clipSeconds: 0, directorMillis: 5_000_000))
        XCTAssertEqual(timeline.last.directorMillis, 5_001_967)
        XCTAssertEqual(timeline.last.clipSeconds, Double(lastFrame) / 30, accuracy: 0.001)
        // The sync track must not make the clip any longer than its picture.
        let length = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertEqual(length, Double(lastFrame + 1) / 30, accuracy: 0.05)
    }

    // MARK: - Timecode, for editors

    /// 19:23:33 and 100 ms on the director's wall clock when the shot fired.
    private func timecode(atDirector directorMillis: UInt64, framesPerSecond: Int = 30) -> Int32? {
        ClipTimecode.frameNumber(fileName: "RS_Drums_20261206-192333_d4d40562", firedAtUnixMillis: 1_796_613_813_100,
                                 anchorMillis: 767_233_000, directorMillis: directorMillis,
                                 framesPerSecond: framesPerSecond)
    }

    func testTimecodeIsTheDirectorsTimeOfDayInFrames() {
        // 19:23:33.100 is 69_813.1 s after midnight: frame 2_094_393 at 30 a second.
        XCTAssertEqual(timecode(atDirector: 767_233_000), 2_094_393)
        XCTAssertEqual(timecode(atDirector: 767_233_000, framesPerSecond: 60), 4_188_786)
    }

    /// Two cameras, first frames 148 ms apart: four frames apart on the label.
    func testTwoAnglesOfATakeAreLabelledOnOneClock() throws {
        let first = try XCTUnwrap(timecode(atDirector: 767_233_268))
        let second = try XCTUnwrap(timecode(atDirector: 767_233_416))
        XCTAssertEqual(second - first, 4)
    }

    func testTimecodeWrapsAtMidnightAndNeedsANameWithATimeInIt() {
        // 4 h 36 min 27 s after 19:23:33.100 is 00:00:00.100 the next day.
        XCTAssertEqual(timecode(atDirector: 767_233_000 + 16_587_000), 3)
        XCTAssertNil(ClipTimecode.frameNumber(fileName: "IMG_0042", firedAtUnixMillis: 0, anchorMillis: 0,
                                              directorMillis: 0, framesPerSecond: 30))
    }

    /// Through a real QuickTime file, the way the recorder writes it: the
    /// label of the first frame comes back, the track belongs to the video,
    /// and the clip is no longer than its picture.
    func testTimecodeSurvivesARealMovieFile() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TimeSyncTests-\(UUID().uuidString).mov")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 128,
        ])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 128, kCVPixelBufferHeightKey as String: 128,
        ])
        writer.add(video)
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        let timecode = try XCTUnwrap(ClipTimecodeWriter(writer: writer, video: video, framesPerSecond: 30))

        func time(ofFrame index: Int) -> CMTime {
            CMTime(value: CMTimeValue(9_000_000_000_000 + index * 33_333_333), timescale: 1_000_000_000)
        }
        let lastFrame = 30 * 17
        XCTAssertTrue(writer.startWriting(), "\(String(describing: writer.error))")
        writer.startSession(atSourceTime: time(ofFrame: 0))
        for index in 0...lastFrame {
            while !video.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(frames.pixelBufferPool), &buffer)
            XCTAssertTrue(frames.append(try XCTUnwrap(buffer), withPresentationTime: time(ofFrame: index)))
            if index == 0 { XCTAssertTrue(timecode.mark(at: time(ofFrame: 0), frameNumber: 2_094_393)) }
        }
        XCTAssertTrue(timecode.mark(at: time(ofFrame: lastFrame), frameNumber: 2_094_393 + Int32(lastFrame),
                                    endsTheTake: true))
        video.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")

        let asset = AVURLAsset(url: url)
        let label = try await Self.firstTimecode(of: asset)
        XCTAssertEqual(label, 2_094_393)
        let length = try await asset.load(.duration).seconds
        XCTAssertEqual(length, Double(lastFrame + 1) / 30, accuracy: 0.05)
    }

    /// The label of a movie's first frame, read the way an editor does: from
    /// the timecode track tied to its video. Fails if there is none.
    static func firstTimecode(of asset: AVAsset) async throws -> Int32 {
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let picture = try XCTUnwrap(videoTracks.first)
        let labelled = try await picture.loadAssociatedTracks(ofType: .timecode)
        let track = try XCTUnwrap(labelled.first, "no timecode track tied to the video")
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        // The reader opens with an empty buffer; the label is in the first one that holds data.
        var sample = output.copyNextSampleBuffer()
        while let buffer = sample, CMSampleBufferGetDataBuffer(buffer) == nil { sample = output.copyNextSampleBuffer() }
        var label: Int32 = 0
        CMBlockBufferCopyDataBytes(try XCTUnwrap(sample.flatMap(CMSampleBufferGetDataBuffer)), atOffset: 0,
                                   dataLength: MemoryLayout<Int32>.size, destination: &label)
        return Int32(bigEndian: label)
    }

    func testAMovieWithoutSyncPointsHasNoTimeline() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TimeSyncTests-\(UUID().uuidString).mov")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 128,
        ])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 128, kCVPixelBufferHeightKey as String: 128,
        ])
        writer.add(video)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(frames.pixelBufferPool), &buffer)
        XCTAssertTrue(frames.append(try XCTUnwrap(buffer), withPresentationTime: .zero))
        video.markAsFinished()
        await writer.finishWriting()

        let clip = try await ClipSyncTrack.timeline(of: AVURLAsset(url: url))
        XCTAssertNil(clip)
    }
}
