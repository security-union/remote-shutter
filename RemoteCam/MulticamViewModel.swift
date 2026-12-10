//
//  MulticamViewModel.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

import Combine
import Foundation
import MPCCompat
import SwiftUI

/// One camera's UI state in the director screen. Its `frames` model is
/// isolated exactly like the 1:1 monitor's `FrameDisplayModel`: only this
/// lane's tile observes it, so a 20fps stream from camera B never re-renders
/// camera A's tile or the surrounding chrome.
final class CameraLane: ObservableObject, Identifiable {
    let peerID: MCPeerID
    var id: MCPeerID { peerID }
    let displayName: String

    /// Live preview frames for this lane only (not `@Published` on the parent
    /// view model — see `FrameDisplayModel`).
    let frames = FrameDisplayModel()

    /// The whole lane snapshot, published as one value — the fields below are
    /// pure reads, so a status change and a badge change coalesce into a single
    /// SwiftUI invalidation (frames are separate, in `FrameDisplayModel`).
    @Published private(set) var info: MulticamLaneInfo

    var status: CameraLink.Status { info.status }
    var isFocused: Bool { info.isFocused }
    var captureOutcome: CaptureOutcome? { info.captureOutcome }
    var isRecording: Bool { info.isRecording }
    /// This camera's own elapsed tick — the tile timer displays it verbatim.
    var recordingElapsedMillis: UInt64? { info.recordingElapsedMillis }
    var needsQualityRematch: Bool { info.needsQualityRematch }
    var collection: CameraLink.LaneCollectionState { info.collection }
    var canFlipCamera: Bool { info.canFlipCamera }
    var switchControl: CameraSwitchControl { info.switchControl }
    var cameraDevices: [RemoteCmd.CameraDeviceEntry] { info.cameraDevices }
    var activeDeviceID: String? { info.activeDeviceID }
    var supportsFocusPoint: Bool { info.supportsFocusPoint }
    var zoomFactor: CGFloat { info.zoomFactor }
    var zoomScale: ZoomScale {
        ZoomScale(stops: info.zoomStops,
                  maxZoomFactor: info.maxZoomFactor,
                  wideAngleZoomFactor: info.wideAngleZoomFactor)
    }
    var torchOn: Bool { info.torchOn }
    var flashOn: Bool { info.flashOn }
    var hasTorch: Bool { info.hasTorch }

    /// This lane's own decoder + stall watchdog. The view controller wires its
    /// `onFrame` to `frames.show`, its consumed-frame credit and its
    /// stall/keyframe callbacks back to the controller for this peer.
    let receiver = FrameStreamReceiver()

    init(info: MulticamLaneInfo) {
        self.peerID = info.peerID
        self.displayName = info.displayName
        self.info = info
    }

    /// Mechanical reconcile: one Equatable compare, one assignment.
    func update(_ info: MulticamLaneInfo) {
        if self.info != info { self.info = info }
    }
}

/// Top-level state for the multicam director screen. Holds the ordered lanes
/// and which one is focused; per-lane frame churn lives in each `CameraLane`.
final class MulticamViewModel: ObservableObject {
    @Published private(set) var lanes: [CameraLane] = []
    @Published var interfaceOrientation: UIInterfaceOrientation = .portrait
    /// A synced photo or recording start is in flight — the shutter's activity
    /// ring, shown until every camera has answered.
    @Published var isCapturing: Bool = false
    /// Every target camera committed and the rig is recording — the shutter
    /// becomes a stop button and the timecode counts.
    @Published var isRecording: Bool = false
    /// When the rig actually started rolling — drives the classic
    /// `RecordingTimer` in the top bar. Nil unless recording.
    /// Photo, portrait or video shutter mode.
    @Published var mode: MonitorMode = RigModePreference.mode
    /// The selector's segments, left to right. Portrait sits next to Photo,
    /// as in Apple's Camera, and only when the whole rig can take it.
    static func modes(portraitAvailable: Bool) -> [MonitorMode] {
        portraitAvailable ? [.photo, .portrait, .video] : [.photo, .video]
    }
    /// Focus (viewfinder + strip) vs grid (monitor wall) layout.
    @Published var displayMode: MulticamDisplayMode = .focus
    /// The newest shot in the library, for the thumbnail beside the shutter. Nil when there is none.
    @Published var lastShotThumbnail: UIImage?
    /// Cameras discovered but not yet in the rig — the add-camera sheet's list.
    @Published var availablePeers: [MCPeerID] = []
    /// Whether the add-camera sheet is showing.
    @Published var showingAddCamera: Bool = false
    /// Rig-wide settings (timer + quality intersection) for the tray.
    @Published var rigSettings = RigSettingsSnapshot() {
        // A camera that can't do Portrait joined or switched lenses: the
        // tab is gone, so the selection falls back to Photo (the controller
        // makes the same call for the cameras).
        didSet { if mode == .portrait && !rigSettings.portraitAvailable { mode = .photo } }
    }
    /// Whether the rig settings tray is showing.
    @Published var showingRigTray: Bool = false
    /// What a tray tile asked for once the tray is gone (Settings, Help).
    private var afterRigTrayDismissal: (() -> Void)?
    /// A brief, non-blocking error readout (a refused camera switch, e.g.).
    /// The toast that renders it clears it after a few seconds. Each report
    /// carries its own identity — same pattern as `FocusReticle` — so a
    /// repeat of the same message re-instantiates the toast (restarting its
    /// dwell) instead of reviving a view whose clear has already fired.
    struct TransientError: Equatable {
        let id = UUID()
        let message: String
    }
    @Published var transientError: TransientError?

    /// Close the tray, then run `action`. A sheet tray is still on screen
    /// until its dismissal finishes, and UIKit refuses to present anything
    /// over a controller that is already presenting — so for a sheet the
    /// action waits for `rigTrayDidDismiss()`. An overlay tray is gone as
    /// soon as the flag drops.
    func closeRigTray(presentation: TrayPresentation = RigTrayPresentation.style,
                      then action: @escaping () -> Void) {
        guard presentation == .sheet, showingRigTray else {
            showingRigTray = false
            action()
            return
        }
        afterRigTrayDismissal = action
        showingRigTray = false
    }

    /// The sheet tray finished leaving the screen (a tile or a drag).
    func rigTrayDidDismiss() {
        let action = afterRigTrayDismissal
        afterRigTrayDismissal = nil
        action?()
    }

    var focusedLane: CameraLane? { lanes.first { $0.isFocused } }

    /// The shutter is a broadcast: it needs cameras, not a focus selection.
    /// (The controller still refuses to arm or fire when no lane is ready.)
    var canFire: Bool { !isCapturing && !lanes.isEmpty }
    var otherLanes: [CameraLane] { lanes.filter { !$0.isFocused } }

    /// The per-camera framing controls' enablement, from the shared rules the
    /// 1:1 monitor also uses (flip ungated on positions; flash photo-mode only;
    /// nothing while recording). One source of truth for both paths.
    var focusedControlState: FocusedCameraControlState {
        FocusedCameraControlState(isLinked: focusedLane?.status == .linked,
                                  isPhotoMode: mode != .video,
                                  isRecording: isRecording)
    }
    /// Controls with a command in flight to the focused camera: the button
    /// is disabled until the camera answers (or the deadline passes), never
    /// pre-tinted with a guessed result.
    var focusedInFlight: Set<RemoteShutter_CommandAction> { focusedLane?.info.inFlight ?? [] }
    var focusedIsSwitching: Bool {
        focusedInFlight.contains(.togglecamera) || focusedInFlight.contains(.selectcameradevice)
    }
    var focusedCameraCanFlip: Bool { focusedControlState.flipEnabled && !focusedIsSwitching }
    /// The switch control for the focused camera: a flip button for a phone,
    /// a device menu for a Mac with several cameras, nothing for one camera.
    var focusedSwitchControl: CameraSwitchControl { focusedLane?.switchControl ?? .flipButton }
    var focusedCameraDevices: [RemoteCmd.CameraDeviceEntry] { focusedLane?.cameraDevices ?? [] }
    var focusedActiveDeviceID: String? { focusedLane?.activeDeviceID }
    var focusedControlsEnabled: Bool { focusedControlState.isLinked }
    var focusedTorchEnabled: Bool { focusedControlState.torchEnabled && !focusedInFlight.contains(.toggletorch) }
    var focusedFlashEnabled: Bool { focusedControlState.flashEnabled && !focusedInFlight.contains(.toggleflash) }
    var focusedTorchOn: Bool { focusedLane?.torchOn ?? false }
    var focusedFlashOn: Bool { focusedLane?.flashOn ?? false }

    /// The torch glyph is offered only in focus mode (the control drives the
    /// focused camera — in the grid there is no "current" camera to drive) and
    /// only when that camera's current device actually has a torch (front
    /// cameras don't; capabilities absent reads as no torch).
    var showsTorchButton: Bool {
        displayMode == .focus && (focusedLane?.hasTorch ?? false)
    }

    /// The focused camera's zoom scale and current factor for the pill; and
    /// whether the pill should show at all (the scale collapses to a single
    /// point on a fixed-focal-length camera, exactly as the 1:1 monitor hides
    /// its own pill then).
    var focusedZoomScale: ZoomScale { focusedLane?.zoomScale ?? ZoomScale(stops: [1.0], maxZoomFactor: 1.0, wideAngleZoomFactor: 1.0) }
    var focusedZoomFactor: CGFloat { focusedLane?.zoomFactor ?? 1.0 }

    /// The focused camera's exposure truth, from its last state.
    var focusedExposure: ExposureState? { focusedLane?.info.exposure }
    /// Two gates, both open: the person turned the EXPOSURE tile on, and the
    /// focused camera reports an exposure block. Focus mode only, like zoom.
    var showsExposureControls: Bool {
        displayMode == .focus && rigSettings.exposureControlsOn && focusedExposure != nil
            && focusedLane?.status == .linked
    }
    /// Portrait's aperture, from the cameras' reports. The ruler shows only
    /// in Portrait mode, with every camera able to take Portrait and a range
    /// they share. It is a rig setting, so it stays in the grid too.
    var portraitAperture: RigPortraitReport? {
        guard mode == .portrait, rigSettings.portraitAvailable else { return nil }
        return rigSettings.portrait
    }
    /// Any ruler in the column beside zoom, so zoom takes the column's width.
    var showsColumnRulers: Bool { showsExposureControls || portraitAperture != nil }
    var showsFocusedZoomPill: Bool {
        guard let focused = focusedLane, focused.status == .linked else { return false }
        return !focused.zoomScale.isDegenerate
    }

    /// The link indicator for the focused camera, mapped onto the 1:1 monitor's
    /// chip states so the same component renders it.
    var focusedLinkState: MonitorLinkState {
        switch focusedLane?.status {
        case .linked, .none: return .live
        case .reconnecting, .failed: return .reconnecting
        }
    }

    /// Reconcile against a controller snapshot: add new lanes, drop gone ones,
    /// preserve existing `CameraLane` instances (and their receivers/frames)
    /// so streams are never interrupted by a status change elsewhere.
    ///
    /// Returns the lanes that were newly created, so the view controller can
    /// wire their receivers.
    @discardableResult
    func apply(_ infos: [MulticamLaneInfo]) -> [CameraLane] {
        var existing = Dictionary(uniqueKeysWithValues: lanes.map { ($0.peerID, $0) })
        var created: [CameraLane] = []

        let next: [CameraLane] = infos.map { info in
            if let lane = existing.removeValue(forKey: info.peerID) {
                lane.update(info) // one Equatable compare + assignment
                return lane
            }
            let lane = CameraLane(info: info)
            created.append(lane)
            return lane
        }

        // Tear down receivers for lanes that went away.
        for gone in existing.values { gone.receiver.invalidate() }

        lanes = next
        return created
    }

    func lane(for peer: MCPeerID) -> CameraLane? {
        lanes.first { $0.peerID == peer }
    }
}
