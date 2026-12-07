//
//  TakesTests.swift
//  RemoteShutterTests
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import XCTest
@testable import RemoteShutter

final class TakesTests: XCTestCase {

    // MARK: - Grouping clips into takes

    private func file(_ name: String) -> (fileName: String, assetIdentifier: String) {
        (name, "asset-\(name)")
    }

    func testClipsShotInTheSameSecondAreOneTake() {
        let takes = TakeGrouping.takes(from: [
            file("RS_Drums_20261125-214103_b4cf3ac2"),
            file("RS_Guitar_20261125-214103_0a1b2c3d"),
        ])
        XCTAssertEqual(takes.map(\.stamp), ["20261125-214103"])
        XCTAssertEqual(takes.first?.clips.map(\.cameraName), ["Drums", "Guitar"])
        XCTAssertEqual(takes.first?.clips.first?.assetIdentifier, "asset-RS_Drums_20261125-214103_b4cf3ac2")
    }

    func testTheNewestTakeComesFirst() {
        let takes = TakeGrouping.takes(from: [
            file("RS_Drums_20261125-214103_b4cf3ac2"),
            file("RS_Drums_20261201-090000_11111111"),
            file("RS_Drums_20261125-220000_22222222"),
        ])
        XCTAssertEqual(takes.map(\.stamp), ["20261201-090000", "20261125-220000", "20261125-214103"])
    }

    /// A camera and a director on one iCloud account both keep the clip.
    func testTheSameFileTwiceIsOneAngle() {
        let takes = TakeGrouping.takes(from: [
            ("RS_Drums_20261125-214103_b4cf3ac2", "the director's copy"),
            ("RS_Drums_20261125-214103_b4cf3ac2", "the camera's copy"),
        ])
        XCTAssertEqual(takes.first?.clips.count, 1)
    }

    func testFilesTheAppDidNotNameAreLeftOut() {
        let takes = TakeGrouping.takes(from: [
            file("IMG_0042"), file("RS_only-two_parts"), file("holiday"),
            // An older version's name: four fields, no date in the third.
            file("RS_26d149b8_9f89874b_1"),
        ])
        XCTAssertTrue(takes.isEmpty)
    }

    // MARK: - Laying angles out

    func testWideClipsStackOnAnUprightPhoneAndUprightClipsSitSideBySide() {
        let phone = CGSize(width: 390, height: 600)
        XCTAssertEqual(TakeGrid.columns(for: 2, in: phone, tileAspect: 16.0 / 9.0), 1)
        XCTAssertEqual(TakeGrid.columns(for: 2, in: phone, tileAspect: 9.0 / 16.0), 2)
    }

    func testEightWideAnglesOnAPhoneOnItsSide() {
        XCTAssertEqual(TakeGrid.columns(for: 8, in: CGSize(width: 900, height: 340), tileAspect: 16.0 / 9.0), 4)
        XCTAssertEqual(TakeGrid.columns(for: 1, in: CGSize(width: 800, height: 340), tileAspect: 16.0 / 9.0), 1)
    }

    func testATakeKnowsItsDate() {
        let zone = TimeZone(identifier: "America/Mexico_City")!
        let name = CaptureFileName.make(cameraName: "Drums", firedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                        timeZone: zone)
        let stamp = CaptureFileName.parts(of: name)?.stamp
        XCTAssertEqual(stamp.flatMap { CaptureFileName.date(ofStamp: $0, timeZone: zone) },
                       Date(timeIntervalSince1970: 1_800_000_000))
    }

    // MARK: - Placing angles on the take's timeline

    private func timeline(firstFrameAt first: UInt64, clipSeconds: Double, lastFrameAt last: UInt64) -> ClipTimeline? {
        ClipTimeline(points: [ClipSyncPoint(clipSeconds: 0, directorMillis: first),
                              ClipSyncPoint(clipSeconds: clipSeconds, directorMillis: last)])
    }

    /// The numbers of a real take: the second phone started 437 ms late.
    func testTheTakeStartsWithTheFirstCameraAndALateCameraJoinsIt() {
        let schedule = TakeSchedule(clips: [
            (timeline(firstFrameAt: 16_523_861, clipSeconds: 299.1222, lastFrameAt: 16_822_982), 299.1222),
            (timeline(firstFrameAt: 16_524_298, clipSeconds: 298.7023, lastFrameAt: 16_823_002), 298.7023),
        ])
        XCTAssertEqual(schedule.angles[0].start, 0)
        XCTAssertEqual(schedule.angles[1].start, 0.437, accuracy: 1e-9)
        XCTAssertNil(schedule.clipSeconds(ofAngle: 1, atTakeSeconds: 0.2), "the late camera has no picture yet")
        // One instant, 76.139 s into the take, on both angles.
        XCTAssertEqual(schedule.clipSeconds(ofAngle: 0, atTakeSeconds: 76.139) ?? 0, 76.1393, accuracy: 0.0005)
        XCTAssertEqual(schedule.clipSeconds(ofAngle: 1, atTakeSeconds: 76.139) ?? 0, 75.7016, accuracy: 0.0005)
        XCTAssertEqual(schedule.duration, 299.141, accuracy: 0.001)
    }

    func testAnAngleFollowsItsOwnClock() {
        // This camera's clock runs fast: 10 clip seconds pass in 9.999 director seconds.
        let schedule = TakeSchedule(clips: [(timeline(firstFrameAt: 1_000, clipSeconds: 10, lastFrameAt: 10_999), 10)])
        XCTAssertEqual(schedule.angles[0].rate, 10 / 9.999, accuracy: 1e-12)
        XCTAssertEqual(schedule.duration, 9.999, accuracy: 1e-9)
    }

    func testAnAngleThatStoppedEarlyGoesBlank() {
        let schedule = TakeSchedule(clips: [
            (timeline(firstFrameAt: 0, clipSeconds: 10, lastFrameAt: 10_000), 10),
            (timeline(firstFrameAt: 0, clipSeconds: 4, lastFrameAt: 4_000), 4),
        ])
        XCTAssertNotNil(schedule.clipSeconds(ofAngle: 1, atTakeSeconds: 3.9))
        XCTAssertNil(schedule.clipSeconds(ofAngle: 1, atTakeSeconds: 4.1))
        XCTAssertEqual(schedule.duration, 10)
    }

    func testAClipWithoutSyncPointsPlaysFromTheStartOfTheTake() {
        let schedule = TakeSchedule(clips: [
            (timeline(firstFrameAt: 5_000, clipSeconds: 10, lastFrameAt: 15_000), 10),
            (nil, 8),
        ])
        XCTAssertEqual(schedule.angles[1], TakeSchedule.Angle(start: 0, rate: 1, duration: 8))
        XCTAssertEqual(schedule.clipSeconds(ofAngle: 1, atTakeSeconds: 2), 2)
    }
}
