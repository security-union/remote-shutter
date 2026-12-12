//
//  MulticamViewModelTests.swift
//  RemoteShutterTests
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

import MPCCompat
import Stormo
import XCTest
import SwiftUI
@testable import RemoteShutter

final class MulticamViewModelTests: XCTestCase {

    private let camA = MCPeerID(displayName: "CameraA")
    private let camB = MCPeerID(displayName: "CameraB")

    private func info(_ peer: MCPeerID, status: CameraLink.Status = .linked,
                      focused: Bool = false, canFlipCamera: Bool = false,
                      supportsFocusPoint: Bool = false, hasTorch: Bool = false,
                      zoomFactor: CGFloat = 1.0, maxZoomFactor: CGFloat = 10.0,
                      zoomStops: [CGFloat] = [1.0], wideAngleZoomFactor: CGFloat = 1.0,
                      torchOn: Bool = false, flashOn: Bool = false,
                      cameraDevices: [RemoteCmd.CameraDeviceEntry] = [],
                      activeDeviceID: String? = nil,
                      inFlight: Set<RemoteShutter_CommandAction> = [],
                      exposure: ExposureState? = nil) -> MulticamLaneInfo {
        MulticamLaneInfo(peerID: peer, displayName: peer.displayName,
                         status: status, isFocused: focused, clockOffsetMillis: nil,
                         captureOutcome: nil, isRecording: false, recordingElapsedMillis: nil,
                         needsQualityRematch: false,
                         collection: .idle, canFlipCamera: canFlipCamera,
                         cameraDevices: cameraDevices, activeDeviceID: activeDeviceID,
                         supportsFocusPoint: supportsFocusPoint, hasTorch: hasTorch,
                         zoomFactor: zoomFactor, maxZoomFactor: maxZoomFactor,
                         zoomStops: zoomStops, wideAngleZoomFactor: wideAngleZoomFactor,
                         torchOn: torchOn, flashOn: flashOn, inFlight: inFlight, exposure: exposure)
    }

    /// Two gates, both of which must be open: the person turned the EXPOSURE
    /// tile on, and the focused camera reports a block. A camera that reports
    /// none shows nothing, whatever the tile says.
    func testExposureControlsNeedBothTheTileAndTheCamera() {
        let vm = MulticamViewModel()
        let manual = ExposureState(
            mode: .manual, bias: 0, minBias: -8, maxBias: 8, targetOffset: 0, supportsManual: true,
            durationSeconds: 1.0 / 60, iso: 200, minDurationSeconds: 1.0 / 8000, maxDurationSeconds: 1,
            minISO: 32, maxISO: 3200, maxFrameDurationSeconds: 1.0 / 30)

        _ = vm.apply([info(camA, focused: true, exposure: manual)])
        XCTAssertFalse(vm.showsExposureControls, "the tile is off by default")

        var rig = RigSettingsSnapshot()
        rig.exposureControlsOn = true
        vm.rigSettings = rig
        XCTAssertTrue(vm.showsExposureControls)
        XCTAssertEqual(vm.focusedExposure?.mode, .manual)

        _ = vm.apply([info(camA, focused: true, exposure: nil)])
        XCTAssertFalse(vm.showsExposureControls, "no block, no controls, whatever the tile says")

        // Grid mode drives no single camera, so per-camera controls hide.
        _ = vm.apply([info(camA, focused: true, exposure: manual)])
        vm.displayMode = .grid
        XCTAssertFalse(vm.showsExposureControls)
    }

    /// The shutter is a broadcast: cameras present is enough — focus is
    /// presentation and must never gate firing.
    func testShutterNeedsCamerasNotFocus() {
        let vm = MulticamViewModel()
        XCTAssertFalse(vm.canFire, "no cameras, nothing to fire")

        _ = vm.apply([info(camA)]) // present but NOT focused
        XCTAssertTrue(vm.canFire, "an unfocused rig still fires")

        vm.isCapturing = true
        XCTAssertFalse(vm.canFire, "never mid-capture")
    }

    func testApplyAddsLanesAndReportsCreated() {
        let vm = MulticamViewModel()
        let created = vm.apply([info(camA, focused: true), info(camB)])
        XCTAssertEqual(vm.lanes.map(\.peerID), [camA, camB])
        XCTAssertEqual(created.map(\.peerID), [camA, camB])
    }

    func testApplyPreservesExistingLaneInstances() {
        let vm = MulticamViewModel()
        vm.apply([info(camA, focused: true), info(camB)])
        let laneABefore = vm.lane(for: camA)

        // Second apply changes only status; the CameraLane (and its live
        // frames/receiver) must be the same instance, not rebuilt.
        let created = vm.apply([info(camA, status: .reconnecting, focused: true), info(camB)])
        XCTAssertTrue(created.isEmpty, "no new lanes should be created")
        XCTAssertTrue(vm.lane(for: camA) === laneABefore)
        XCTAssertEqual(vm.lane(for: camA)?.status, .reconnecting)
    }

    func testApplyDropsGoneLanes() {
        let vm = MulticamViewModel()
        vm.apply([info(camA, focused: true), info(camB)])
        vm.apply([info(camA, focused: true)])
        XCTAssertEqual(vm.lanes.map(\.peerID), [camA])
        XCTAssertNil(vm.lane(for: camB))
    }

    func testFocusedAndOtherLanesPartition() {
        let vm = MulticamViewModel()
        vm.apply([info(camA, focused: true), info(camB)])
        XCTAssertEqual(vm.focusedLane?.peerID, camA)
        XCTAssertEqual(vm.otherLanes.map(\.peerID), [camB])

        // Refocusing moves the partition without rebuilding lanes.
        vm.apply([info(camA), info(camB, focused: true)])
        XCTAssertEqual(vm.focusedLane?.peerID, camB)
        XCTAssertEqual(vm.otherLanes.map(\.peerID), [camA])
    }

    func testFocusedCameraCanFlipMirrorsTheOneToOneRule() {
        let vm = MulticamViewModel()

        // Focused and linked → live, regardless of advertised positions (the
        // ungated 1:1 rule; the button read as disabled on device when this was
        // gated on both-positions capabilities).
        vm.apply([info(camA, focused: true, canFlipCamera: false), info(camB)])
        XCTAssertTrue(vm.focusedCameraCanFlip)

        // Focused but reconnecting → suppressed until it is linked again.
        vm.apply([info(camA, status: .reconnecting, focused: true, canFlipCamera: true)])
        XCTAssertFalse(vm.focusedCameraCanFlip)

        // No camera focused → nothing to flip.
        vm.apply([info(camA, canFlipCamera: true)])
        XCTAssertFalse(vm.focusedCameraCanFlip)

        // Linked but recording → suppressed, mirroring the monitor.
        vm.apply([info(camA, focused: true, canFlipCamera: true)])
        vm.isRecording = true
        XCTAssertFalse(vm.focusedCameraCanFlip)
    }

    func testFocusedZoomPillSwapsRangeWithFocusAndHidesWhenDegenerate() {
        let vm = MulticamViewModel()
        // Camera A: real range 1–6; Camera B: a wider 2–8 on a 2× wide-angle.
        vm.apply([info(camA, focused: true, zoomFactor: 3, maxZoomFactor: 6,
                       zoomStops: [1, 2], wideAngleZoomFactor: 1),
                  info(camB, zoomFactor: 4, maxZoomFactor: 8,
                       zoomStops: [2, 4], wideAngleZoomFactor: 2)])

        XCTAssertTrue(vm.showsFocusedZoomPill)
        XCTAssertEqual(vm.focusedZoomFactor, 3)
        XCTAssertEqual(vm.focusedZoomScale.maxZoom, 6)

        // Refocusing swaps the displayed range to camera B's.
        vm.apply([info(camA, zoomFactor: 3, maxZoomFactor: 6, zoomStops: [1, 2]),
                  info(camB, focused: true, zoomFactor: 4, maxZoomFactor: 8,
                       zoomStops: [2, 4], wideAngleZoomFactor: 2)])
        XCTAssertEqual(vm.focusedZoomFactor, 4)
        XCTAssertEqual(vm.focusedZoomScale.maxZoom, 8)

        // A fixed-focal-length camera (max == min) → the pill hides, like 1:1.
        vm.apply([info(camA, focused: true, zoomFactor: 1, maxZoomFactor: 1, zoomStops: [1])])
        XCTAssertFalse(vm.showsFocusedZoomPill)
    }

    /// The torch glyph shows only in focus mode, and only when the focused
    /// camera's current device has a torch — the grid has no "current" camera
    /// to drive, and a torchless (front) camera must not offer a dead control.
    func testTorchButtonShowsOnlyInFocusModeWhenFocusedCameraHasTorch() {
        let vm = MulticamViewModel()

        // Focused camera has a torch, focus mode → shown.
        vm.apply([info(camA, focused: true, hasTorch: true), info(camB)])
        XCTAssertTrue(vm.showsTorchButton)

        // Grid (collage) mode → hidden, torch or not.
        vm.displayMode = .grid
        XCTAssertFalse(vm.showsTorchButton)
        vm.displayMode = .focus

        // Refocusing onto a torchless camera → hidden.
        vm.apply([info(camA, hasTorch: true), info(camB, focused: true, hasTorch: false)])
        XCTAssertFalse(vm.showsTorchButton)

        // No focused lane (or capabilities not in yet) → hidden.
        vm.apply([info(camA, hasTorch: true)])
        XCTAssertFalse(vm.showsTorchButton)
    }

    /// The last leg of the caps→controls chain: applying a lane snapshot that
    /// (only) gained a torch must publish the view model — that's what makes
    /// SwiftUI re-run the chrome and re-evaluate `showsTorchButton`. Pins the
    /// first-render race where capabilities arrive after the screen is up.
    func testApplyingTorchBearingCapsPublishesAndFlipsTheButton() {
        let vm = MulticamViewModel()
        vm.apply([info(camA, focused: true, hasTorch: false)]) // pre-caps render
        XCTAssertFalse(vm.showsTorchButton)

        var published = false
        let sub = vm.objectWillChange.sink { published = true }
        defer { sub.cancel() }

        // The caps-bearing snapshot arrives; nothing else about the lane changed.
        vm.apply([info(camA, focused: true, hasTorch: true)])
        XCTAssertTrue(published, "apply must publish so the chrome re-renders")
        XCTAssertTrue(vm.showsTorchButton)
    }

    func testFocusedControlStateDerivesFromTheFocusedLane() {
        let vm = MulticamViewModel()
        vm.apply([info(camA, focused: true, torchOn: true, flashOn: false), info(camB)])

        XCTAssertTrue(vm.focusedControlsEnabled)
        XCTAssertTrue(vm.focusedTorchOn)
        XCTAssertFalse(vm.focusedFlashOn)
        XCTAssertEqual(vm.focusedLinkState, .live)
        // Photo mode → flash available; video mode → not.
        vm.mode = .photo
        XCTAssertTrue(vm.focusedFlashEnabled)
        vm.mode = .video
        XCTAssertFalse(vm.focusedFlashEnabled)

        // Reconnecting focus → controls off, chip shows reconnecting.
        vm.apply([info(camA, status: .reconnecting, focused: true)])
        XCTAssertFalse(vm.focusedControlsEnabled)
        XCTAssertEqual(vm.focusedLinkState, .reconnecting)
    }

    // MARK: - Camera switch control (a phone flips, a Mac picks a device)

    private func device(_ id: String, suspended: Bool = false, active: Bool = false) -> RemoteCmd.CameraDeviceEntry {
        RemoteCmd.CameraDeviceEntry(uniqueID: id, localizedName: id, positionRaw: 0,
                                    isActive: active, isSuspended: suspended, info: nil)
    }

    /// The one rule: no list → flip (a phone); one camera → nothing to switch;
    /// two healthy → flip; three, or any suspended → a menu that can show it.
    func testSwitchControlDerivesFromTheAdvertisedDeviceList() {
        XCTAssertEqual(CameraSwitchControl.forDevices([]), .flipButton)
        XCTAssertEqual(CameraSwitchControl.forDevices([device("a")]), .hidden)
        XCTAssertEqual(CameraSwitchControl.forDevices([device("a"), device("b")]), .flipButton)
        XCTAssertEqual(CameraSwitchControl.forDevices([device("a"), device("b", suspended: true)]), .deviceMenu)
        XCTAssertEqual(CameraSwitchControl.forDevices([device("a"), device("b"), device("c")]), .deviceMenu)
    }

    /// The focused chrome shows the focused lane's control and its devices.
    func testFocusedSwitchControlFollowsTheFocusedLane() {
        let vm = MulticamViewModel()
        XCTAssertEqual(vm.focusedSwitchControl, .flipButton, "no lane: the phone default")

        let mac = [device("builtin", active: true), device("continuity"), device("usb")]
        _ = vm.apply([info(camA, focused: true, cameraDevices: mac, activeDeviceID: "builtin"),
                      info(camB, cameraDevices: [device("back"), device("front")], activeDeviceID: "back")])
        XCTAssertEqual(vm.focusedSwitchControl, .deviceMenu)
        XCTAssertEqual(vm.focusedCameraDevices.map(\.uniqueID), ["builtin", "continuity", "usb"])
        XCTAssertEqual(vm.focusedActiveDeviceID, "builtin")

        _ = vm.apply([info(camA, cameraDevices: mac, activeDeviceID: "builtin"),
                      info(camB, focused: true, cameraDevices: [device("back"), device("front")], activeDeviceID: "back")])
        XCTAssertEqual(vm.focusedSwitchControl, .flipButton)
        XCTAssertEqual(vm.focusedActiveDeviceID, "back")
    }

    // MARK: - Portrait

    func testPortraitSegmentShowsOnlyWhenTheRigCanTakeIt() {
        XCTAssertEqual(MulticamViewModel.modes(portraitAvailable: false), [.photo, .video])
        XCTAssertEqual(MulticamViewModel.modes(portraitAvailable: true), [.photo, .portrait, .video])
    }

    /// The tab disappearing under a Portrait selection falls back to Photo.
    func testLosingPortraitFallsBackToPhoto() {
        let vm = MulticamViewModel()
        var settings = RigSettingsSnapshot()
        settings.portraitAvailable = true
        vm.rigSettings = settings
        vm.mode = .portrait

        settings.portraitAvailable = false
        vm.rigSettings = settings

        XCTAssertEqual(vm.mode, .photo)
    }

    /// The aperture ruler shows in Portrait mode only, and only when the rig
    /// reports Portrait with a shared range. Zoom then takes the column width.
    func testApertureRulerShowsOnlyInPortraitWithAReport() {
        let vm = MulticamViewModel()
        var settings = RigSettingsSnapshot()
        settings.portraitAvailable = true
        settings.portrait = RigPortraitReport(states: [PortraitState(aperture: 4.5, minAperture: 1.4, maxAperture: 16)])
        vm.rigSettings = settings

        vm.mode = .photo
        XCTAssertNil(vm.portraitAperture, "Photo mode has no blur to set")
        XCTAssertFalse(vm.showsColumnRulers)

        vm.mode = .portrait
        XCTAssertEqual(vm.portraitAperture?.aperture, 4.5)
        XCTAssertTrue(vm.showsColumnRulers)

        vm.displayMode = .grid
        XCTAssertNotNil(vm.portraitAperture, "a rig setting, so it stays in the grid")

        settings.portrait = nil
        vm.rigSettings = settings
        XCTAssertNil(vm.portraitAperture, "no report, no ruler")
    }

    /// The f-stop ruler: ⅓-stop clicks over the camera's range, the full
    /// stops drawn tall, photography's names on the readout.
    func testApertureRulerClicksInThirdStopsWithFullStopsTall() {
        let track = ApertureStops.track(min: 1.4, max: 16)
        XCTAssertEqual(track.mapping, .log2)
        XCTAssertEqual(track.detents, .stepped)
        XCTAssertEqual(track.minValue, 1.4, accuracy: 1e-6)
        XCTAssertEqual(track.maxValue, 16, accuracy: 1e-6)
        XCTAssertEqual(track.majorStops.map(ApertureStops.label),
                       ["f/1.4", "f/2", "f/2.8", "f/4", "f/5.6", "f/8", "f/11", "f/16"])
        XCTAssertEqual(track.stops.count, 22, "⅓ stops from f/1.4 to f/16")
        XCTAssertTrue(track.position(for: 2) < track.position(for: 8), "the more-blur end comes first")

        XCTAssertEqual(ApertureStops.label(4.5), "f/4.5", "the camera's default reads as itself")
        XCTAssertEqual(ApertureStops.label(pow(2, 13.0 / 6)), "f/4.5")
        XCTAssertEqual(ApertureStops.label(pow(2, 11.0 / 6)), "f/3.5")
        XCTAssertEqual(ApertureStops.label(1.7), "f/1.7", "off the grid reads as what it is")
        XCTAssertEqual(ApertureStops.nominal(pow(2, 2.5)), 5.6, accuracy: 1e-9, "the click is sent by its name")
        XCTAssertEqual(ApertureStops.nominal(1.7), 1.7, accuracy: 1e-9)
    }
}

/// The shared enablement rules both camera-control paths derive from.
final class FocusedCameraControlStateTests: XCTestCase {
    func testEnablementRules() {
        // Linked, photo, idle → everything on.
        let photo = FocusedCameraControlState(isLinked: true, isPhotoMode: true, isRecording: false)
        XCTAssertTrue(photo.flipEnabled)
        XCTAssertTrue(photo.torchEnabled)
        XCTAssertTrue(photo.flashEnabled)

        // Video mode → flash off; flip/torch stay on.
        let video = FocusedCameraControlState(isLinked: true, isPhotoMode: false, isRecording: false)
        XCTAssertFalse(video.flashEnabled)
        XCTAssertTrue(video.flipEnabled)
        XCTAssertTrue(video.torchEnabled)

        // Recording → flip and flash off; torch stays.
        let rec = FocusedCameraControlState(isLinked: true, isPhotoMode: true, isRecording: true)
        XCTAssertFalse(rec.flipEnabled)
        XCTAssertFalse(rec.flashEnabled)
        XCTAssertTrue(rec.torchEnabled)

        // Not linked → nothing.
        let off = FocusedCameraControlState(isLinked: false, isPhotoMode: true, isRecording: false)
        XCTAssertFalse(off.flipEnabled)
        XCTAssertFalse(off.torchEnabled)
        XCTAssertFalse(off.flashEnabled)
    }
}

/// The shared zoom math both paths derive from.
final class ZoomScaleSeedTests: XCTestCase {
    func testClampCapsAtFiveTimesWideAngle() {
        XCTAssertEqual(ZoomScaleSeed.clampMaxZoom(8, wideAngle: 1), 5)     // 5×1 ceiling
        XCTAssertEqual(ZoomScaleSeed.clampMaxZoom(8, wideAngle: 2), 8)     // 5×2 = 10, so 8 stands
        XCTAssertEqual(ZoomScaleSeed.clampMaxZoom(20, wideAngle: 2), 10)   // capped at 5×2
    }

    func testSeedReadsStopsWideAngleFactorAndClampedRange() {
        let info = RemoteCmd.CameraInfo(
            availableLenses: [.wideAngle], hasFlash: true, hasTorch: true,
            zoomCapabilities: [.wideAngle: RemoteCmd.ZoomRange(minZoom: 1, maxZoom: 8)],
            supportedResolutions: [.hd1080p], supportedFrameRates: [.fps30],
            resolutionFrameRates: [.hd1080p: [.fps30]], supportsHEIF: false, supportsHDR: false,
            zoomStops: [1, 2], wideAngleZoomFactor: 1)
        let caps = RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: info,
            currentCamera: .back, currentLens: .wideAngle, currentZoom: 3,
            supportsMulticam: true, error: nil)

        let seed = ZoomScaleSeed.seed(from: caps)
        XCTAssertEqual(seed?.zoomFactor, 3)
        XCTAssertEqual(seed?.zoomStops, [1, 2])
        XCTAssertEqual(seed?.wideAngleZoomFactor, 1)
        XCTAssertEqual(seed?.maxZoomFactor, 5, "range 1–8 clamps to the 5×wide ceiling")
    }

    func testSeedLeavesCeilingUnsetWhenNoRangeForCurrentLens() {
        let info = RemoteCmd.CameraInfo(
            availableLenses: [.wideAngle], hasFlash: false, hasTorch: false,
            zoomCapabilities: [:],   // no range advertised
            supportedResolutions: [.hd1080p], supportedFrameRates: [.fps30],
            resolutionFrameRates: [.hd1080p: [.fps30]], supportsHEIF: false, supportsHDR: false,
            zoomStops: [1], wideAngleZoomFactor: 1)
        let caps = RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: info,
            currentCamera: .back, currentLens: .wideAngle, currentZoom: 1,
            supportsMulticam: true, error: nil)
        XCTAssertNil(ZoomScaleSeed.seed(from: caps)?.maxZoomFactor)
    }
}

/// The genuinely-shared coordinator mechanics both actors adopt.
final class PeerSessionCoreTests: XCTestCase {
    func testOnFrameForwardingCopiesEveryField() {
        let peer = MCPeerID(displayName: "Cam")
        let frame = RemoteCmd.SendFrame(data: Data([9, 8, 7]), sender: nil,
                                        fps: 24, camPosition: .front, camOrientation: .landscapeLeft,
                                        codec: .hevc, sequenceNumber: 42)
        let onFrame = RemoteCmd.OnFrame(forwarding: frame, from: peer)
        XCTAssertEqual(onFrame.data, Data([9, 8, 7]))
        XCTAssertEqual(onFrame.peerId, peer)
        XCTAssertEqual(onFrame.fps, 24)
        XCTAssertEqual(onFrame.camPosition, .front)
        XCTAssertEqual(onFrame.camOrientation, .landscapeLeft)
        XCTAssertEqual(onFrame.codec, .hevc)
        XCTAssertEqual(onFrame.sequenceNumber, 42)
    }

    func testIsCompatibleMatchesDecideAndDefaultsTrueWithoutLocalVersion() {
        // A missing local version never blames the peer.
        if PeerAppCompatibility.localVersion == nil {
            XCTAssertTrue(PeerAppCompatibility.isCompatible(remoteShortVersion: "0.0"))
            return
        }
        // Otherwise it agrees with `decide` for a same-major and a cross-major peer.
        let local = PeerAppCompatibility.localVersion!
        for remote in ["\(local.major).0", "\(local.major + 1).0", nil] {
            let expected = PeerAppCompatibility.decide(local: local, remoteShortVersion: remote) == .compatible
            XCTAssertEqual(PeerAppCompatibility.isCompatible(remoteShortVersion: remote), expected,
                           "isCompatible must mirror decide for remote \(remote ?? "nil")")
        }
    }

    func testReconnectTickFiresAfterDelayAndNotWhenCancelled() async {
        let fired = expectation(description: "tick fired")
        PeerReconnect.scheduleTick(after: 0.02) { fired.fulfill() }
        await fulfillment(of: [fired], timeout: 1.0)

        let notFired = expectation(description: "cancelled tick never fires")
        notFired.isInverted = true
        let task = PeerReconnect.scheduleTick(after: 0.2) { notFired.fulfill() }
        task.cancel()
        await fulfillment(of: [notFired], timeout: 0.4)
    }
}

/// The tile badge coalesces capture + collection into exactly one status, on a
/// strict priority ladder — the fix for the overlapping-checks blob.
final class TileStatusTests: XCTestCase {
    private func resolve(_ status: CameraLink.Status = .linked,
                         capture: CaptureOutcome? = nil,
                         recording: Bool = false,
                         collection: CameraLink.LaneCollectionState = .idle,
                         rematch: Bool = false,
                         includeSuccess: Bool = true) -> TileStatus {
        TileStatus.resolve(status: status, captureOutcome: capture, isRecording: recording,
                           collection: collection, needsQualityRematch: rematch,
                           includeSuccess: includeSuccess)
    }

    func testCapturedAndCollectedCollapseToOneSuccess() {
        // The exact device case: a synced photo is both captured AND collected.
        XCTAssertEqual(resolve(capture: .captured, collection: .collected), .success)
        // Either alone is also a single success.
        XCTAssertEqual(resolve(capture: .captured), .success)
        XCTAssertEqual(resolve(collection: .collected), .success)
    }

    func testPriorityLadder() {
        // transfer-failed beats everything, even a fresh capture success.
        XCTAssertEqual(resolve(capture: .captured, collection: .failed), .transferFailed)
        // capture-failed beats reconnecting/transferring.
        XCTAssertEqual(resolve(.reconnecting, capture: .failed, collection: .transferring(0.5)), .captureFailed)
        // reconnecting beats transferring.
        XCTAssertEqual(resolve(.reconnecting, collection: .transferring(0.5)), .reconnecting)
        // transferring beats REC.
        XCTAssertEqual(resolve(recording: true, collection: .transferring(0.3)), .transferring(0.3))
        // REC beats a success confirmation.
        XCTAssertEqual(resolve(capture: .captured, recording: true), .recording)
        // success beats a rematch warning.
        XCTAssertEqual(resolve(capture: .captured, rematch: true), .success)
        // rematch is the last thing before nothing.
        XCTAssertEqual(resolve(rematch: true), .needsRematch)
        XCTAssertEqual(resolve(), .none)
    }

    func testRestingStatusRevealedWhenSuccessFades() {
        // With success suppressed (faded), the tile falls back to its resting
        // state: a rematch warning if present, else nothing — never two badges.
        XCTAssertEqual(resolve(capture: .captured, rematch: true, includeSuccess: false), .needsRematch)
        XCTAssertEqual(resolve(capture: .captured, collection: .collected, includeSuccess: false), .none)
    }

    func testOnlyReconnectingIsTransient() {
        XCTAssertTrue(TileStatus.success.isTransient)
        for s: TileStatus in [.none, .reconnecting, .recording, .transferring(0.5),
                              .captureFailed, .transferFailed, .needsRematch] {
            XCTAssertFalse(s.isTransient, "\(s) must not auto-fade")
        }
    }
}

/// The discovery-list model shared by the main scanner and the director's
/// add-camera flow — one place for the name-resolution rule.
final class DiscoveredPeersTests: XCTestCase {
    private func hashed(_ tag: UInt8, _ name: String) -> MCPeerID {
        PeerID(keyHash: Data([0x12, 0x20]) + Data(repeating: tag, count: 32), displayName: name)
    }

    func testUpsertAppendsNewAndUpgradesReDeliveredInPlace() {
        var d = DiscoveredPeers()
        d.upsert(hashed(0x01, "QmAbc…"))
        d.upsert(hashed(0x02, "iPad"))
        XCTAssertEqual(d.peers.count, 2)

        // Re-delivery of peer 0x01 with a resolved name replaces in place.
        d.upsert(hashed(0x01, "Dario's iPhone"))
        XCTAssertEqual(d.peers.count, 2, "no duplicate")
        XCTAssertEqual(d.peers.first?.displayName, "Dario's iPhone", "name upgraded in place")
        XCTAssertEqual(d.peers.first, hashed(0x01, "anything"), "identity is key-hash, not name")
    }

    func testStaticUpsertMatchesTheStructRule() {
        // The scanner view model uses the static form over its own @Published
        // array — same in-place upgrade.
        var peers: [MCPeerID] = []
        DiscoveredPeers.upsert(&peers, hashed(0x03, "Qm…"))
        DiscoveredPeers.upsert(&peers, hashed(0x03, "iPad Pro"))
        XCTAssertEqual(peers.count, 1)
        XCTAssertEqual(peers[0].displayName, "iPad Pro")
    }

    func testRemoveAndContains() {
        var d = DiscoveredPeers()
        let p = hashed(0x04, "Cam")
        d.upsert(p)
        XCTAssertTrue(d.contains(p))
        XCTAssertTrue(d.remove(p))
        XCTAssertFalse(d.contains(p))
        XCTAssertFalse(d.remove(p), "removing an absent peer reports false")
    }
}

// MARK: - Store-asset generator

/// Renders the real director screen at a device size and writes a PNG, so an
/// App Store screenshot composites the app's own UI rather than a capture of a
/// different platform stretched to fit. Skipped unless `SNAPSHOT_OUT` is set,
/// because it is an asset generator, not a test.
///
///   SNAPSHOT_TILES=<dir of 1.jpg..4.jpg> SNAPSHOT_OUT=<dir> \
///   xcodebuild test … -only-testing:RemoteShutterTests/MulticamGridSnapshotTests
@MainActor
final class MulticamGridSnapshotTests: SnapshotTestCase {

    /// iPad Pro 11" in points; the @2x render is the 1640x2360 the pipeline's
    /// existing iPad captures already use. Both orientations, because which one
    /// a scene needs depends on how the director is holding the tablet, and the
    /// grid lays out differently in each.
    private let iPadSizes: [(name: String, size: CGSize)] = [
        ("portrait", CGSize(width: 820, height: 1180)),
        ("landscape", CGSize(width: 1180, height: 820)),
    ]

    private func laneInfo(_ peer: MCPeerID, focused: Bool, recording: Bool = false,
                          collection: CameraLink.LaneCollectionState = .idle) -> MulticamLaneInfo {
        MulticamLaneInfo(peerID: peer, displayName: peer.displayName,
                         status: .linked, isFocused: focused, clockOffsetMillis: nil,
                         captureOutcome: nil, isRecording: recording, recordingElapsedMillis: nil,
                         needsQualityRematch: false, collection: collection, canFlipCamera: true,
                         cameraDevices: [], activeDeviceID: nil, supportsFocusPoint: false,
                         hasTorch: true, zoomFactor: 1.0, maxZoomFactor: 10.0,
                         zoomStops: [1.0], wideAngleZoomFactor: 1.0, torchOn: false,
                         flashOn: false, inFlight: [], exposure: nil)
    }

    private func directorView(_ vm: MulticamViewModel) -> MulticamView {
        MulticamView(viewModel: vm,
                     onFocusLane: { _ in }, onShutter: {}, onSelectMode: { _ in },
                     onAddCamera: {}, onInviteCamera: { _ in }, onSetTimer: { _ in },
                     onSelectVideoQuality: { _, _ in }, onAutomaticVideoQuality: {},
                     onSetPhotoFormat: { _ in }, onSetHDR: { _ in },
                     onSetAspectRatio: { _ in }, onSetStandby: { _ in },
                     onSetExposureControls: { _ in }, onSetDualCamera: { _ in }, onExposureChange: { _, _, _ in },
                     onSetExposureMode: { _, _ in }, onApertureChange: { _ in },
                     onOpenLibrary: {}, onOpenSettings: {}, onOpenHelp: {},
                     onRetryCollection: { _ in }, onFlipCamera: { _ in },
                     onSelectCameraDevice: { _, _ in }, onToggleTorch: { _ in },
                     onToggleFlash: { _ in }, onDisconnectCamera: { _ in },
                     onZoomChange: { _, _ in }, onFocusTap: { _, _ in }, onBack: {})
    }

    /// The focused camera has no tile, so its badge is the only progress the
    /// remote shows with one camera. It must draw, and it must stay a corner
    /// badge: everything outside its corner is pixel-identical with and without
    /// it, so no control moved and none is covered. Short windows are the
    /// case that matters, because the chrome has no height to spare there.
    func testFocusedTransferBadgeDrawsInItsCornerAndMovesNothing() throws {
        throw XCTSkip("Skipped: on iOS 27 adding the badge sometimes redraws the rims of "
                      + "neighbouring glass controls, so a pixel-exact diff fails without "
                      + "anything moving. Re-enable once it checks control frames instead.")
        let peer = MCPeerID(displayName: "Tripod")
        func render(_ collection: CameraLink.LaneCollectionState) throws -> UIImage {
            let viewModel = MulticamViewModel()
            viewModel.apply([laneInfo(peer, focused: true, collection: collection)])
            let image = settledWindowRender(directorView(viewModel))
            try XCTSkipIf(image == nil, "this host can't draw a settled window")
            return try XCTUnwrap(image)
        }
        for size in [CGSize(width: 320, height: 568), CGSize(width: 375, height: 667),
                     CGSize(width: 852, height: 393), CGSize(width: 932, height: 430)] {
            setWindowSize(size)
            let without = try render(.idle)
            let with = try render(.transferring(0.6))

            let changed = try XCTUnwrap(changedRegion(without, with), "the badge never drew at \(size)")
            let slop: CGFloat = 4 // the badge's antialiased edge, in points
            XCTAssertLessThanOrEqual(changed.width, 32 + slop, "something else changed at \(size): \(changed)")
            XCTAssertLessThanOrEqual(changed.height, 32 + slop, "something else changed at \(size): \(changed)")
            XCTAssertGreaterThanOrEqual(changed.maxX, size.width - 16 - slop, "off its corner at \(size): \(changed)")
        }
    }

    /// The cluster's size is what keeps the shutter centered: no mix of modes
    /// and camera switches may change it.
    func testControlClusterKeepsItsFootprint() {
        func size(showsFlash: Bool, showsTorch: Bool, control: CameraSwitchControl) -> CGSize {
            let cluster = ControlCluster(
                showsFlash: showsFlash, showsTorch: showsTorch,
                isFlashEnabled: false, isFlashButtonEnabled: true,
                isTorchEnabled: false, isTorchButtonEnabled: true, isTrayOpen: false,
                cameraSwitch: CameraSwitchControlView(
                    control: control, devices: [], activeDeviceID: nil, isEnabled: true,
                    onToggleCamera: {}, onSelectCameraDevice: { _ in }),
                onToggleFlash: {}, onToggleTorch: {}, onToggleTray: {})
            return UIHostingController(rootView: cluster).sizeThatFits(in: UIView.layoutFittingExpandedSize)
        }
        let expected = CGSize(width: ControlCluster.footprint, height: ControlCluster.footprint)
        for showsFlash in [true, false] {
            for showsTorch in [true, false] {
                for control in [CameraSwitchControl.hidden, .flipButton, .deviceMenu] {
                    XCTAssertEqual(size(showsFlash: showsFlash, showsTorch: showsTorch, control: control), expected,
                                   "flash \(showsFlash), torch \(showsTorch), \(control)")
                }
            }
        }
    }

    /// The bounding box, in points, of every pixel that differs between renders.
    private func changedRegion(_ first: UIImage, _ second: UIImage) -> CGRect? {
        guard let firstImage = first.cgImage, let secondImage = second.cgImage,
              firstImage.width == secondImage.width, firstImage.height == secondImage.height,
              let firstData = firstImage.dataProvider?.data, let secondData = secondImage.dataProvider?.data,
              let firstBytes = CFDataGetBytePtr(firstData), let secondBytes = CFDataGetBytePtr(secondData)
        else { return nil }
        let bytesPerPixel = firstImage.bitsPerPixel / 8
        var region: CGRect?
        for row in 0..<firstImage.height {
            for col in 0..<firstImage.width {
                let offset = row * firstImage.bytesPerRow + col * bytesPerPixel
                let differs = (0..<3).contains {
                    abs(Int(firstBytes[offset + $0]) - Int(secondBytes[offset + $0])) > 16
                }
                guard differs else { continue }
                let pixel = CGRect(x: col, y: row, width: 1, height: 1)
                region = region?.union(pixel) ?? pixel
            }
        }
        let scale = first.scale
        return region.map { CGRect(x: $0.minX / scale, y: $0.minY / scale,
                                   width: $0.width / scale, height: $0.height / scale) }
    }

    /// The top bar's timer already says REC, so the focused badge leaves it out;
    /// a transfer or a retry still shows while the camera rolls the next take.
    func testFocusedBadgeLeavesRECToTheTimer() {
        let peer = MCPeerID(displayName: "Tripod")
        let rolling = CameraLane(info: laneInfo(peer, focused: true, recording: true))
        XCTAssertEqual(rolling.tileStatus(showsRecording: false), TileStatus.none)
        XCTAssertEqual(rolling.tileStatus(), .recording, "tiles still badge REC")

        let failed = CameraLane(info: laneInfo(peer, focused: true, recording: true, collection: .failed))
        XCTAssertEqual(failed.tileStatus(showsRecording: false), .transferFailed)
    }

    /// The camera device's own screen while the rig is in standby. In a store
    /// scene every camera phone is a black rectangle otherwise; this is what one
    /// actually shows, and it says "Controlled by" — the product, in one glance.
    func testRenderCameraStandbyForStoreAssets() throws {
        let tileDir = "/tmp/rs-tiles"
        let outDir = "/tmp/rs-out"
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tileDir),
                          "asset generator; stage tiles in \(tileDir) to run")

        // Set the published fields directly: updateStatus hops to main and the
        // render beats it, so the screen came out with the defaults.
        let model = CameraViewModel()
        model.currentMode = .Video
        model.qualityInfo = "4K 30fps"
        model.connectedPeerName = "iPad"

        try FileManager.default.createDirectory(atPath: outDir,
                                                withIntermediateDirectories: true)
        // iPhone 16 in points, both ways round: the ceiling and stand phones are
        // clamped landscape, the tripod phone portrait.
        for (name, size) in [("portrait", CGSize(width: 393, height: 852)),
                             ("landscape", CGSize(width: 852, height: 393))] {
            setWindowSize(size)
            let image = renderScreen(named: "camera-standby-\(name)",
                                     CameraStandbyView(viewModel: model, onRestore: {}))
            let out = "\(outDir)/camera-standby-\(name).png"
            try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: out))
            print("SNAPSHOT wrote \(out) \(image.size) scale \(image.scale)")
        }
    }

    func testRenderDirectorGridForStoreAssets() throws {
        // Hosted unit tests do not inherit xcodebuild's environment (TEST_RUNNER_*
        // only reaches a UI-test runner), so the paths are fixed and the gate is
        // whether the caller staged the tiles. CI has no such directory and skips.
        let tileDir = "/tmp/rs-tiles"
        let outDir = "/tmp/rs-out"
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tileDir),
                          "asset generator; stage tiles in \(tileDir) to run")

        let names = ["Ceiling", "Stand", "Tripod", "Column"]
        let vm = MulticamViewModel()
        let peers = names.map { MCPeerID(displayName: $0) }
        vm.apply(peers.enumerated().map { laneInfo($1, focused: $0 == 0) })
        for (index, lane) in vm.lanes.enumerated() {
            let path = "\(tileDir)/\(index + 1).jpg"
            guard let image = UIImage(contentsOfFile: path) else {
                return XCTFail("missing tile \(path)")
            }
            lane.frames.show(.image(image))
        }
        vm.displayMode = .grid

        try FileManager.default.createDirectory(atPath: outDir,
                                                withIntermediateDirectories: true)
        for (name, size) in iPadSizes {
            setWindowSize(size)
            let image = renderScreen(named: "director-grid-ipad-\(name)", directorView(vm))
            let out = "\(outDir)/director-grid-ipad-\(name).png"
            try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: out))
            print("SNAPSHOT wrote \(out) \(image.size) scale \(image.scale)")
        }
    }
}

// MARK: - Leaving the rig tray for another screen

extension MulticamViewModelTests {

    /// Settings and Help open from inside the tray. When the tray is a sheet,
    /// the tile's action waits for the sheet to finish leaving: presenting
    /// over a still-presented sheet is refused by UIKit and nothing shows.
    func testSheetTrayRunsTheTileActionOnlyAfterItHasDismissed() {
        let vm = MulticamViewModel()
        vm.showingRigTray = true
        var opened = 0

        vm.closeRigTray(presentation: .sheet) { opened += 1 }
        XCTAssertFalse(vm.showingRigTray)
        XCTAssertEqual(opened, 0, "the sheet is still on screen")

        vm.rigTrayDidDismiss()
        XCTAssertEqual(opened, 1)

        vm.rigTrayDidDismiss()
        XCTAssertEqual(opened, 1, "a later drag-dismiss must not reopen it")
    }

    func testOverlayTrayRunsTheTileActionAtOnce() {
        let vm = MulticamViewModel()
        vm.showingRigTray = true
        var opened = 0

        vm.closeRigTray(presentation: .overlay) { opened += 1 }
        XCTAssertFalse(vm.showingRigTray)
        XCTAssertEqual(opened, 1)
    }
}
