//
//  LibraryTests.swift
//  RemoteShutterTests
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import XCTest
@testable import RemoteShutter

final class LibraryTests: XCTestCase {

    // MARK: - Grouping clips into shots

    private func file(_ name: String, _ media: ShotMedia = .video) -> ShotFile {
        ShotFile(fileName: name, assetIdentifier: "asset-\(name)", media: media)
    }

    func testClipsShotInTheSameSecondAreOneShot() {
        let shots = ShotGrouping.shots(from: [
            file("RS_Drums_20261125-214103_b4cf3ac2"),
            file("RS_Guitar_20261125-214103_0a1b2c3d"),
        ])
        XCTAssertEqual(shots.map(\.stamp), ["20261125-214103"])
        XCTAssertEqual(shots.first?.clips.map(\.cameraName), ["Drums", "Guitar"])
        XCTAssertEqual(shots.first?.clips.first?.assetIdentifier, "asset-RS_Drums_20261125-214103_b4cf3ac2")
    }

    func testTheNewestShotComesFirst() {
        let shots = ShotGrouping.shots(from: [
            file("RS_Drums_20261125-214103_b4cf3ac2"),
            file("RS_Drums_20261201-090000_11111111"),
            file("RS_Drums_20261125-220000_22222222"),
        ])
        XCTAssertEqual(shots.map(\.stamp), ["20261201-090000", "20261125-220000", "20261125-214103"])
    }

    /// A camera and a director on one iCloud account both keep the clip.
    func testTheSameFileTwiceIsOneAngle() {
        let shots = ShotGrouping.shots(from: [
            ShotFile(fileName: "RS_Drums_20261125-214103_b4cf3ac2",
                     assetIdentifier: "the director's copy", media: .video),
            ShotFile(fileName: "RS_Drums_20261125-214103_b4cf3ac2",
                     assetIdentifier: "the camera's copy", media: .video),
        ])
        XCTAssertEqual(shots.first?.clips.count, 1)
    }

    func testFilesTheAppDidNotNameAreLeftOut() {
        let shots = ShotGrouping.shots(from: [
            file("IMG_0042"), file("RS_only-two_parts"), file("holiday"),
            // An older version's name: four fields, no date in the third.
            file("RS_26d149b8_9f89874b_1"),
        ])
        XCTAssertTrue(shots.isEmpty)
    }

    func testStillsShotInTheSameSecondAreOnePhotoShot() {
        let shots = ShotGrouping.shots(from: [
            file("RS_Drums_20261125-214103_b4cf3ac2", .photo),
            file("RS_Guitar_20261125-214103_0a1b2c3d", .photo),
        ])
        XCTAssertEqual(shots.map(\.media), [.photo])
        XCTAssertEqual(shots.first?.clips.map(\.cameraName), ["Drums", "Guitar"])
    }

    /// A photo and a recording fired in the same second stay two shots.
    func testStillsAndClipsAreNeverOneShot() {
        let shots = ShotGrouping.shots(from: [
            file("RS_Drums_20261125-214103_b4cf3ac2", .photo),
            file("RS_Drums_20261125-214103_0a1b2c3d", .video),
            file("RS_Drums_20261201-090000_11111111", .photo),
        ])
        XCTAssertEqual(shots.map(\.media), [.photo, .video, .photo])
        XCTAssertEqual(shots.map(\.stamp), ["20261201-090000", "20261125-214103", "20261125-214103"])
        XCTAssertEqual(Set(shots.map(\.id)).count, 3)
    }

    func testTheFilterKeepsOneKindOfShot() {
        let shots = ShotGrouping.shots(from: [
            file("RS_Drums_20261125-214103_b4cf3ac2", .photo),
            file("RS_Drums_20261201-090000_11111111", .video),
        ])
        XCTAssertEqual(shots.filter(ShotFilter.all.keeps).count, 2)
        XCTAssertEqual(shots.filter(ShotFilter.photos.keeps).map(\.media), [.photo])
        XCTAssertEqual(shots.filter(ShotFilter.videos.keeps).map(\.media), [.video])
    }

    // MARK: - Days and search

    private func shot(_ stamp: String, cameras: [String] = ["Drums"]) -> Shot {
        Shot(stamp: stamp, media: .photo, clips: cameras.map {
            ShotClip(fileName: "RS_\($0)_\(stamp)_00000000", cameraName: $0, assetIdentifier: $0)
        })
    }

    func testShotsOfOneDayShareASectionAndKeepTheirOrder() {
        let days = ShotSearch.days(of: [shot("20261209-220000"), shot("20261209-080000"), shot("20261208-120000")])
        XCTAssertEqual(days.map(\.shots.count), [2, 1])
        XCTAssertEqual(days.first?.shots.map(\.stamp), ["20261209-220000", "20261209-080000"])
    }

    func testSearchIgnoresCaseAndAccentsAndWantsEveryWord() {
        XCTAssertTrue(ShotSearch.matches("", in: ["anything"]))
        XCTAssertTrue(ShotSearch.matches("guitar", in: ["Guitar", "December 9, 2026"]))
        XCTAssertTrue(ShotSearch.matches("camara dec", in: ["Cámara", "December 9, 2026"]))
        XCTAssertFalse(ShotSearch.matches("guitar march", in: ["Guitar", "December 9, 2026"]))
    }

    func testSearchFindsAShotByACameraNameAndDropsEmptyDays() {
        let days = ShotSearch.days(of: [
            shot("20261209-220000", cameras: ["Drums", "Guitar"]), shot("20261208-120000", cameras: ["Drums"]),
        ])
        let found = ShotSearch.days(days, matching: "guitar")
        XCTAssertEqual(found.map(\.shots.count), [1])
        XCTAssertEqual(found.first?.shots.first?.stamp, "20261209-220000")
        XCTAssertEqual(ShotSearch.days(days, matching: "").count, 2)
    }

    func testAPeriodCountsWholeDaysBackFromToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try XCTUnwrap(CaptureFileName.date(ofStamp: "20261210-150000"))
        let thisMorning = shot("20261210-000500"), sixDaysAgo = shot("20261204-000500")
        let sevenDaysAgo = shot("20261203-235900"), lastMonth = shot("20261105-120000")
        func kept(_ period: ShotPeriod) -> [String] {
            [thisMorning, sixDaysAgo, sevenDaysAgo, lastMonth]
                .filter { period.keeps($0, now: now, calendar: calendar) }.map(\.stamp)
        }
        XCTAssertEqual(kept(.today), [thisMorning.stamp])
        XCTAssertEqual(kept(.week), [thisMorning.stamp, sixDaysAgo.stamp])
        XCTAssertEqual(kept(.month), [thisMorning.stamp, sixDaysAgo.stamp, sevenDaysAgo.stamp])
        XCTAssertEqual(kept(.all).count, 4)
    }

    func testTheSpanIsOneDateForOneDayAndARangeForMore() throws {
        XCTAssertNil(ShotSearch.span(of: []))
        let oneDay = ShotSearch.days(of: [shot("20261209-220000"), shot("20261209-080000")])
        let twoDays = ShotSearch.days(of: [shot("20261209-220000"), shot("20261201-080000")])
        let single = try XCTUnwrap(ShotSearch.span(of: oneDay)), range = try XCTUnwrap(ShotSearch.span(of: twoDays))
        XCTAssertNotEqual(single, range)
        XCTAssertTrue(range.contains("1") && range.contains("9"))
    }

    // MARK: - Arranging a shot, clips or stills

    func testAnArrangementStartsInOrderInTheShapeThatFitsItsAngles() {
        let arrangement = ShotArrangement(aspects: [9.0 / 16.0, 9.0 / 16.0, 16.0 / 9.0])
        XCTAssertEqual(arrangement.order, [0, 1, 2])
        XCTAssertEqual(arrangement.layout, .grid)
        XCTAssertEqual(arrangement.shape, StitchFrames.shape(for: [9.0 / 16.0, 9.0 / 16.0, 16.0 / 9.0], layout: .grid))
    }

    func testShowingAnAngleSomewhereSwapsItWithTheOneThatWasThere() {
        var arrangement = ShotArrangement(aspects: [1, 1, 1])
        arrangement.show(2, inPlace: 0)
        XCTAssertEqual(arrangement.order, [2, 1, 0])
    }

    func testMakingAHeroPutsThatPlaceFirstAndSwitchesToHero() {
        var arrangement = ShotArrangement(aspects: [1, 1, 1])
        arrangement.makeHero(place: 1)
        XCTAssertEqual(arrangement.order, [1, 0, 2])
        XCTAssertEqual(arrangement.layout, .hero)
    }

    func testTheShapeFollowsTheLayoutUntilOneIsPicked() {
        let aspects: [CGFloat] = [9.0 / 16.0, 9.0 / 16.0, 9.0 / 16.0]
        var arrangement = ShotArrangement(aspects: aspects)
        arrangement.setLayout(.hero)
        XCTAssertEqual(arrangement.shape, StitchFrames.shape(for: aspects, layout: .hero))
        arrangement.setShape(.square)
        arrangement.setLayout(.grid)
        XCTAssertEqual(arrangement.shape, .square)
    }

    func testFramesAreGivenByAngleWhereverTheAngleSits() {
        var arrangement = ShotArrangement(aspects: [16.0 / 9.0, 9.0 / 16.0])
        let before = arrangement.placed().frames
        arrangement.show(1, inPlace: 0)
        let after = arrangement.placed().frames
        XCTAssertEqual(Set(after.keys), [0, 1])
        // Each angle keeps its own shape in its new place.
        for angle in [0, 1] {
            let was = try? XCTUnwrap(before[angle]), now = try? XCTUnwrap(after[angle])
            XCTAssertEqual((was?.width ?? 0) / (was?.height ?? 1), (now?.width ?? 0) / (now?.height ?? 1), accuracy: 0.01)
        }
    }

    func testAStitchedPictureIsTheArrangedFrameInPixels() {
        let arrangement = ShotArrangement(aspects: [1, 1])
        let placed = arrangement.placed(quality: .high)
        let still = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
        }
        let picture = StitchFrames.picture(
            of: arrangement.order.compactMap { index in placed.frames[index].map { (still, $0) } }, size: placed.size)
        XCTAssertEqual(picture.size, placed.size)
        XCTAssertEqual(picture.scale, 1)
        // Arranged in a 3840 × 2160 frame, then trimmed to the stills.
        XCTAssertEqual(placed.size.width, 3840, accuracy: 2)
        XCTAssertLessThanOrEqual(placed.size.height, 2160)
    }

    // MARK: - Laying angles out

    private let upright: CGFloat = 9.0 / 16.0, sideways: CGFloat = 16.0 / 9.0

    /// Every frame keeps its angle's shape, stays inside the video, and no two overlap.
    private func assertSound(_ frames: [CGRect], _ aspects: [CGFloat], in size: CGSize,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(frames.count, aspects.count, file: file, line: line)
        let video = CGRect(origin: .zero, size: size).insetBy(dx: -0.01, dy: -0.01)
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(frame.width / frame.height, aspects[index], accuracy: 0.001, file: file, line: line)
            XCTAssertTrue(video.contains(frame), "\(frame) leaves the video", file: file, line: line)
            for other in frames[(index + 1)...] {
                XCTAssertFalse(frame.insetBy(dx: 0.01, dy: 0.01).intersects(other), file: file, line: line)
            }
        }
    }

    func testTwoUprightAnglesSitSideBySideAndTwoSidewaysOnesStack() {
        let square = CGSize(width: 1080, height: 1080)
        let sideBySide = StitchFrames.frames(aspects: [upright, upright], layout: .grid, in: square)
        assertSound(sideBySide, [upright, upright], in: square)
        XCTAssertEqual(sideBySide[0].minY, sideBySide[1].minY, accuracy: 0.01)

        let stacked = StitchFrames.frames(aspects: [sideways, sideways], layout: .grid, in: square)
        assertSound(stacked, [sideways, sideways], in: square)
        XCTAssertEqual(stacked[0].minX, stacked[1].minX, accuracy: 0.01)
    }

    func testEightAnglesOfMixedShapesAllFitInEveryShapeAndLayout() {
        let aspects = [sideways, upright, sideways, sideways, upright, 1, sideways, upright]
        for shape in StitchShape.allCases {
            for layout in StitchLayout.allCases {
                assertSound(StitchFrames.frames(aspects: aspects, layout: layout, in: shape.renderSize),
                            aspects, in: shape.renderSize)
            }
        }
    }

    func testTheHeroIsTheLargestAndTheStripGoesWhereItLeavesTheHeroBigger() {
        let tall = StitchShape.tall.renderSize
        let under = StitchFrames.frames(aspects: [upright, upright, upright], layout: .hero, in: tall)
        assertSound(under, [upright, upright, upright], in: tall)
        XCTAssertGreaterThan(under[0].width, under[1].width * 3)
        XCTAssertGreaterThanOrEqual(under[1].minY, under[0].maxY, "an upright hero in a tall video has its strip under it")

        let wide = StitchShape.wide.renderSize
        let beside = StitchFrames.frames(aspects: [upright, sideways, sideways], layout: .hero, in: wide)
        XCTAssertGreaterThanOrEqual(beside[1].minX, beside[0].maxX, "an upright hero in a wide video has its strip beside it")
    }

    func testTheShapeFollowsTheAngles() {
        XCTAssertEqual(StitchFrames.shape(for: [sideways], layout: .grid), .wide)
        XCTAssertEqual(StitchFrames.shape(for: [upright], layout: .grid), .tall)
        XCTAssertEqual(StitchFrames.shape(for: [upright, upright], layout: .grid), .square)
        XCTAssertEqual(StitchFrames.shape(for: [upright, upright], layout: .hero), .tall)
    }

    /// Two upright angles side by side are a little wider than a square:
    /// the video is trimmed to them and has no band above or below.
    func testTheVideoIsTrimmedToItsAngles() {
        for shape in StitchShape.allCases {
            for layout in StitchLayout.allCases {
                let video = StitchFrames.video(aspects: [upright, upright, sideways], layout: layout, shape: shape)
                let all = video.frames.dropFirst().reduce(video.frames[0]) { $0.union($1) }
                XCTAssertEqual(all.minX, 0, accuracy: 0.01)
                XCTAssertEqual(all.minY, 0, accuracy: 0.01)
                XCTAssertEqual(all.width, video.size.width, accuracy: 2)
                XCTAssertEqual(all.height, video.size.height, accuracy: 2)
            }
        }
        let pair = StitchFrames.video(aspects: [upright, upright], layout: .grid, shape: .square)
        XCTAssertEqual(pair.size, CGSize(width: 1080, height: 954))
    }

    func testQualitySizesTheSameVideo() {
        let standard = StitchFrames.video(aspects: [upright, upright], layout: .grid, shape: .square)
        let small = StitchFrames.video(aspects: [upright, upright], layout: .grid, shape: .square, quality: .small)
        let high = StitchFrames.video(aspects: [upright, upright], layout: .grid, shape: .square, quality: .high)
        XCTAssertEqual(small.size, CGSize(width: 720, height: 636))
        XCTAssertEqual(high.size, CGSize(width: 2160, height: 1906))
        XCTAssertEqual(small.frames[1].minX / small.size.width, standard.frames[1].minX / standard.size.width, accuracy: 0.001)
        XCTAssertGreaterThan(StitchFrames.estimatedBytes(size: high.size, seconds: 10),
                             3 * StitchFrames.estimatedBytes(size: standard.size, seconds: 10))
    }

    /// Original: the biggest angle in the frame keeps every pixel, none is enlarged.
    func testOriginalKeepsTheBiggestAngleAtItsOwnSize() {
        let pair = StitchFrames.video(aspects: [upright, upright], layout: .grid, shape: .square,
                                      quality: .original, longSides: [1920, 1920])
        XCTAssertEqual(pair.frames[0].height, 1920, accuracy: 1)
        XCTAssertEqual(pair.size.height, 1920)

        let hero = StitchFrames.video(aspects: [upright, upright], layout: .hero, shape: .tall,
                                      quality: .original, longSides: [3840, 1920])
        XCTAssertEqual(hero.frames[0].height, 3840, accuracy: 1, "the hero is the biggest: it sets the size")
        XCTAssertLessThan(hero.frames[1].height, 1920, "and the small angle is not enlarged")

        let eight = StitchFrames.video(aspects: Array(repeating: sideways, count: 8), layout: .grid, shape: .wide,
                                       quality: .original, longSides: Array(repeating: 3840, count: 8))
        XCTAssertLessThanOrEqual(max(eight.size.width, eight.size.height), 7680, "held to what an encoder takes")
    }

    func testTimeLeftComesFromThePaceOfTheRenderSoFar() throws {
        XCTAssertNil(StitchFrames.secondsLeft(elapsed: 1, progress: 0.5), "too early to know the pace")
        XCTAssertNil(StitchFrames.secondsLeft(elapsed: 10, progress: 0.01))
        XCTAssertEqual(try XCTUnwrap(StitchFrames.secondsLeft(elapsed: 10, progress: 0.25)), 30, accuracy: 0.001)
        XCTAssertNil(StitchFrames.secondsLeft(elapsed: 10, progress: 1))
    }

    func testAStitchedVideoIsNotAnAngleOfItsShot() {
        let name = CaptureFileName.stitched(stamp: "20261206-192333")
        XCTAssertTrue(ShotGrouping.shots(from: [file(name)]).isEmpty)
    }

    // MARK: - Stitching

    /// Two real clips, the second camera rolling 0.2 s after the first:
    /// the stitched video has the chosen shape and lasts as long as both were rolling.
    func testStitchingWritesOneVideoOfTheStretchEveryAngleWasRolling() async throws {
        let first = try await Self.movie(width: 128, height: 72, frames: 30)
        let second = try await Self.movie(width: 72, height: 128, frames: 30)
        let stitched = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryTests-\(UUID().uuidString).mov")
        addTeardownBlock { [first, second, stitched] in
            for url in [first, second, stitched] { try? FileManager.default.removeItem(at: url) }
        }
        let schedule = ShotSchedule(clips: [
            (ClipTimeline(points: [ClipSyncPoint(clipSeconds: 0, directorMillis: 5_000)]), 1),
            (ClipTimeline(points: [ClipSyncPoint(clipSeconds: 0, directorMillis: 5_200)]), 1),
        ])
        let heard = Locked<Double>(-1)
        try await ShotExporter.export(
            angles: [ShotExporter.Angle(asset: AVURLAsset(url: first), timing: schedule.angles[0]),
                     ShotExporter.Angle(asset: AVURLAsset(url: second), timing: schedule.angles[1])],
            layout: .hero, shape: .tall, quality: .small, audible: 0, to: stitched,
            progress: { heard.value = $0 })
        XCTAssertEqual(heard.value, 1, accuracy: 0.001, "the last thing the render reports is that it is done")

        let asset = AVURLAsset(url: stitched)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let size = try await XCTUnwrap(tracks.first).load(.naturalSize)
        XCTAssertEqual(size, StitchFrames.video(aspects: [128.0 / 72.0, 72.0 / 128.0], layout: .hero, shape: .tall,
                                              quality: .small).size)
        let length = try await asset.load(.duration).seconds
        XCTAssertEqual(length, 0.8, accuracy: 0.05)
    }

    /// A small real movie of `frames` frames at 30 a second.
    private static func movie(width: Int, height: Int, frames: Int) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryTests-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(video)
        XCTAssertTrue(writer.startWriting(), "\(String(describing: writer.error))")
        writer.startSession(atSourceTime: .zero)
        for index in 0..<frames {
            while !video.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            XCTAssertTrue(adaptor.append(try XCTUnwrap(buffer), withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)))
        }
        video.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: 30))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }

    func testAShotKnowsItsDate() {
        let zone = TimeZone(identifier: "America/Mexico_City")!
        let name = CaptureFileName.make(cameraName: "Drums", firedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                        timeZone: zone)
        let stamp = CaptureFileName.parts(of: name)?.stamp
        XCTAssertEqual(stamp.flatMap { CaptureFileName.date(ofStamp: $0, timeZone: zone) },
                       Date(timeIntervalSince1970: 1_800_000_000))
    }

    // MARK: - Placing angles on the shot's timeline

    private func timeline(firstFrameAt first: UInt64, clipSeconds: Double, lastFrameAt last: UInt64) -> ClipTimeline? {
        ClipTimeline(points: [ClipSyncPoint(clipSeconds: 0, directorMillis: first),
                              ClipSyncPoint(clipSeconds: clipSeconds, directorMillis: last)])
    }

    /// The numbers of a real shot: the second phone started 437 ms late.
    func testTheShotStartsWithTheFirstCameraAndALateCameraJoinsIt() {
        let schedule = ShotSchedule(clips: [
            (timeline(firstFrameAt: 16_523_861, clipSeconds: 299.1222, lastFrameAt: 16_822_982), 299.1222),
            (timeline(firstFrameAt: 16_524_298, clipSeconds: 298.7023, lastFrameAt: 16_823_002), 298.7023),
        ])
        XCTAssertEqual(schedule.angles[0].start, 0)
        XCTAssertEqual(schedule.angles[1].start, 0.437, accuracy: 1e-9)
        XCTAssertNil(schedule.clipSeconds(ofAngle: 1, atShotSeconds: 0.2), "the late camera has no picture yet")
        // One instant, 76.139 s into the shot, on both angles.
        XCTAssertEqual(schedule.clipSeconds(ofAngle: 0, atShotSeconds: 76.139) ?? 0, 76.1393, accuracy: 0.0005)
        XCTAssertEqual(schedule.clipSeconds(ofAngle: 1, atShotSeconds: 76.139) ?? 0, 75.7016, accuracy: 0.0005)
        XCTAssertEqual(schedule.duration, 299.141, accuracy: 0.001)
    }

    func testAnAngleFollowsItsOwnClock() {
        // This camera's clock runs fast: 10 clip seconds pass in 9.999 director seconds.
        let schedule = ShotSchedule(clips: [(timeline(firstFrameAt: 1_000, clipSeconds: 10, lastFrameAt: 10_999), 10)])
        XCTAssertEqual(schedule.angles[0].rate, 10 / 9.999, accuracy: 1e-12)
        XCTAssertEqual(schedule.duration, 9.999, accuracy: 1e-9)
    }

    func testAnAngleThatStoppedEarlyGoesBlank() {
        let schedule = ShotSchedule(clips: [
            (timeline(firstFrameAt: 0, clipSeconds: 10, lastFrameAt: 10_000), 10),
            (timeline(firstFrameAt: 0, clipSeconds: 4, lastFrameAt: 4_000), 4),
        ])
        XCTAssertNotNil(schedule.clipSeconds(ofAngle: 1, atShotSeconds: 3.9))
        XCTAssertNil(schedule.clipSeconds(ofAngle: 1, atShotSeconds: 4.1))
        XCTAssertEqual(schedule.duration, 10)
    }

    func testAClipWithoutSyncPointsPlaysFromTheStartOfTheShot() {
        let schedule = ShotSchedule(clips: [
            (timeline(firstFrameAt: 5_000, clipSeconds: 10, lastFrameAt: 15_000), 10),
            (nil, 8),
        ])
        XCTAssertEqual(schedule.angles[1], ShotSchedule.Angle(start: 0, rate: 1, duration: 8))
        XCTAssertEqual(schedule.clipSeconds(ofAngle: 1, atShotSeconds: 2), 2)
    }
}
