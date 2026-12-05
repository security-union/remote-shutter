//
//  CaptureSyncMetadataTests.swift
//  RemoteShutterTests
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import RemoteShutter

final class CaptureSyncMetadataTests: XCTestCase {

    private let sample = CaptureSyncMetadata(
        sessionID: "6BB65B12-30A4-4A5C-9F41-000000000001",
        captureID: "D0E1F2A3-1111-2222-3333-000000000002",
        cameraIndex: 3,
        anchorMillis: 1_754_800_000_123,
        clockOffsetMillis: -42,
        roundTripMillis: 11,
        fileName: "RS_Drums-03_20261125-214103_d0e1",
        firedAtUnixMillis: 1_795_668_063_000
    )

    // MARK: - The file name (CaptureFileName)

    /// 2026-11-25 21:41:03 in Denver, the instant every name test fires at.
    private let firedAt = Date(timeIntervalSince1970: 1_795_668_063)
    private let denver = TimeZone(identifier: "America/Denver")!

    private func name(_ cameraName: String, slot: Int = 2,
                      captureID: String = "B4CF3AC2-1111-2222-3333-000000000002") -> String {
        CaptureFileName.make(cameraName: cameraName, slot: slot, firedAt: firedAt,
                             timeZone: denver, captureID: captureID)
    }

    func testNameIsMarkCameraSlotDateTimeAndShotID() {
        XCTAssertEqual(name("Guitar"), "RS_Guitar-02_20261125-214103_b4cf")
    }

    /// The date and time is the director's wall clock, in the director's zone.
    func testNameUsesTheGivenTimeZone() {
        let utc = CaptureFileName.make(cameraName: "Guitar", slot: 2, firedAt: firedAt,
                                       timeZone: TimeZone(identifier: "UTC")!, captureID: "b4cf")
        XCTAssertEqual(utc, "RS_Guitar-02_20261126-044103_b4cf")
    }

    /// Two cameras with one name differ by slot, and slot 10 sorts after slot 2.
    func testSlotIsTwoDigits() {
        XCTAssertEqual(name("iPhone", slot: 1), "RS_iPhone-01_20261125-214103_b4cf")
        XCTAssertEqual(name("iPhone", slot: 10), "RS_iPhone-10_20261125-214103_b4cf")
        XCTAssertLessThan(name("iPhone", slot: 2), name("iPhone", slot: 10))
    }

    /// The fields never move: a name with nothing usable in it is still a name.
    func testAnUnusableCameraNameBecomesCamera() {
        XCTAssertEqual(name(" /:* "), "RS_Camera-02_20261125-214103_b4cf")
        XCTAssertEqual(name(""), "RS_Camera-02_20261125-214103_b4cf")
    }

    func testCameraNameIsMadeFilenameSafe() {
        XCTAssertEqual(name("Drum Kit (left)"), "RS_Drum-Kit-left-02_20261125-214103_b4cf")
        XCTAssertEqual(CaptureFileName.component("iPhone"), "iPhone")
        XCTAssertEqual(CaptureFileName.component("Dario's iPhone 6s"), "Dario-s-iPhone-6s")
        XCTAssertEqual(CaptureFileName.component("--Stage / Left--"), "Stage-Left")
        XCTAssertEqual(CaptureFileName.component("Cámara 2"), "Cámara-2")
        XCTAssertEqual(CaptureFileName.component("under_score"), "under-score",
                       "the underscore separates fields, so a name never carries one")
    }

    /// One angle's shots sort in shooting order.
    func testLaterShotsSortAfterEarlierOnes() {
        let later = CaptureFileName.make(cameraName: "Guitar", slot: 2,
                                         firedAt: firedAt.addingTimeInterval(1),
                                         timeZone: denver, captureID: "0000")
        XCTAssertLessThan(name("Guitar", captureID: "ffff"), later)
    }

    func testEveryNameMadeIsValid() {
        for cameraName in ["Guitar", "Drum Kit (left)", "Cámara 2", "", "../../etc",
                           String(repeating: "long name ", count: 20)] {
            XCTAssertTrue(CaptureFileName.isValid(name(cameraName)), name(cameraName))
        }
    }

    /// What the camera refuses to write: anything that is not a plain name.
    func testNamesThatAreNotPlainAreInvalid() {
        for bad in ["", "Guitar-02_20261125-214103_b4cf", "RS_../escape", "RS_a/b",
                    "RS_name.mov", "RS_with space", "RS_" + String(repeating: "x", count: 200)] {
            XCTAssertFalse(CaptureFileName.isValid(bad), bad)
        }
    }

    func testExtensionsFollowTheMedia() {
        XCTAssertEqual(sample.videoFilename(), "RS_Drums-03_20261125-214103_d0e1.mov")
        XCTAssertEqual(sample.photoFilename(isHEIC: true), "RS_Drums-03_20261125-214103_d0e1.heic")
        XCTAssertEqual(sample.photoFilename(isHEIC: false), "RS_Drums-03_20261125-214103_d0e1.jpg")
    }

    // MARK: - Rig slots

    func testASlotIsKeptWhenOthersLeaveAndGivenBackOnReturn() {
        var slots = RigSlots<String>()
        XCTAssertEqual(slots.slot(for: "guitar"), 1)
        XCTAssertEqual(slots.slot(for: "drums"), 2)
        XCTAssertEqual(slots.slot(for: "keys"), 3)
        // Guitar leaves the rig: nothing here forgets it, and nobody moves up.
        XCTAssertEqual(slots.slot(for: "keys"), 3)
        XCTAssertEqual(slots.slot(for: "guitar"), 1)
        XCTAssertEqual(slots.slot(for: "bass"), 4)
    }

    func testJSONRoundTrip() {
        guard let json = sample.jsonString() else {
            return XCTFail("expected JSON encoding to succeed")
        }
        XCTAssertEqual(CaptureSyncMetadata.fromJSONString(json), sample)
    }

    func testJSONIsDeterministic() {
        XCTAssertEqual(sample.jsonString(), sample.jsonString())
    }

    /// The alignment key rides in UserComment as opaque JSON; the EXIF capture
    /// date is the camera's WALL clock (a real recent date), never the
    /// monotonic-uptime anchor — which would land photos in ~1970.
    func testStampedExifDateIsWallClockNotTheMonotonicAnchor() throws {
        let png = try makeTinyPNG()
        // A 2025 wall-clock instant; the sample's anchorMillis (~1.7e12 ms of
        // uptime, i.e. ~55000 years) would parse to a nonsense EXIF date.
        let capturedAt = Date(timeIntervalSince1970: 1_754_800_000.250)
        let stamped = sample.stamped(png, capturedAt: capturedAt)

        let source = try XCTUnwrap(CGImageSourceCreateWithData(stamped as CFData, nil))
        let props = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary] as? [CFString: Any])

        // "yyyy:MM:dd HH:mm:ss" — assert the year is the capturedAt year in the
        // formatter's own zone (timezone-robust: we don't hard-code HH:mm:ss).
        let dateString = try XCTUnwrap(exif[kCGImagePropertyExifDateTimeOriginal] as? String)
        let year = Int(dateString.prefix(4))
        XCTAssertEqual(year, 2025, "EXIF DateTimeOriginal must be the wall clock, got \(dateString)")
        XCTAssertEqual(exif[kCGImagePropertyExifSubsecTimeOriginal] as? String, "250")

        // The anchor is present, but only inside the opaque UserComment JSON.
        let userComment = try XCTUnwrap(exif[kCGImagePropertyExifUserComment] as? String)
        let decoded = try XCTUnwrap(CaptureSyncMetadata.fromJSONString(userComment))
        XCTAssertEqual(decoded.anchorMillis, sample.anchorMillis)
    }

    /// A 1×1 PNG, enough for CGImageSource to round-trip through the stamper.
    private func makeTinyPNG() throws -> Data {
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil))
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(ctx.makeImage())
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    func testQuickTimeItemsCarryAnchorAndIDs() {
        let items = sample.quickTimeMetadataItems()
        XCTAssertEqual(items.count, 5)

        func value(for key: String) -> Any? {
            items.first { ($0.key as? String) == key }?.value
        }
        // The director's instant rides inside the clip, so the angles of a
        // shot can be matched after the files are renamed.
        XCTAssertEqual(
            (value(for: CaptureSyncMetadata.QuickTimeKey.firedAt) as? NSNumber)?.uint64Value,
            sample.firedAtUnixMillis)
        XCTAssertEqual(
            (value(for: CaptureSyncMetadata.QuickTimeKey.anchor) as? NSNumber)?.uint64Value,
            sample.anchorMillis)
        XCTAssertEqual(
            value(for: CaptureSyncMetadata.QuickTimeKey.capture) as? String,
            sample.captureID)
        XCTAssertEqual(
            value(for: CaptureSyncMetadata.QuickTimeKey.session) as? String,
            sample.sessionID)
        XCTAssertEqual(
            (value(for: CaptureSyncMetadata.QuickTimeKey.offset) as? NSNumber)?.int64Value,
            sample.clockOffsetMillis)
        for item in items {
            XCTAssertEqual(item.keySpace, .quickTimeMetadata)
            XCTAssertNotNil(item.identifier)
        }
    }

    /// The wire capability appended for multicam must default to false for
    /// legacy peers (absent field) — PR0 ships it inert.
    func testCapabilitiesDefaultToNoMulticam() {
        let resp = RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: nil,
            currentCamera: .back, currentLens: .wideAngle,
            currentZoom: 1.0, error: nil)
        XCTAssertFalse(resp.supportsMulticam)
    }
}

/// The runtime-error classification: one error is transient, a repeat inside
/// the window convicts the current device (it is then marked failed and every
/// selection surface skips it via the descriptor's `isSuspended`).
final class CaptureErrorStrikesTests: XCTestCase {

    func testSingleErrorIsTransient() {
        let verdict = CaptureErrorStrikes.record([], now: 100)
        XCTAssertFalse(verdict.deterministic)
        XCTAssertEqual(verdict.strikes, [100])
    }

    func testRepeatWithinWindowIsDeterministic() {
        var state = CaptureErrorStrikes.record([], now: 100)
        state = CaptureErrorStrikes.record(state.strikes, now: 100.016) // the -666 loop cadence
        XCTAssertTrue(state.deterministic)
    }

    func testErrorsSpacedBeyondTheWindowStayTransient() {
        var state = CaptureErrorStrikes.record([], now: 100)
        state = CaptureErrorStrikes.record(state.strikes, now: 100 + CaptureErrorStrikes.window + 1)
        XCTAssertFalse(state.deterministic, "isolated errors hours apart must never convict a device")
        XCTAssertEqual(state.strikes.count, 1, "stale strikes are dropped")
    }
}
