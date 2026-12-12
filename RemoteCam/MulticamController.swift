//
//  MulticamController.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

// swiftlint:disable cyclomatic_complexity function_body_length

import Atomics
import Combine
import Foundation
import MPCCompat
import Photos
import Stormo
import UIKit

/// The director's aggregate posture across all cameras. One shutter drives
/// them all, so the capture states are aggregate, not per-camera.
enum MulticamState: Equatable {
    case monitoring
    /// A synced photo is in flight: `acksRemaining` cameras have yet to accept
    /// or refuse `captureId`. Returns to `.monitoring` when it reaches zero.
    case capturingPhoto(captureId: String, acksRemaining: Int)
    /// A synced recording start is collecting acks — all-or-nothing: the
    /// shutter shows in-flight (not REC) until every target camera accepts;
    /// one refusal, silence past the deadline, or a target dropping aborts
    /// the whole take.
    case startingRecording(captureId: String, acksRemaining: Int)
    /// Every target camera accepted the synced start — the rig is rolling.
    case recording(captureId: String, acksRemaining: Int)
    /// A synced stop is in flight; returns to `.monitoring` when every camera
    /// has confirmed (or timed out).
    case stoppingRecording(captureId: String, acksRemaining: Int)
}

/// How a camera answered the last synced capture, for the tile badge.
enum CaptureOutcome: Equatable {
    case captured
    case failed
}

/// A UI-facing snapshot of one lane. Deliberately a value type carrying only
/// what the chrome/tile needs, so the actor never hands the UI a live
/// reference into its own state.
struct MulticamLaneInfo: Equatable {
    let peerID: MCPeerID
    let displayName: String
    let status: CameraLink.Status
    let isFocused: Bool
    /// Clock-offset estimate in ms (nil until the first pong), for a future
    /// sync-quality indicator; unused by PR3's UI beyond diagnostics.
    let clockOffsetMillis: Int64?
    /// How this camera answered the last synced capture, for the tile badge.
    let captureOutcome: CaptureOutcome?
    /// This camera is rolling as part of a synced recording (REC badge).
    let isRecording: Bool
    /// The camera's own elapsed tick (ms) while rolling — each tile shows its
    /// own camera-driven timer; there is no global one.
    let recordingElapsedMillis: UInt64?
    /// This camera can't match the running rig quality — tile badge + re-match.
    let needsQualityRematch: Bool
    /// Where this lane's footage is in the post-take auto-collect.
    let collection: CameraLink.LaneCollectionState
    /// This camera advertised both a front and a back camera in its last
    /// capabilities. Not the flip-button gate (that stays ungated); a
    /// projection of capabilities for diagnostics/tests.
    let canFlipCamera: Bool
    /// The camera devices this peer advertised (a Mac: built-in, Continuity,
    /// USB…), and which one is active. Empty for a peer that advertises none.
    let cameraDevices: [RemoteCmd.CameraDeviceEntry]
    let activeDeviceID: String?
    /// Which switch control the focused chrome shows for this camera: flip
    /// button, a device menu, or nothing — one rule, from the device list.
    var switchControl: CameraSwitchControl { .forDevices(cameraDevices) }
    /// This camera can focus at a point — gates the viewfinder's focus tap so
    /// the user never gets a reticle (or a paywall) for a camera that can't.
    let supportsFocusPoint: Bool
    /// This camera's current device has a torch (front cameras don't) — gates
    /// the torch glyph when this lane is focused.
    let hasTorch: Bool
    /// Zoom state for the focused zoom pill (the same values the 1:1 monitor
    /// builds its `ZoomScale` from). `zoomFactor` is the live hardware factor.
    let zoomFactor: CGFloat
    let maxZoomFactor: CGFloat
    let zoomStops: [CGFloat]
    let wideAngleZoomFactor: CGFloat
    /// Torch / flash as the camera last reported them — never from the tap.
    let torchOn: Bool
    let flashOn: Bool
    /// Controls with a command in flight to this camera (sent, not yet
    /// answered): the chrome dims them instead of guessing the result.
    let inFlight: Set<RemoteShutter_CommandAction>
    /// This camera's exposure truth and ranges, or nil when it offers no
    /// exposure control at all — the gate for the exposure rulers and for
    /// `SetExposure` on the wire.
    let exposure: ExposureState?
}

/// A Sendable pipe that carries one lane's decoded-preview frames from the
/// controller (actor domain) to exactly that lane's UI-side decoder. The view
/// controller hands one to the controller per lane at creation
/// (`setFrameSink(for:_:)`), so the ~20fps stream routes actor → closure —
/// never reaching into a `UIViewController` from the actor.
typealias MulticamFrameSink = @Sendable (RemoteCmd.OnFrame) -> Void

/// The main-actor bridge from the controller to the director screen.
/// Low-frequency lane changes go through
/// `applyLanes`; the ~20fps preview stream goes through per-lane frame sinks
/// (see `MulticamFrameSink`), each routing to exactly one lane's decoder so a
/// frame from camera B never re-renders camera A.
protocol MulticamDisplay: AnyObject {
    func applyLanes(_ lanes: [MulticamLaneInfo])
    /// Aggregate shutter state: `capturing` = a synced photo or recording
    /// start is in flight (activity ring); `recording` = every target camera
    /// committed and the rig is rolling (record/stop button + timer counting
    func applyShutterState(capturing: Bool, recording: Bool)
    /// Cameras the browser has found that aren't in the rig — the add-camera
    /// sheet's list.
    func applyAvailablePeers(_ peers: [MCPeerID])
    /// The rig-wide settings (timer + quality intersection) for the tray.
    func applyRigSettings(_ settings: RigSettingsSnapshot)
    /// A brief, non-blocking error readout (a refused camera switch, e.g.).
    /// The screen shows it and clears it itself — the controller keeps none of it.
    func showTransientError(_ message: String)
    func exitMulticam()
}

/// Director side of a multicam session: one controller, several cameras.
///
/// A sibling of `SessionCoordinator`, not a replacement — `SessionCoordinator`
/// runs discovery and the whole camera role; this actor takes over the
/// connected transport for the remote role, for one camera as much as for a
/// rig. A camera cannot tell how many lanes its director has.
///
/// Mirrors `SessionCoordinator`'s concurrency shape: a FIFO inbox fed by
/// `tell(_:)`, nonisolated transport-delegate callbacks that enqueue, and a
/// lock-boxed transport mirror for the sends that must not queue behind
/// state-machine work (frame acks, clock-sync answers).
public actor MulticamController {

    // MARK: Inbox (mirrors SessionCoordinator)

    private nonisolated let inboxContinuation: Locked<AsyncStream<Message>.Continuation?> = Locked(nil)
    private nonisolated let pendingCount = ManagedAtomic(0)

    public init() {
        var continuation: AsyncStream<Message>.Continuation!
        let stream = AsyncStream<Message>(bufferingPolicy: .unbounded) { continuation = $0 }
        self.inboxContinuation.value = continuation
        let pending = pendingCount
        Task { [weak self] in
            for await msg in stream {
                guard let self else { break }
                await self.handle(msg)
                pending.wrappingDecrement(ordering: .relaxed)
            }
        }
    }

    public nonisolated func tell(_ msg: Message) {
        pendingCount.wrappingIncrement(ordering: .relaxed)
        inboxContinuation.value?.yield(msg)
    }

    /// Test support: suspend until every enqueued message is processed.
    public nonisolated func waitForIdle() async {
        while pendingCount.load(ordering: .relaxed) > 0 {
            await Task.yield()
        }
    }

    public nonisolated func stop() {
        clockSyncTask.value?.cancel()
        timerTask.value?.cancel()
        transportShared.value?.stopSession()
        inboxContinuation.value?.finish()
    }

    // MARK: Transport

    private var multipeerService: (any MultipeerServiceProtocol)?
    private let transportShared = Locked<(any MultipeerServiceProtocol)?>(nil)
    private nonisolated let clockSyncTask = Locked<Task<Void, Never>?>(nil)

    // MARK: State

    private var state: MulticamState = .monitoring
    /// Insertion-ordered peer ids, so the strip/grid order is stable as lanes
    /// come and go.
    private var order: [MCPeerID] = []
    private var links: [MCPeerID: CameraLink] = [:]
    private var focusedPeer: MCPeerID?

    /// Cameras the browser has found that are not in the rig yet — the source
    /// list for the in-session "add camera" sheet. Shares the scanner's
    /// name-resolution rule (`DiscoveredPeers.upsert`), so a re-delivered peer's
    /// resolved name reaches the sheet instead of the hash placeholder.
    private var available = DiscoveredPeers()

    /// One id per director session, part of every capture's filename group.
    private let sessionID = UUID().uuidString
    /// Cameras that have yet to answer the in-flight synced capture/start/stop.
    private var capturingLanes: Set<MCPeerID> = []
    /// The camera set locked when a countdown arms a shot: the ticks and the
    /// capture address exactly this set, so the cameras that count down are
    /// the cameras that shoot. Nil when no countdown is armed.
    private var armedTargets: Set<MCPeerID>?
    /// The in-flight recording take: its locked targets, which wire path the
    /// start went out on (scheduled vs plain fallback — the abort must stop
    /// through the same path), and the shared fire instant.
    private var takeTargets: [MCPeerID] = []
    private var takeScheduled = false
    private var takeAnchorMillis: UInt64?
    /// The most recent photo/video capture id: what a failed collection is
    /// re-requested by.
    private var lastCaptureID: String?

    /// Lead time before a synced shutter fires — long enough to cover the
    /// worst-case one-way latency plus a retransmit and scheduling slop, so
    /// every camera has the command in hand before the instant arrives.
    private let captureLeadMillis: UInt64 = 150
    /// How long a camera has to answer before it is counted as failed.
    private var captureAckTimeout: TimeInterval = 3
    /// How long a control command may go unanswered before the lane stops
    /// counting it as in flight and the operator is told. Matches the
    /// coordinator's state-timeout convention and clears the 4 s frame
    /// confirm a device switch can take.
    private var controlReplyTimeout: TimeInterval = 10

    // MARK: Rig-wide settings ("the shot belongs to the rig")

    /// The rig's active video quality — applied to every lane. Nil until the
    /// first pick (or Automatic). Manual selection within the intersection is
    /// first-class; Automatic just recomputes best-in-intersection.
    private var activeVideoQuality: (resolution: VideoResolution, frameRate: VideoFrameRate)?
    private var activePhotoQuality: (format: PhotoFormat, hdr: HDRMode)?
    /// The rig's aspect ratio — a crop every camera can do, so it needs no
    /// intersection: it fans to every lane and is re-applied to late joiners.
    /// 16:9 is the cameras' own default.
    private var activeAspectRatio: AspectRatio = .sixteenNine
    /// The director's PHOTO/VIDEO toggle, pushed to each camera as a
    /// pre-warm (the sensor reconfigure is paid at the toggle, not at the
    /// shutter). A setting, not an event: reconciled on join like aspect.
    private var rigCameraMode: RecordingMode = RigModePreference.mode.recordingMode
    /// Portrait's aperture: a rig setting, one value for every camera, like
    /// the aspect. It opens at what the first Portrait camera reports (the
    /// camera owns the default), then follows the operator.
    private var rigPortrait = RigPortraitIntent()
    /// The rig-wide camera-preview mode: standby blanks each camera's own
    /// on-screen preview (the director is the viewfinder; capture and the
    /// streamed frames are unaffected). Sent only to cameras that advertised
    /// `supportsPreviewMode`, including late joiners.
    private var rigPreviewMode: CameraPreviewMode = RigStandbyPreference.isOn ? .standby : .on
    /// The director's choice to show exposure controls (Docs/pro-controls.md).
    /// Remembered like the timer; turning it off hands every camera that is
    /// in Manual back to Auto first, so no camera is left at a fixed shutter
    /// with nothing on screen to change it.
    private var exposureControlsOn = ExposureControlsPreference.isOn
    /// One rig self-timer (seconds); 0 = off. Fans out to every camera so
    /// subjects see the countdown, and its expiry triggers the synced capture.
    /// Seeded from the preference the classic remote persists, and written
    /// back on every change — one preset across both screens.
    private var rigTimerSeconds: Int = TimerPreference.seconds
    /// The live countdown, or nil when not counting down.
    private var countdown: (remaining: Int, action: MulticamTimedAction)?
    /// Bumped on every countdown begin/cancel; a tick carrying a stale
    /// generation is ignored, so a cancelled countdown can never fire late and
    /// a tick already in the inbox can never advance a newer countdown.
    private var countdownGeneration = 0
    /// The countdown tick interval — injectable so tests don't wait real seconds.
    private var timerTickInterval: TimeInterval = 1
    private nonisolated let timerTask = Locked<Task<Void, Never>?>(nil)

    private weak var display: MulticamDisplay?

    /// One preview-frame sink per lane, keyed by peer. The view controller
    /// registers one when it creates a lane; `handleFrame` routes each frame to
    /// its source's sink. Cleared when the link is dropped.
    private var frameSinks: [MCPeerID: MulticamFrameSink] = [:]

    /// The interval between clock-offset refreshes per camera.
    private let clockSyncInterval: TimeInterval = 2
    /// How far ahead a re-invite waits before re-browsing a dropped camera.
    private var reconnectRetryDelay: TimeInterval = 3
    /// How long to wait for a lane's capabilities before asking again.
    private var capsRetryDelay: TimeInterval = 2
    private let reconnectInviteTimeout: TimeInterval = 10

    // MARK: Test / wiring seams

    func needsRematchForTesting(_ peer: MCPeerID) -> Bool {
        laneSnapshot().first { $0.peerID == peer }?.needsQualityRematch ?? false
    }

    func setDisplay(_ display: MulticamDisplay) {
        self.display = display
        // A display may be wired after `install`: forget what was published so
        // the new screen receives the complete current state, not just diffs.
        publishedLanes = nil
        publishedShutter = nil
        publishedRig = nil
        publishedAvailable = nil
        publishChangedSnapshots()
    }
    func setReconnectRetryDelay(_ delay: TimeInterval) { reconnectRetryDelay = delay }
    func setCapsRetryDelay(_ delay: TimeInterval) { capsRetryDelay = delay }

    /// Register (or replace) the preview-frame sink for a lane. Called by the
    /// view controller when it creates the lane; the sink is dropped when the
    /// link goes away (`handleRemoveCamera`).
    func setFrameSink(for peer: MCPeerID, _ sink: @escaping MulticamFrameSink) {
        frameSinks[peer] = sink
    }

    /// Test support.
    func lanesForTesting() -> [MulticamLaneInfo] { laneSnapshot() }
    func focusedPeerForTesting() -> MCPeerID? { focusedPeer }
    func statusForTesting(_ peer: MCPeerID) -> CameraLink.Status? { links[peer]?.status }
    func offsetForTesting(_ peer: MCPeerID) -> Int64? { links[peer]?.latestOffset?.offsetMillis }

    // MARK: - Handoff

    /// Take over a transport the scanner already connected to `initialPeers`.
    /// Becomes the transport delegate (the scanner's `SessionCoordinator`
    /// stops receiving callbacks from here on), seeds a lane per peer, kicks
    /// the capability handshake + clock sync, and keeps browsing so more
    /// cameras can be invited later.
    func install(transport: any MultipeerServiceProtocol,
                 initialPeers: [MCPeerID]) {
        multipeerService = transport
        transportShared.value = transport
        transport.delegate = self

        for peer in initialPeers where links[peer] == nil {
            order.append(peer)
            links[peer] = CameraLink(peerID: peer)
        }
        focusedPeer = focusedPeer ?? order.first

        // Keep discovering so the in-session "add camera" flow (PR7) has a
        // live peer list; a director that stopped browsing on connect could
        // never grow the rig.
        transport.startBrowsingOnly()

        for peer in order { beginHandshake(with: peer) }
        startClockSyncLoop()
        publishChangedSnapshots() // install runs outside the pump — publish directly
    }

    /// The initial per-camera handshake: announce the director role (carries
    /// our version so the camera can gate us) and ask for capabilities. The
    /// camera answers with `CameraCapabilitiesResp`, at which point the lane
    /// goes live and its frame pump starts.
    private func beginHandshake(with peer: MCPeerID) {
        sendTo(peer, RemoteCmd.PeerBecameMonitor.createWithDefaults())
        sendTo(peer, RemoteCmd.RequestCameraCapabilities())
        // Prime the stream: the camera streams once it holds a frame credit.
        sendTo(peer, RemoteCmd.RequestFrame(sender: nil))
        armCapsRetry(peer)
    }

    /// Ask again until capabilities actually arrive. A one-shot request can
    /// miss: the camera's capture session may not be ready when it lands (the
    /// camera's own reply ladder gives up after ~3s), or the request can race
    /// the role handoff and be refused. The tick self-guards on "capabilities
    /// still missing", so it is fire-and-forget and stops the moment caps land
    /// or the lane leaves the rig — the controls always end up rendered from
    /// real capabilities, however late they are.
    private func armCapsRetry(_ peer: MCPeerID) {
        PeerReconnect.scheduleTick(after: capsRetryDelay) { [weak self] in
            self?.tell(MCPeerCommand(.capsRetryTick, peer))
        }
    }

    private func reRequestCapsIfStillMissing(_ peer: MCPeerID) {
        guard let link = links[peer], link.capabilities == nil, link.status == .linked else { return }
        logInfo("director: no caps from \(link.displayName) yet — re-requesting")
        beginHandshake(with: peer) // re-arms the tick
    }

    // MARK: - Message handling

    /// Derived publishing: handlers only mutate state. After every message the
    /// pump rebuilds each UI snapshot from that state and publishes the ones
    /// that changed (all snapshots are Equatable) — at most one main hop per
    /// message, and no per-handler publish bookkeeping. The settings tray is
    /// therefore always the intersection of the cameras actually in the rig:
    /// a lane joining, dropping, or changing capabilities republishes it on
    /// the same pump turn.
    private var publishedLanes: [MulticamLaneInfo]?
    private var publishedShutter: ShutterSnapshot?
    private var publishedRig: RigSettingsSnapshot?
    private var publishedAvailable: [MCPeerID]?

    private struct ShutterSnapshot: Equatable {
        let capturing: Bool
        let recording: Bool
    }

    #if DEBUG
    /// Test support: snapshot rebuilds so far.
    private(set) var snapshotPasses = 0
    #endif

    func handle(_ msg: Message) async {
        await route(msg)
        // A frame is routed and acked; it changes nothing a snapshot reads.
        // Rebuilding them N×30 times a second would be the actor's main job.
        if msg is RemoteCmd.OnFrame { return }
        #if DEBUG
        snapshotPasses += 1
        #endif
        publishChangedSnapshots()
    }

    private func publishChangedSnapshots() {
        let lanes = laneSnapshot()
        let shutter = shutterSnapshot()
        let rig = rigSettingsSnapshot()
        let availablePeers = available.peers

        let lanesChanged = lanes != publishedLanes
        let shutterChanged = shutter != publishedShutter
        let rigChanged = rig != publishedRig
        // MCPeerID equality is key-hash only, so a re-delivered peer carrying
        // its resolved name compares equal to its hash-placeholder self — the
        // add-camera sheet shows names, so the diff must see them too.
        let availableChanged = availablePeers != publishedAvailable
            || availablePeers.map(\.displayName) != publishedAvailable?.map(\.displayName)
        guard lanesChanged || shutterChanged || rigChanged || availableChanged else { return }
        publishedLanes = lanes
        publishedShutter = shutter
        publishedRig = rig
        publishedAvailable = availablePeers

        let display = display
        OperationQueue.main.addOperation {
            if lanesChanged { display?.applyLanes(lanes) }
            if shutterChanged {
                display?.applyShutterState(capturing: shutter.capturing, recording: shutter.recording)
            }
            if rigChanged { display?.applyRigSettings(rig) }
            if availableChanged { display?.applyAvailablePeers(availablePeers) }
        }
    }

    private func shutterSnapshot() -> ShutterSnapshot {
        // A photo in flight and a start-ack window both read as "working, not
        // yet done" on the shutter; REC (and its timer) appear only once every
        // target camera has committed.
        let capturing: Bool
        switch state {
        case .capturingPhoto, .startingRecording: capturing = true
        default: capturing = false
        }
        // The rig is recording iff ANY camera reports a live recording (the
        // union of lane truth) or a take is mid-protocol — fact ∨ intent,
        // never memory. A director that rejoined mid-take gets its Stop
        // control back from the lanes alone. Timers live on the tiles: each
        // camera's own tick, no rig-wide time.
        let rolling = order.compactMap { links[$0] }.filter { $0.isRecording }
        let inTake: Bool
        switch state {
        case .recording, .stoppingRecording: inTake = true
        default: inTake = false
        }
        return ShutterSnapshot(capturing: capturing, recording: inTake || !rolling.isEmpty)
    }

    private func route(_ msg: Message) async {
        switch msg {
        case let connected as OnConnectToDevice:
            handlePeerConnected(connected.peer)

        case let disconnected as DisconnectPeer:
            if let peer = disconnected.peer { handlePeerDisconnected(peer) }

        case let found as UICmd.BrowserFoundPeer:
            handleBrowserFound(found.peer)

        case let lost as UICmd.BrowserLostPeer:
            _ = available.remove(lost.peer)

        case let routed as RoutedMessage:
            await handleRouted(routed.message, from: routed.peer)

        case let frame as RemoteCmd.OnFrame:
            handleFrame(frame)

        case let started as ResourceTransferStarted:
            handleResourceStarted(started)

        case let progressed as ResourceTransferProgressed:
            handleResourceProgressed(progressed)

        case let finished as ResourceTransferFinished:
            handleResourceFinished(finished)

        case let failed as ClipImportFailed:
            handleClipImportFailed(failed.peer)

        case let measured as ClockPongMeasured:
            storePong(measured.pong, t3: measured.t3, from: measured.peer)

        // --- UI commands (single-entry inbox) ---
        case let m as MCFlipCamera:
            logInfo("director: flip → \(m.target.displayName)")
            handleFlipCamera(target: m.target)
        case let m as MCSelectCameraDevice:
            logInfo("director: select device \(m.uniqueID) → \(m.target.displayName)")
            handleSelectCameraDevice(m.uniqueID, target: m.target)
        case let m as MCSetExposure:
            logInfo("director: exposure \(m.intent) → \(m.target.displayName)")
            handleSetExposure(m.intent, target: m.target)
        case let m as MCFocusAtPoint:
            logInfo("director: focus tap (\(m.x), \(m.y)) → \(m.target.displayName)")
            handleFocusAtPoint(x: m.x, y: m.y, target: m.target)
        case let m as MCToggleTorch:
            logInfo("director: torch → \(m.target.displayName)")
            handleToggleTorch(target: m.target)
        case let m as MCToggleFlash:
            logInfo("director: flash → \(m.target.displayName)")
            handleToggleFlash(target: m.target)
        case let z as MCSetZoom:
            // A drag, not a press — firehose level.
            logDebug("director: zoom \(z.factor) → \(z.target.displayName)")
            handleSetZoom(z.factor, target: z.target)
        case is MCCapturePhoto:
            logInfo("director: shutter tap (photo)")
            handleCapturePhoto()
        case is MCStartRecording:
            logInfo("director: shutter tap (record)")
            handleStartRecording()
        case is MCStopRecording:
            logInfo("director: shutter tap (stop)")
            handleStopRecording()
        case is MCAutomaticVideoQuality:
            logInfo("director: automatic video quality")
            handleAutomaticVideoQuality()
        case is MCAutomaticPhotoQuality:
            logInfo("director: automatic photo quality")
            handleAutomaticPhotoQuality()
        case let tick as MCTimerAdvance: advanceCountdown(generation: tick.generation)
        case let expired as MCAckTimeout: expireAcks(expired.captureID)
        case let expired as MCControlTimeout: expireControl(expired.peer, expired.action)
        case let q as MCSetVideoQuality:
            logInfo("director: video quality \(q.resolution)/\(q.frameRate) → all")
            handleSetVideoQuality(resolution: q.resolution, frameRate: q.frameRate)
        case let q as MCSetPhotoQuality:
            logInfo("director: photo quality \(q.format)/\(q.hdr) → all")
            handleSetPhotoQuality(format: q.format, hdr: q.hdr)
        case let m as MCSetCameraMode:
            handleSetCameraMode(m.mode)
        case let a as MCSetAspectRatio:
            logInfo("director: aspect \(a.ratio.displayName) → all")
            handleSetAspectRatio(a.ratio)
        case let p as MCSetPortrait:
            // A drag, not a press — firehose level, like zoom.
            logDebug("director: portrait f/\(p.aperture) → all")
            handleSetPortrait(aperture: p.aperture)
        case let t as MCSetRigTimer:
            logInfo("director: timer preset \(t.seconds)s")
            handleSetRigTimer(t.seconds)
        case let s as MCSetExposureControls:
            logInfo("director: exposure controls \(s.on ? "on" : "off")")
            handleSetExposureControls(s.on)
        case let s as MCSetRigStandby:
            logInfo("director: standby \(s.on ? "on" : "off") → rig")
            handleSetRigStandby(s.on)
        case let s as MCSetDualCamera:
            logInfo("director: both cameras \(s.on ? "on" : "off") → rig")
            handleSetDualCamera(s.on)
        case let c as MCPeerCommand:
            switch c.kind {
            case .focus, .invite, .remove, .disconnect, .retryCollection:
                logInfo("director: \(c.kind) → \(c.peer.displayName)")
            case .ackFrame:
                break
            case .nudgeFrame, .requestKeyframe, .reconnectTick, .capsRetryTick:
                logDebug("director: \(c.kind) → \(c.peer.displayName)")
            }
            switch c.kind {
            case .focus: handleSetFocusedPeer(c.peer)
            case .invite: handleInviteCamera(c.peer)
            case .remove: handleRemoveCamera(c.peer)
            case .disconnect: handleDisconnectCamera(c.peer)
            case .retryCollection: handleRetryCollection(c.peer)
            case .ackFrame, .nudgeFrame: handleRequestFrame(c.peer)
            case .requestKeyframe: handleRequestKeyframe(c.peer)
            case .reconnectTick: reBrowseIfStillMissing(c.peer)
            case .capsRetryTick: reRequestCapsIfStillMissing(c.peer)
            }

        case is UICmd.AppForegrounded:
            // Clocks freeze while backgrounded; the estimates are stale. Drop
            // them and re-measure, mirroring the frame path's foreground rearm.
            for link in links.values { link.clockEstimator.reset() }
            pingClocks()

        default:
            break
        }
    }

    /// A camera-addressed message that arrived with its source peer (Seam A).
    private func handleRouted(_ message: Message, from peer: MCPeerID) async {
        guard let link = links[peer] else { return }

        switch message {
        case let became as RemoteCmd.PeerBecameCamera:
            // Same-major-or-refuse, per camera. A refused camera is dropped
            // from the rig rather than silently streaming a peer we can't
            // fully drive.
            if !isPeerCompatible(became) {
                link.status = .failed
            }
            // A re-announce means the camera's session — and its report seq
            // domain — restarted; zero the cursor so its next report lands.
            link.lastStateReportSeq = 0
            // And its CLOCK samples are void: uptime clocks pause during
            // sleep, so offsets measured before a backgrounding are wrong by
            // the slept duration (the estimator's own contract — reset when
            // clocks may have moved). Fresh pings repopulate within seconds.
            link.clockEstimator.reset()

        case let report as RemoteCmd.CameraStateReport:
            // The lane's recording truth on its one channel — the REC badge
            // is DERIVED from it, never remembered from what was last
            // commanded. The instant is in the CAMERA's clock domain;
            // translate it with the lane's measured offset so the rig timer
            // never inherits cross-device wall-clock skew.
            guard report.seq > link.lastStateReportSeq else { break }
            link.lastStateReportSeq = report.seq
            switch report.state {
            case .recording(let elapsedMillis):
                link.recordingElapsedMillis = elapsedMillis
            case .idle:
                link.recordingElapsedMillis = nil
            }
            // Intent yields to unanimous fact: if the take machine still
            // believes a recording is running but every lane now reports
            // idle (cameras stop on their own — operator stop, disk full,
            // lock), the take is factually over: clear it, stop the rig
            // timer, re-arm the shutter. A stop mid-ack
            // (`.stoppingRecording`) is left to its own ack/timeout
            // machinery.
            if case .recording(let id, _) = state,
               !order.contains(where: { links[$0]?.isRecording == true }) {
                logInfo("director: every lane reports idle — take \(shortID(id)) ended without us")
                clearRecordingTake()
                state = .monitoring
            }

        case let caps as RemoteCmd.CameraCapabilitiesResp:
            // THE control-plane answer: the camera's full state, either the
            // reply to one of our control commands (`inReplyTo` names it) or
            // an unsolicited push (link-up, hotplug, a change the camera made
            // itself). One absorb serves both; the lane renders from it.
            logInfo("director: state from \(link.displayName) (\(caps.inReplyTo)) — torch=\(caps.torchOn), camera=\(caps.currentCamera)")
            link.capabilities = caps
            if let n = link.pending[caps.inReplyTo], n > 0 { link.pending[caps.inReplyTo] = n - 1 }
            if caps.inReplyTo == .setexposure { flushQueuedExposure(peer) }
            if let error = caps.error {
                // A refusal is said out loud — the state already reset the
                // control to the truth, so silence would read as "the
                // button does nothing".
                logWarning("director: \(caps.inReplyTo) refused by \(link.displayName) — \(error._domain)")
                showError("\(link.displayName): \(error._domain)")
            }
            if link.status != .failed { link.status = .linked }
            // A multicam-capable camera gets an immediate clock probe so its
            // offset is ready well before the first synced capture, and its
            // preview tier (full if focused, else thumbnail).
            if caps.inReplyTo == .requestcapabilities, link.supportsMulticam {
                sendTo(peer, RemoteCmd.ClockSyncPing(t0Millis: SyncClock.nowMillis()))
                pushProfile(to: peer)
            }
            // The rig's standby and aspect are settings, not events: a camera
            // whose reported state differs (joining, re-advertising, or reset
            // on its own) is brought back in line. Gated on the REPORTED
            // value, so a reply can never trigger the command that caused it.
            if rigPreviewMode == .standby, caps.supportsPreviewMode, caps.previewMode != .standby {
                sendControl(.setcamerapreviewmode, RemoteCmd.SetCameraPreviewMode(mode: .standby), to: peer)
            }
            if caps.aspectRatio != activeAspectRatio {
                sendControl(.setaspectratio, RemoteCmd.SetAspectRatio(aspectRatio: activeAspectRatio), to: peer)
            }
            // A camera that can't take Portrait drops the whole rig to Photo.
            if rigCameraMode == .Portrait && !rigSupportsPortrait() {
                handleSetCameraMode(.Photo)
            }
            // Mode pre-warm rides the same gate: reporting a mode is the
            // capability, and only a differing camera is commanded.
            if let reported = caps.cameraMode, reported != rigCameraMode {
                sendControl(.setcameramode, RemoteCmd.SetCameraMode(mode: rigCameraMode), to: peer)
            }
            // Portrait's aperture, on the same gate. A camera with
            // a SetPortrait still in flight is left alone until it answers:
            // mid-drag replies trail the ruler, and the last one settles it.
            // A camera with a narrower range narrows the rig, and every
            // camera follows.
            if let reported = caps.portrait {
                rigPortrait.adopt(reported)
                let narrowed = rigPortrait.fit(into: rigPortraitReport())
                for other in narrowed ? order : [peer]
                where links[other]?.pending[.setportrait, default: 0] == 0 {
                    sendPortraitCorrection(to: other)
                }
            }

        case let ack as RemoteCmd.ScheduledCaptureAck:
            resolvePhotoAck(from: peer, captureId: ack.captureId, success: ack.error == nil)

        case is RemoteCmd.TakePicAck:
            // The fallback (plain TakePic) path's positive ack (carries no id).
            resolvePhotoAck(from: peer, captureId: nil, success: true)

        case let resp as RemoteCmd.TakePicResp:
            if resp.error != nil {
                resolvePhotoAck(from: peer, captureId: nil, success: false)
            } else if let pic = resp.pic {
                // Auto-collect: the camera returned its (EXIF-stamped) still.
                // Save it to the director's library under the name it came with.
                collectPhoto(pic, named: resp.fileName, from: peer)
            }

        case let ack as RemoteCmd.ScheduledRecordingAck:
            resolveRecordingAck(from: peer, captureId: ack.captureId, isStop: ack.isStop,
                                failure: ack.failureMessage)

        case let ack as RemoteCmd.StartRecordingVideoAck:
            // The fallback (plain StartRecordingVideo) path's ack (no id).
            resolveRecordingAck(from: peer, captureId: nil, isStop: false, failure: ack.failureMessage)

        case is RemoteCmd.EndSession:
            // The camera is leaving on purpose — the goodbye ends its lane,
            // exactly as the 1:1 monitor treats it. Dropped without reconnect:
            // the transport disconnect that follows matches no lane and starts
            // no chase, and if the camera advertises again it becomes an
            // "available" candidate — never auto-rejoined.
            handleRemoveCamera(peer)
            if order.isEmpty {
                let display = display
                OperationQueue.main.addOperation { display?.exitMulticam() }
            }

        default:
            break
        }
    }

    // MARK: - Control commands: one gate, one deadline

    /// Every control command leaves through here. The lane counts it as in
    /// flight until the camera's state reply for that action lands, the send
    /// fails outright, or `controlReplyTimeout` passes — so the operator
    /// always learns what became of a tap. Never blocks: the rig's capture
    /// machine is untouched by control traffic.
    private func sendControl(_ action: RemoteShutter_CommandAction, _ msg: Message, to peer: MCPeerID) {
        guard let link = links[peer] else { return }
        guard sendTo(peer, msg) else {
            showError("\(link.displayName): \(NSLocalizedString("couldn't reach the camera", comment: "control send failed"))")
            return
        }
        link.pending[action, default: 0] += 1
        let timeout = controlReplyTimeout
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            self?.tell(MCControlTimeout(peer: peer, action: action))
        }
    }

    private func expireControl(_ peer: MCPeerID, _ action: RemoteShutter_CommandAction) {
        guard let link = links[peer], let n = link.pending[action], n > 0 else { return }
        link.pending[action] = n - 1
        logWarning("director: \(action) to \(link.displayName) unanswered after \(controlReplyTimeout)s")
        showError("\(link.displayName): \(NSLocalizedString("didn't answer", comment: "control reply deadline passed"))")
        if action == .setexposure { flushQueuedExposure(peer) }
    }

    /// A brief, non-blocking readout on the director screen.
    private func showError(_ message: String) {
        let display = display
        OperationQueue.main.addOperation { display?.showTransientError(message) }
    }

    private func handlePeerConnected(_ peer: MCPeerID) {
        if let existing = links[peer] {
            // A reconnecting lane came back — rehandshake and relight it. The
            // camera's session restarted, so anything cached about the OLD
            // session is stale: the stream tier must be re-pushed (the fresh
            // encoder starts at defaults), and the clock offset re-measured
            // (a rebooted device answers with a different clock).
            existing.status = .linked
            existing.lastSentProfile = nil
            existing.clockEstimator.reset()
        } else {
            order.append(peer)
            links[peer] = CameraLink(peerID: peer)
        }
        // It's in the rig now, so it's no longer an "available" candidate.
        _ = available.remove(peer)
        focusedPeer = focusedPeer ?? peer
        beginHandshake(with: peer)
    }

    private func handlePeerDisconnected(_ peer: MCPeerID) {
        guard let link = links[peer] else { return }
        // Degrade the tile, keep the rest of the rig recording/monitoring. The
        // controller stays browsing, so `browserDidFindPeer` re-invites.
        link.status = .reconnecting
        armReconnect(peer)
        laneLeftShot(peer)
    }

    /// A lane in play for a shot went away. A dead camera is never waited on:
    /// during the start-ack window the take is all-or-nothing, so the whole
    /// take aborts; during a photo or stop ack window the lane settles
    /// immediately instead of running out its timeout; during a countdown the
    /// locked set shrinks, and an emptied set cancels the countdown. (An
    /// established `.recording` is untouched — the rest of the rig keeps
    /// rolling, and the camera itself keeps recording through the drop.)
    private func laneLeftShot(_ peer: MCPeerID) {
        switch state {
        case .startingRecording:
            if takeTargets.contains(peer) {
                links[peer]?.captureOutcome = .failed
                abortRecordingStart()
            }
        case .capturingPhoto:
            if capturingLanes.contains(peer) {
                links[peer]?.captureOutcome = .failed
                finishLane(peer)
            }
        case .stoppingRecording:
            if capturingLanes.contains(peer) {
                links[peer]?.recordingElapsedMillis = nil
                finishLane(peer)
            }
        case .recording, .monitoring:
            break
        }
        if var armed = armedTargets, armed.remove(peer) != nil {
            armedTargets = armed
            if armed.isEmpty { cancelCountdown() }
        }
    }

    private func handleBrowserFound(_ peer: MCPeerID) {
        // A camera we are actively missing is auto-re-invited.
        if let link = links[peer], link.status == .reconnecting {
            multipeerService?.invitePeer(peer, timeout: reconnectInviteTimeout)
            return
        }
        // An unrelated fresh peer becomes a candidate for the "add camera"
        // sheet — it never auto-joins. `upsert` also handles a re-delivery
        // that upgrades the peer's name in place, so the sheet shows the
        // resolved name rather than the hash placeholder.
        guard links[peer] == nil else { return }
        available.upsert(peer)
    }

    /// Invite a discovered camera into the rig (the "add camera" flow). The
    /// tier cap is enforced by the UI before this is called.
    public nonisolated func inviteCamera(_ peer: MCPeerID) { tell(MCPeerCommand(.invite, peer)) }

    private func handleInviteCamera(_ peer: MCPeerID) {
        guard available.contains(peer) else { return }
        multipeerService?.invitePeer(peer, timeout: reconnectInviteTimeout)
    }

    /// The current number of cameras in the rig — a pure query the UI reads
    /// (directly, not through the inbox) to gate the add-camera paywall.
    func cameraCount() -> Int { order.count }

    /// Schedule a reconnect tick; the tick itself runs in the pump (ordered),
    /// so the only thing off-actor is the shared one-shot delay. The tick
    /// self-guards on lane status, so the task is fire-and-forget.
    private func armReconnect(_ peer: MCPeerID) {
        PeerReconnect.scheduleTick(after: reconnectRetryDelay) { [weak self] in
            self?.tell(MCPeerCommand(.reconnectTick, peer))
        }
    }

    private func reBrowseIfStillMissing(_ peer: MCPeerID) {
        guard links[peer]?.status == .reconnecting else { return }
        // Rebuild the browse so the lost peer is re-reported at a live address.
        multipeerService?.startBrowsingOnly()
    }

    private func handleFrame(_ frame: RemoteCmd.OnFrame) {
        guard let link = links[frame.peerId] else { return }
        if frame.codec == .vp9 { link.sawVP9 = true }
        // Route to exactly this lane's decoder (rendering isolation). The
        // camera's credit comes back through `ackFrame(for:)` once the lane has
        // consumed the frame, so the window paces the camera to this director.
        frameSinks[frame.peerId]?(frame)
    }

    /// A lane consumed a frame: return that camera's credit, and only that
    /// camera's, so no camera sends on a frame it didn't produce (Seam B).
    public nonisolated func ackFrame(for peer: MCPeerID) { tell(MCPeerCommand(.ackFrame, peer)) }

    // MARK: - Per-camera controls (target carried by the command)

    /// Framing controls are pure functions of their arguments: the UI names
    /// the camera it rendered the control for, and the command carries that
    /// target all the way to the wire. No routing register to go stale —
    /// `focusedPeer` is presentation state (tile size, stream tier), never
    /// command routing.
    public nonisolated func setZoom(_ factor: CGFloat, on peer: MCPeerID) {
        tell(MCSetZoom(factor, target: peer))
    }
    public nonisolated func toggleTorch(on peer: MCPeerID) { tell(MCToggleTorch(target: peer)) }
    public nonisolated func toggleFlash(on peer: MCPeerID) { tell(MCToggleFlash(target: peer)) }

    private func handleSetZoom(_ factor: CGFloat, target: MCPeerID) {
        sendControl(.setzoom, RemoteCmd.SetZoom(zoomFactor: factor), to: target)
    }

    private func handleToggleTorch(target: MCPeerID) {
        sendControl(.toggletorch, RemoteCmd.ToggleTorch(), to: target)
    }

    private func handleToggleFlash(target: MCPeerID) {
        sendControl(.toggleflash, RemoteCmd.ToggleFlash(), to: target)
    }

    /// Disconnect one camera from the rig: a purposeful goodbye (`EndSession`)
    /// to that peer only, then drop its lane and refocus. Disconnecting the
    /// last camera leaves the director screen.
    public nonisolated func disconnectCamera(_ peer: MCPeerID) { tell(MCPeerCommand(.disconnect, peer)) }

    private func handleDisconnectCamera(_ peer: MCPeerID) {
        guard links[peer] != nil else { return }
        sendTo(peer, RemoteCmd.EndSession())
        handleRemoveCamera(peer)
        if order.isEmpty {
            let display = display
            OperationQueue.main.addOperation { display?.exitMulticam() }
        }
    }

    /// Flip one camera between front and back. The camera decides whether a
    /// flip does anything; its state reply carries the refreshed
    /// capabilities back to that lane.
    public nonisolated func flipCamera(_ peer: MCPeerID) { tell(MCFlipCamera(target: peer)) }

    private func handleFlipCamera(target: MCPeerID) {
        guard links[target]?.status == .linked else { return }
        sendControl(.togglecamera, RemoteCmd.ToggleCamera(), to: target)
    }
    /// Switch one camera to a specific device by ID (a Mac with several
    /// cameras). Only sent to a peer whose capabilities carried a device list:
    /// selecting a device on a peer that has none is meaningless.
    public nonisolated func selectCameraDevice(_ uniqueID: String, on peer: MCPeerID) {
        tell(MCSelectCameraDevice(uniqueID: uniqueID, target: peer))
    }
    private func handleSelectCameraDevice(_ uniqueID: String, target: MCPeerID) {
        guard let link = links[target], link.status == .linked,
              link.capabilities?.cameraDevices.isEmpty == false else { return }
        sendControl(.selectcameradevice, RemoteCmd.SelectCameraDevice(uniqueID: uniqueID), to: target)
    }

    /// Tap-to-focus on one camera. The IAP gate lives on the view controller
    /// (mirrors the 1:1); here the command is dropped if that camera never
    /// advertised focus support.
    public nonisolated func focusCamera(_ peer: MCPeerID, x: Float, y: Float) {
        tell(MCFocusAtPoint(x: x, y: y, target: peer))
    }

    private func handleFocusAtPoint(x: Float, y: Float, target: MCPeerID) {
        guard links[target]?.capabilities?.supportsFocusPoint == true else { return }
        sendTo(target, RemoteCmd.FocusAtPoint(x: x, y: y))
    }

    /// Exposure on one camera, like zoom. Dropped unless that camera's state
    /// carries an exposure block, and a manual intent additionally needs the
    /// block to say the device accepts custom exposure — a peer that can't
    /// honor the command is never sent one.
    public nonisolated func setExposure(_ intent: ExposureIntent, on peer: MCPeerID) {
        tell(MCSetExposure(intent, target: peer))
    }

    private func handleSetExposure(_ intent: ExposureIntent, target: MCPeerID) {
        guard let link = links[target], let exposure = link.capabilities?.exposure else { return }
        if case .manual = intent, !exposure.supportsManual { return }
        // Latest wins, one at a time: while a SetExposure is in flight the
        // newest ask waits, folded into whatever was already waiting.
        if link.pending[.setexposure, default: 0] > 0 {
            link.queuedExposure = link.queuedExposure?.coalesced(with: intent) ?? intent
            return
        }
        sendControl(.setexposure, RemoteCmd.SetExposure(intent: intent), to: target)
    }

    /// Sends the exposure that waited behind the one just settled, gated
    /// again on the camera's latest state.
    private func flushQueuedExposure(_ peer: MCPeerID) {
        guard let link = links[peer], link.pending[.setexposure, default: 0] == 0,
              let queued = link.queuedExposure else { return }
        link.queuedExposure = nil
        handleSetExposure(queued, target: peer)
    }

    func switchLens(_ lens: CameraLensType, on peer: MCPeerID) {
        sendControl(.switchlens, RemoteCmd.SwitchLens(lensType: lens), to: peer)
    }

    public nonisolated func setFocusedPeer(_ peer: MCPeerID) { tell(MCPeerCommand(.focus, peer)) }

    private func handleSetFocusedPeer(_ peer: MCPeerID) {
        guard links[peer] != nil else { return }
        focusedPeer = peer
        // Retier previews: the newly focused camera goes full-size, the rest
        // (including the one that just lost focus) drop to thumbnail.
        for p in order { pushProfile(to: p) }
    }

    /// The preview tier a camera should be on: full for the focused lane,
    /// thumbnail for the rest.
    private func desiredProfile(for peer: MCPeerID) -> StreamProfile {
        peer == focusedPeer ? .focused : .thumbnail
    }

    /// Push a camera its preview profile, but only when it actually changes —
    /// and only to a multicam-capable peer (an old peer would misread the
    /// unknown action).
    private func pushProfile(to peer: MCPeerID) {
        guard let link = links[peer], link.supportsMulticam else { return }
        let profile = desiredProfile(for: peer)
        guard link.lastSentProfile != profile else { return }
        link.lastSentProfile = profile
        sendTo(peer, RemoteCmd.SetStreamProfile(
            maxLongEdge: Int(profile.maxLongEdge),
            bitrateKbps: Int(profile.bitrateKbps),
            fps: Int(profile.fps)))
    }

    /// Logically remove a camera from the rig. The QUIC session has no
    /// per-peer teardown, so this stops the lane (no more acks/handshakes) and
    /// drops it from the UI; the peer times out on its side. A true per-peer
    /// disconnect needs a transport API and is out of scope here.
    public nonisolated func removeCamera(_ peer: MCPeerID) { tell(MCPeerCommand(.remove, peer)) }

    private func handleRemoveCamera(_ peer: MCPeerID) {
        // A phone's second camera lives on the phone's connection: when the
        // phone leaves the rig, that lane leaves with it rather than waiting
        // for a device that is not coming back.
        let leaving = LanePeer.split(peer).lane == 0
            ? order.filter { $0 == peer || LanePeer.split($0).device == peer }
            : [peer]
        for lane in leaving {
            laneLeftShot(lane)
            links[lane] = nil
            frameSinks[lane] = nil
        }
        order.removeAll { leaving.contains($0) }
        if let focused = focusedPeer, leaving.contains(focused) { focusedPeer = order.first }
    }

    // MARK: - Synced photo capture (all cameras)

    /// Test seams.
    func setCaptureAckTimeout(_ t: TimeInterval) { captureAckTimeout = t }
    func setControlReplyTimeout(_ t: TimeInterval) { controlReplyTimeout = t }
    func pendingForTesting(_ peer: MCPeerID, _ action: RemoteShutter_CommandAction) -> Int { links[peer]?.pending[action] ?? 0 }
    func captureStateForTesting() -> (id: String, remaining: Int)? {
        if case .capturingPhoto(let id, let remaining) = state { return (id, remaining) }
        return nil
    }
    func recordingStateForTesting() -> (id: String, remaining: Int)? {
        if case .recording(let id, let remaining) = state { return (id, remaining) }
        return nil
    }
    func startingStateForTesting() -> (id: String, remaining: Int)? {
        if case .startingRecording(let id, let remaining) = state { return (id, remaining) }
        return nil
    }
    func recordingElapsedForTesting(_ peer: MCPeerID) -> UInt64? { links[peer]?.recordingElapsedMillis }
    func stoppingStateForTesting() -> (id: String, remaining: Int)? {
        if case .stoppingRecording(let id, let remaining) = state { return (id, remaining) }
        return nil
    }
    func captureOutcomeForTesting(_ peer: MCPeerID) -> CaptureOutcome? { links[peer]?.captureOutcome }
    func isRecordingForTesting(_ peer: MCPeerID) -> Bool { links[peer]?.isRecording ?? false }
    func availablePeersForTesting() -> [MCPeerID] { available.peers }
    func cameraCountForTesting() -> Int { order.count }
    func rigSettingsSnapshotForTesting() -> RigSettingsSnapshot { rigSettingsSnapshot() }

    /// Test seam: put a lane in the state a real handshake would — linked, with
    /// known multicam capability and (optionally) a known clock offset — so
    /// capture behavior can be asserted deterministically.
    func seedLaneForTesting(_ peer: MCPeerID, supportsMulticam: Bool, offsetMillis: Int64?) {
        guard let link = links[peer] else { return }
        link.status = .linked
        link.capabilities = RemoteCmd.CameraCapabilitiesResp(
            frontCamera: nil, backCamera: nil, currentCamera: .back,
            currentLens: .wideAngle, currentZoom: 1.0,
            supportsMulticam: supportsMulticam, error: nil)
        if let offsetMillis {
            // t0 == t3 == 0 → rtt 0, midpoint 0, so offset == cameraClock.
            link.clockEstimator.recordExchange(
                t0Millis: 0, cameraClockMillis: UInt64(bitPattern: offsetMillis), t3Millis: 0)
        }
    }

    /// The ready multicam cameras, in strip order.
    private func readyMulticamLanes() -> [CameraLink] {
        order.compactMap { links[$0] }.filter { $0.status == .linked && $0.supportsMulticam }
    }

    /// What one camera is told about a shot, beyond when to fire. Made, sent
    /// and dropped; nothing here is kept.
    private struct LaneShot {
        let captureID: String
        /// The camera's 1-based place among the shot's cameras.
        let cameraIndex: Int
        let fileName: String
        let firedAtUnixMillis: UInt64
    }

    /// Send a scheduled command to each target camera at a shared instant, each
    /// translated into that camera's own clock by its offset. Returns the
    /// captureID, whether the scheduled path was used, and the shared instant.
    /// `build` makes the per-lane message.
    private func fanOutScheduled(
        _ build: (_ fireAtCameraClock: UInt64, _ anchor: UInt64, _ shot: LaneShot) -> Message,
        fallback: (CameraLink) -> Message,
        lanes: [CameraLink]) -> (captureID: String, scheduled: Bool, anchorMillis: UInt64?) {
        let captureID = UUID().uuidString
        capturingLanes = Set(lanes.map(\.peerID))
        lastCaptureID = captureID
        for link in lanes { link.collection = .idle }

        if lanes.allSatisfy({ $0.latestOffset != nil }) {
            let fireAt = SyncClock.nowMillis() + captureLeadMillis
            // One wall-clock instant names the shot on every camera: the
            // one it fires at, `fireAt` on the wall clock.
            let firedAt = Date().addingTimeInterval(Double(captureLeadMillis) / 1000)
            for (index, link) in lanes.enumerated() {
                let offset = link.latestOffset?.offsetMillis ?? 0
                let shot = LaneShot(
                    captureID: captureID, cameraIndex: index + 1,
                    fileName: CaptureFileName.make(cameraName: link.peerID.displayName, firedAt: firedAt),
                    firedAtUnixMillis: UInt64(firedAt.timeIntervalSince1970 * 1000))
                sendTo(link.peerID, build(SyncClock.cameraMillis(atDirector: fireAt, offsetMillis: offset),
                                          fireAt, shot))
            }
            return (captureID, true, fireAt)
        } else {
            // A missing offset means we can't promise a sub-frame instant — fire
            // now on each camera, under the same shot id.
            for link in lanes { sendTo(link.peerID, fallback(link)) }
            return (captureID, false, nil)
        }
    }

    /// The lanes a firing shot addresses: the set the countdown locked (its
    /// still-ready members), or the ready lanes right now for an un-timed shot.
    private func shotLanes() -> [CameraLink] {
        let ready = readyMulticamLanes()
        guard let armed = armedTargets else { return ready }
        return ready.filter { armed.contains($0.peerID) }
    }

    /// Arm a timed shot: lock the target set and start the countdown. The
    /// ticks and the eventual capture address exactly this set.
    private func armCountdown(_ action: MulticamTimedAction) {
        armedTargets = Set(readyMulticamLanes().map(\.peerID))
        beginCountdown(action)
    }

    /// Fire a synced photo on every ready multicam camera. If the rig timer is
    /// set, run one director-side countdown first (fanned out so subjects see
    /// it), then fire. Scheduled at a shared instant when every clock offset is
    /// known; else a plain `TakePic` fan-out. No-op unless idle with a camera.
    public nonisolated func capturePhoto() { tell(MCCapturePhoto()) }

    private func handleCapturePhoto() {
        if countdown != nil { cancelCountdown(); return }
        // Nothing arms unless a camera is ready to shoot — a countdown must
        // never play on cameras that won't be asked to fire.
        guard case .monitoring = state, !readyMulticamLanes().isEmpty else { return }
        guard rigTimerSeconds > 0 else { performCapturePhoto(); return }
        armCountdown(.photo)
    }

    private func performCapturePhoto() {
        guard case .monitoring = state else { return }
        let targets = shotLanes()
        guard !targets.isEmpty else { return }
        for link in targets { link.captureOutcome = nil }

        // The "Send Media to Remote" setting (shared with the classic remote)
        // is read per shot: it decides whether each camera returns its still.
        let sendMedia = SendMediaPreference.isEnabled
        let fan = fanOutScheduled(
            { fire, anchor, shot in
                RemoteCmd.ScheduledCapture(fireAtCameraClockMillis: fire, anchorMillis: anchor,
                                           captureId: shot.captureID, sessionId: self.sessionID,
                                           cameraIndex: shot.cameraIndex, fileName: shot.fileName,
                                           firedAtUnixMillis: shot.firedAtUnixMillis,
                                           sendMediaToPeer: sendMedia)
            },
            fallback: { _ in RemoteCmd.TakePic(sender: nil, sendMediaToPeer: sendMedia) },
            lanes: targets)

        logInfo("director: photo \(shortID(fan.captureID)) → [\(names(targets.map(\.peerID)))]")
        state = .capturingPhoto(captureId: fan.captureID, acksRemaining: capturingLanes.count)
        armAckTimeout(fan.captureID)
    }

    /// Start a synced recording on every ready multicam camera (timer-gated).
    public nonisolated func startRecording() { tell(MCStartRecording()) }

    private func handleStartRecording() {
        // A second tap while acks are still being collected backs out of the
        // take (the timeout would settle it anyway; don't make the user wait).
        if case .startingRecording = state { abortRecordingStart(); return }
        if countdown != nil { cancelCountdown(); return }
        guard case .monitoring = state, !readyMulticamLanes().isEmpty else { return }
        guard rigTimerSeconds > 0 else { performStartRecording(); return }
        armCountdown(.record)
    }

    private func performStartRecording() {
        guard case .monitoring = state else { return }
        let targets = shotLanes()
        guard !targets.isEmpty else { return }
        for link in targets { link.captureOutcome = nil }

        let fan = fanOutScheduled(
            { fire, anchor, shot in
                RemoteCmd.ScheduledStartRecording(fireAtCameraClockMillis: fire, anchorMillis: anchor,
                                                  captureId: shot.captureID, sessionId: self.sessionID,
                                                  cameraIndex: shot.cameraIndex, fileName: shot.fileName,
                                                  firedAtUnixMillis: shot.firedAtUnixMillis)
            },
            fallback: { _ in RemoteCmd.StartRecordingVideo(sender: nil) },
            lanes: targets)

        takeTargets = targets.map(\.peerID)
        takeScheduled = fan.scheduled
        takeAnchorMillis = fan.anchorMillis
        logInfo("director: record-start \(shortID(fan.captureID)) → [\(names(targets.map(\.peerID)))]")
        state = .startingRecording(captureId: fan.captureID, acksRemaining: capturingLanes.count)
        armAckTimeout(fan.captureID)
    }

    /// Stop the synced recording on every rolling camera, anchored so the clips
    /// end together.
    public nonisolated func stopRecording() { tell(MCStopRecording()) }

    private func handleStopRecording() {
        // Reachable from `.recording` (the normal take) AND from `.monitoring`
        // when lanes report a live recording the take machine doesn't know
        // about (a director that rejoined mid-take): the same union that
        // shows the Stop control lets it act.
        let rolling = order.compactMap { links[$0] }.filter { $0.isRecording }
        switch state {
        case .recording:
            break
        case .monitoring where !rolling.isEmpty:
            break
        default:
            return
        }
        guard !rolling.isEmpty else {
            // Nothing is actually rolling (every rolling lane has dropped) —
            // there is no take left to stop, only a state to put right.
            clearRecordingTake()
            state = .monitoring
            return
        }

        // Same per-shot read as the photo: whether each camera pushes its clip.
        let sendMedia = SendMediaPreference.isEnabled
        let fan = fanOutScheduled(
            { fire, anchor, shot in
                RemoteCmd.ScheduledStopRecording(fireAtCameraClockMillis: fire, anchorMillis: anchor,
                                                 captureId: shot.captureID, sessionId: self.sessionID,
                                                 cameraIndex: shot.cameraIndex,
                                                 sendMediaToPeer: sendMedia)
            },
            fallback: { _ in RemoteCmd.StopRecordingVideo(sender: nil, sendMediaToPeer: sendMedia) },
            lanes: rolling)

        // A lane we can't hear will never ack — settle it now instead of
        // holding the rig on its timeout. The stop was still sent above, so
        // the camera ends its clip the moment it can hear us again.
        for link in rolling where link.status != .linked {
            link.recordingElapsedMillis = nil
            capturingLanes.remove(link.peerID)
        }
        if capturingLanes.isEmpty {
            clearRecordingTake()
            state = .monitoring
        } else {
            logInfo("director: record-stop \(shortID(fan.captureID)) → [\(names(Array(capturingLanes)))]")
            state = .stoppingRecording(captureId: fan.captureID, acksRemaining: capturingLanes.count)
            armAckTimeout(fan.captureID)
        }
    }

    // MARK: - Rig-wide quality ("the shot belongs to the rig")

    /// Test seams.
    func setTimerTickInterval(_ t: TimeInterval) { timerTickInterval = t }
    /// Advance the rig countdown one tick deterministically (production uses the
    /// one-shot Task; tests set a large interval and drive with this instead).
    /// Runs through `handle` so the publish epilogue fires like a real tick.
    func advanceTimerForTesting() async { await handle(MCTimerAdvance(generation: countdownGeneration)) }
    func countdownRemainingForTesting() -> Int? { countdown?.remaining }
    func activeVideoQualityForTesting() -> (VideoResolution, VideoFrameRate)? {
        activeVideoQuality.map { ($0.resolution, $0.frameRate) }
    }
    func rigTimerForTesting() -> Int { rigTimerSeconds }

    /// The current rig quality menu, computed from every connected lane's
    /// current-camera capabilities (the intersection model).
    func rigQualityMenu() -> RigQualityMenu {
        let menuLanes: [RigQualityMenu.Lane] = order.enumerated().compactMap { index, peer in
            guard let link = links[peer], link.status != .failed,
                  let info = link.capabilities?.getCurrentCameraInfo() else { return nil }
            return RigQualityMenu.Lane(name: link.displayName.isEmpty ? "Camera \(index + 1)" : link.displayName,
                                       info: info)
        }
        return RigQualityMenu(lanes: menuLanes)
    }

    /// Manual video pick — fans the chosen quality to every lane and records it
    /// as the active rig setting (first-class; not a mode you leave).
    public nonisolated func setVideoQuality(resolution: VideoResolution, frameRate: VideoFrameRate) {
        tell(MCSetVideoQuality(resolution, frameRate))
    }

    private func handleSetVideoQuality(resolution: VideoResolution, frameRate: VideoFrameRate) {
        activeVideoQuality = (resolution, frameRate)
        for peer in order {
            sendControl(.setvideoquality, RemoteCmd.SetVideoQuality(resolution: resolution, frameRate: frameRate), to: peer)
        }
    }

    public nonisolated func setPhotoQuality(format: PhotoFormat, hdr: HDRMode) {
        tell(MCSetPhotoQuality(format, hdr))
    }

    private func handleSetPhotoQuality(format: PhotoFormat, hdr: HDRMode) {
        activePhotoQuality = (format, hdr)
        for peer in order {
            sendControl(.setphotoquality, RemoteCmd.SetPhotoQuality(format: format, hdrMode: hdr), to: peer)
        }
    }

    /// Rig aspect ratio — every camera crops the same way, so the shot cuts
    /// together. No intersection needed (aspect is a crop, not a capability).
    public nonisolated func setAspectRatio(_ ratio: AspectRatio) { tell(MCSetAspectRatio(ratio)) }

    private func handleSetAspectRatio(_ ratio: AspectRatio) {
        activeAspectRatio = ratio
        for peer in order {
            sendControl(.setaspectratio, RemoteCmd.SetAspectRatio(aspectRatio: ratio), to: peer)
        }
    }

    /// The PHOTO/VIDEO toggle: pre-warm every capable camera's session
    /// configuration now, so the first shot after the flip is instant.
    public nonisolated func setCameraMode(_ mode: RecordingMode) { tell(MCSetCameraMode(mode)) }

    private func handleSetCameraMode(_ mode: RecordingMode) {
        rigCameraMode = mode
        switch mode {
        case .Photo: RigModePreference.mode = .photo
        case .Video: RigModePreference.mode = .video
        default: break
        }
        for peer in order {
            guard links[peer]?.capabilities?.cameraMode != nil else { continue }
            sendControl(.setcameramode, RemoteCmd.SetCameraMode(mode: mode), to: peer)
        }
    }

    /// Portrait's rig setting: the aperture of the blur. Fanned out to every
    /// camera that reports a Portrait block and differs; never sent to one
    /// without the block.
    public nonisolated func setPortrait(aperture: Float) {
        tell(MCSetPortrait(aperture: aperture))
    }

    private func handleSetPortrait(aperture: Float) {
        rigPortrait.aperture = aperture
        _ = rigPortrait.fit(into: rigPortraitReport())
        for peer in order { sendPortraitCorrection(to: peer) }
    }

    /// Bring one camera's Portrait aperture in line with the rig, from what
    /// it last reported. Silent when it already matches or has no block.
    private func sendPortraitCorrection(to peer: MCPeerID) {
        guard let aperture = rigPortrait.correction(for: links[peer]?.capabilities?.portrait) else { return }
        sendControl(.setportrait, RemoteCmd.SetPortrait(aperture: aperture), to: peer)
    }

    func rigPortraitForTesting() -> RigPortraitIntent { rigPortrait }

    /// "Automatic" / re-match: recompute best-in-intersection and apply it.
    public nonisolated func applyAutomaticVideoQuality() { tell(MCAutomaticVideoQuality()) }

    private func handleAutomaticVideoQuality() {
        let auto = rigQualityMenu().automaticVideo()
        handleSetVideoQuality(resolution: auto.resolution, frameRate: auto.frameRate)
    }

    public nonisolated func applyAutomaticPhotoQuality() { tell(MCAutomaticPhotoQuality()) }

    private func handleAutomaticPhotoQuality() {
        let auto = rigQualityMenu().automaticPhoto()
        handleSetPhotoQuality(format: auto.format, hdr: auto.hdr)
    }

    /// After caps change (new lane, device switch), flag any lane that can't
    // MARK: - Rig self-timer (inbox-driven countdown)

    public nonisolated func setRigTimer(_ seconds: Int) { tell(MCSetRigTimer(max(0, seconds))) }

    private func handleSetRigTimer(_ seconds: Int) {
        rigTimerSeconds = seconds
        TimerPreference.seconds = seconds
    }

    // MARK: - Exposure controls (the EXPOSURE tray tile)

    public nonisolated func setExposureControls(_ on: Bool) { tell(MCSetExposureControls(on)) }

    private func handleSetExposureControls(_ on: Bool) {
        exposureControlsOn = on
        ExposureControlsPreference.isOn = on
        guard !on else { return }
        // Through the latest-wins path, so Auto also replaces any Manual
        // still waiting to be sent.
        for (peer, link) in links {
            var inManual = link.capabilities?.exposure?.mode == .manual
            if case .manual = link.queuedExposure { inManual = true }
            if inManual { handleSetExposure(.auto(bias: 0), target: peer) }
        }
    }

    func exposureControlsForTesting() -> Bool { exposureControlsOn }

    // MARK: - Rig standby (camera-side preview on / standby)

    public nonisolated func setRigStandby(_ on: Bool) { tell(MCSetRigStandby(on)) }

    private func handleSetRigStandby(_ on: Bool) {
        rigPreviewMode = on ? .standby : .on
        RigStandbyPreference.isOn = on
        for (peer, link) in links where link.capabilities?.supportsPreviewMode == true {
            sendControl(.setcamerapreviewmode, RemoteCmd.SetCameraPreviewMode(mode: rigPreviewMode), to: peer)
        }
    }

    // MARK: - Both cameras (the DUAL tray tile)

    /// Ask every phone that can to shoot with its back and front cameras at
    /// once, or to go back to one. A phone that turns it on brings its
    /// second camera into the rig by itself, as a lane of its own
    /// (`LaneTransport.swift`); turning it off, that lane says goodbye. The
    /// tier cap is enforced by the UI before this is called.
    public nonisolated func setDualCamera(_ on: Bool) { tell(MCSetDualCamera(on)) }

    private func handleSetDualCamera(_ on: Bool) {
        // Read from the cameras' reports and sent only where it changes
        // something, so the tile can be tapped again while a phone answers.
        for (peer, link) in links where link.status != .failed {
            guard let reported = link.capabilities?.dualCamera, reported.enabled != on,
                  link.pending[.setdualcamera, default: 0] == 0 else { continue }
            sendControl(.setdualcamera, RemoteCmd.SetDualCamera(enabled: on), to: peer)
        }
    }

    /// How many cameras the rig would have with every capable phone shooting
    /// with both: what the UI holds against the tier cap before turning the
    /// mode on. A pure query, read directly like `cameraCount`.
    func cameraCountWithBothCameras() -> Int {
        order.count + links.values.filter {
            $0.status != .failed && $0.capabilities?.dualCamera?.enabled == false
        }.count
    }

    /// Begin a director-side countdown, fanned out to every camera so subjects
    /// see it, then fire the synced capture at zero. Each tick is a `tell` on
    /// the inbox (so it is ordered with everything else and visible to
    /// `waitForIdle`); the only Task is a one-shot sleep between ticks.
    private func beginCountdown(_ action: MulticamTimedAction) {
        countdownGeneration += 1
        countdown = (remaining: rigTimerSeconds, action: action)
        fanOutTimerTick(rigTimerSeconds)
        scheduleNextTick()
    }

    /// Cancel the running countdown: the shutter, tapped again while the rig is
    /// counting, is a cancel — the same gesture the 1:1 monitor honors. Every
    /// camera is told (a negative tick renders the "cancelled" overlay and
    /// restores its torch); nothing is captured.
    private func cancelCountdown() {
        countdownGeneration += 1
        timerTask.value?.cancel()
        countdown = nil
        for peer in countdownRecipients() { sendTo(peer, RemoteCmd.TimerCountdown(value: -1)) }
        armedTargets = nil
    }

    /// Advance one tick (pump-driven). Fires the capture at zero. A stale
    /// generation is a tick from a countdown that no longer exists — dropped.
    private func advanceCountdown(generation: Int) {
        guard generation == countdownGeneration, let c = countdown else { return }
        let remaining = c.remaining - 1
        fanOutTimerTick(remaining)
        if remaining > 0 {
            countdown = (remaining: remaining, action: c.action)
            scheduleNextTick()
        } else {
            countdown = nil
            switch c.action {
            case .photo: performCapturePhoto()
            case .record: performStartRecording()
            }
            armedTargets = nil // the locked set has served its shot
        }
    }

    /// One-shot: after `timerTickInterval`, enqueue the next tick. Production
    /// only — tests drive `advanceCountdown` directly via `advanceTimerForTesting`.
    private func scheduleNextTick() {
        let interval = timerTickInterval
        let generation = countdownGeneration
        timerTask.value?.cancel()
        timerTask.value = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.tell(MCTimerAdvance(generation: generation))
        }
    }

    private func fanOutTimerTick(_ remaining: Int) {
        for peer in countdownRecipients() { sendTo(peer, RemoteCmd.TimerCountdown(value: remaining)) }
    }

    /// The countdown plays only on the cameras that will be asked to shoot —
    /// never on a lane the locked target set doesn't contain.
    private func countdownRecipients() -> [MCPeerID] {
        guard let armed = armedTargets else { return order }
        return order.filter { armed.contains($0) }
    }

    /// Portrait is offered only when every live camera reports it; one camera
    /// that can't (an older build, a single-lens phone, a Mac) hides it.
    private func rigSupportsPortrait() -> Bool {
        let live = order.compactMap { links[$0] }.filter { $0.status != .failed }
        return !live.isEmpty && live.allSatisfy { $0.capabilities?.portrait != nil }
    }

    /// The tray's snapshot, derived on demand from the live lane set — never
    /// stored, so it cannot go stale when a camera joins or drops.
    private func rigSettingsSnapshot() -> RigSettingsSnapshot {
        let menu = rigQualityMenu()
        return RigSettingsSnapshot(
            timerSeconds: rigTimerSeconds,
            countdown: countdown?.remaining,
            activeVideo: activeVideoQuality.map {
                RigVideoSelection(resolution: $0.resolution, frameRate: $0.frameRate)
            },
            videoOptions: menu.videoPickerOptions(),
            heifAvailable: menu.supportsHEIF(),
            hdrAvailable: menu.supportsHDR(),
            heifBlockedBy: menu.lanesBlockingHEIF(),
            hdrBlockedBy: menu.lanesBlockingHDR(),
            activePhotoFormat: activePhotoQuality?.format,
            activeHDR: activePhotoQuality?.hdr,
            aspectRatio: activeAspectRatio,
            standbyAvailable: order.contains { peer in
                guard let link = links[peer], link.status != .failed else { return false }
                return link.capabilities?.supportsPreviewMode == true
            },
            standbyOn: rigPreviewMode == .standby,
            exposureAvailable: focusedPeer.flatMap { links[$0]?.capabilities?.exposure } != nil,
            exposureControlsOn: exposureControlsOn,
            dualCameraAvailable: dualCameraStates().isEmpty == false,
            dualCameraOn: dualCameraStates().contains { $0.enabled },
            portraitAvailable: rigSupportsPortrait(),
            portrait: rigPortraitReport())
    }

    /// The both-cameras switch of every live phone that has one.
    private func dualCameraStates() -> [DualCameraState] {
        order.compactMap { peer in
            guard let link = links[peer], link.status != .failed else { return nil }
            return link.capabilities?.dualCamera
        }
    }

    /// What the rig's aperture ruler shows, read from the cameras'
    /// reports, never from the tap: the focused camera's values first, and
    /// the range every camera accepts.
    private func rigPortraitReport() -> RigPortraitReport? {
        let live = order.filter { links[$0].map { $0.status != .failed } ?? false }
        let focusedFirst = live.filter { $0 == focusedPeer } + live.filter { $0 != focusedPeer }
        return RigPortraitReport(states: focusedFirst.compactMap { links[$0]?.capabilities?.portrait })
    }

    // MARK: Ack aggregation (shared across photo / start / stop)

    /// `captureId` nil = a fallback-path message that carries no id; a non-nil
    /// id must match the in-flight shot or the ack is a stray from a dead one.
    private func resolvePhotoAck(from peer: MCPeerID, captureId: String?, success: Bool) {
        guard case .capturingPhoto(let id, _) = state, capturingLanes.contains(peer),
              captureId == nil || captureId == id else { return }
        if success {
            logInfo("director: \(peer.displayName) acked photo \(shortID(id))")
        } else {
            logWarning("director: \(peer.displayName) NACKED photo \(shortID(id))")
        }
        links[peer]?.captureOutcome = success ? .captured : .failed
        finishLane(peer)
    }

    private func resolveRecordingAck(from peer: MCPeerID, captureId: String?,
                                     isStop: Bool, failure: String?) {
        switch state {
        case .startingRecording(let id, _) where !isStop:
            guard capturingLanes.contains(peer), captureId == nil || captureId == id else { return }
            if let failure {
                // All-or-nothing: one refusal voids the whole take. Said out
                // loud, so the operator knows which camera and why.
                logWarning("director: \(peer.displayName) NACKED record-start \(shortID(id)) — \(failure)")
                links[peer]?.captureOutcome = .failed
                showError("\(links[peer]?.displayName ?? peer.displayName): \(failure)")
                abortRecordingStart()
                return
            }
            logInfo("director: \(peer.displayName) acked record-start \(shortID(id))")
            // Seed at zero — the camera's first tick takes over within a
            // second.
            links[peer]?.recordingElapsedMillis = 0
            capturingLanes.remove(peer)
            if capturingLanes.isEmpty {
                // Every target committed — the rig is rolling, from the shared
                // fire instant.
                logInfo("director: rig rolling \(shortID(id))")
                state = .recording(captureId: id, acksRemaining: 0)
            } else {
                state = .startingRecording(captureId: id, acksRemaining: capturingLanes.count)
            }
        case .stoppingRecording(let id, _) where isStop:
            guard capturingLanes.contains(peer), captureId == nil || captureId == id else { return }
            links[peer]?.recordingElapsedMillis = nil
            finishLane(peer)
        default:
            break
        }
    }

    /// All-or-nothing abort: the take is void unless every target accepted.
    /// The stop goes to EVERY target — a camera whose ok-ack is still in
    /// flight gets stopped too, and one that never started refuses the stop
    /// harmlessly. Badging the lane that broke the take is the trigger site's
    /// job (nack, timeout, and disconnect know who to blame; the rest didn't fail).
    private func abortRecordingStart() {
        guard case .startingRecording(let id, _) = state else { return }
        logWarning("director: take \(shortID(id)) ABORTED — stop → [\(names(takeTargets))]")
        for peer in takeTargets {
            if takeScheduled {
                let fireAt = SyncClock.nowMillis() + captureLeadMillis
                let offset = links[peer]?.latestOffset?.offsetMillis ?? 0
                // An aborted take is void: nothing to collect, whatever the setting.
                sendTo(peer, RemoteCmd.ScheduledStopRecording(
                    fireAtCameraClockMillis: SyncClock.cameraMillis(atDirector: fireAt, offsetMillis: offset),
                    anchorMillis: fireAt,
                    captureId: id, sessionId: sessionID, cameraIndex: cameraIndex(of: peer),
                    sendMediaToPeer: false))
            } else {
                sendTo(peer, RemoteCmd.StopRecordingVideo(sender: nil, sendMediaToPeer: false))
            }
            links[peer]?.recordingElapsedMillis = nil
        }
        clearRecordingTake()
        state = .monitoring
    }

    private func clearRecordingTake() {
        capturingLanes.removeAll()
        takeTargets = []
        takeScheduled = false
        takeAnchorMillis = nil
    }

    /// Count one lane's answer and advance the aggregate. A photo or a stop
    /// that empties the set returns to monitoring. (Recording start acks are
    /// aggregated all-or-nothing in `resolveRecordingAck`, not here.)
    private func finishLane(_ peer: MCPeerID) {
        capturingLanes.remove(peer)
        let remaining = capturingLanes.count
        switch state {
        case .capturingPhoto(let id, _):
            state = remaining == 0 ? .monitoring : .capturingPhoto(captureId: id, acksRemaining: remaining)
        case .stoppingRecording(let id, _):
            if remaining == 0 {
                clearRecordingTake()
                state = .monitoring
            } else {
                state = .stoppingRecording(captureId: id, acksRemaining: remaining)
            }
        case .recording, .startingRecording, .monitoring:
            break
        }
    }

    private func armAckTimeout(_ captureID: String) {
        let timeout = captureAckTimeout
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            self?.tell(MCAckTimeout(captureID: captureID))
        }
    }

    /// Any camera silent past the deadline is settled so the aggregate always
    /// resolves: a silent photo lane failed; a silent recording-start lane
    /// voids the whole take (all-or-nothing); a silent stop lane is forced
    /// stopped.
    private func expireAcks(_ captureID: String) {
        let matches: Bool
        switch state {
        case .capturingPhoto(let id, _), .startingRecording(let id, _),
             .recording(let id, _), .stoppingRecording(let id, _):
            matches = id == captureID
        case .monitoring:
            matches = false
        }
        guard matches else { return }
        if !capturingLanes.isEmpty {
            logWarning("director: ack timeout \(shortID(captureID)) — silent: [\(names(Array(capturingLanes)))]")
        }

        switch state {
        case .startingRecording:
            for peer in capturingLanes { links[peer]?.captureOutcome = .failed }
            abortRecordingStart()
        case .capturingPhoto:
            for peer in capturingLanes { links[peer]?.captureOutcome = .failed }
            capturingLanes.removeAll()
            state = .monitoring
        case .stoppingRecording:
            for peer in capturingLanes { links[peer]?.recordingElapsedMillis = nil }
            clearRecordingTake()
            state = .monitoring
        case .recording, .monitoring:
            break // a rolling rig has no pending acks under all-or-nothing
        }
    }

    // MARK: - Auto-collect (footage back to the director)

    /// Test seams.
    func collectionStateForTesting(_ peer: MCPeerID) -> CameraLink.LaneCollectionState? { links[peer]?.collection }

    /// The lane's 1-based place in the strip.
    private func cameraIndex(of peer: MCPeerID) -> Int {
        (order.firstIndex(of: peer) ?? 0) + 1
    }

    /// Save a camera's returned still (already EXIF-stamped on the camera) to
    /// the director's library and mark the lane collected. `sentName` is the
    /// name the camera saved it under and sent back with it; a still that
    /// comes back without a usable one is named here, as a shot of its own.
    private func collectPhoto(_ data: Data, named sentName: String?, from peer: MCPeerID) {
        guard let link = links[peer] else { return }
        let fileName = sentName.flatMap { CaptureFileName.isValid($0) ? $0 : nil }
            ?? CaptureFileName.make(cameraName: peer.displayName, firedAt: Date())
        let name = CaptureFileName.photo(fileName, isHEIC: Self.isHEIC(data))
        link.collection = .collected
        photoSaver(data, name) { saved in
            if saved { CaptureTally.recordAndMaybeRequestReview() }
        }
    }

    private func handleResourceStarted(_ started: ResourceTransferStarted) {
        guard let link = links[started.peer] else { return }
        link.collection = .transferring(0)
        // The transport moves `Progress` once per chunk; whole percents are
        // all the ring can show, so that is all that enters the inbox.
        let peer = started.peer
        link.transferWatch = started.progress.publisher(for: \.fractionCompleted)
            .map { Int($0 * 100) }
            .removeDuplicates()
            .sink { [weak self] percent in
                self?.tell(ResourceTransferProgressed(peer: peer, fraction: Double(percent) / 100))
            }
    }

    /// A tick already in the inbox when the transfer finished must not drag a
    /// settled lane back to transferring, so only a running transfer moves.
    private func handleResourceProgressed(_ progressed: ResourceTransferProgressed) {
        guard let link = links[progressed.peer], case .transferring = link.collection else { return }
        link.collection = .transferring(progressed.fraction)
    }

    private func handleResourceFinished(_ finished: ResourceTransferFinished) {
        guard let link = links[finished.peer] else {
            // No lane owns this transfer any more (camera removed mid-flight);
            // still delete the temp file the transport handed us.
            finished.localURL.map(Self.discardTempFile)
            return
        }
        link.transferWatch = nil
        // The camera holds `.cameraTransmittingVideo` — where every capture
        // command is dropped — until the receiver confirms the transfer with
        // this echo (the 1:1 monitor's contract). Sent on failure too: the
        // camera returns to `.camera`, where the collection retry
        // (`RequestVideoResend`) is still answered.
        sendTo(finished.peer, RemoteCmd.StopRecordingVideoResp(error: finished.error.map { $0 as NSError }))
        guard finished.error == nil, let localURL = finished.localURL else {
            // Footage is still safe on the camera; the tile offers a retry. Any
            // partial temp file is ours to clean up.
            finished.localURL.map(Self.discardTempFile)
            link.collection = .failed
            return
        }
        link.collection = .collected
        // The camera names the resource with the shot's file name, so save it
        // under that; QuickTime sync metadata rides inside the .mov itself. The
        // controller owns `localURL` until `saveVideoToLibrary` either moves it
        // into the library or deletes it.
        saveVideoToLibrary(at: localURL, originalFilename: finished.name, from: finished.peer)
    }

    /// Seam: moves a landed clip into Photos (`VideoLibraryImport.move`);
    /// tests substitute an importer that reports an outcome without Photos.
    var videoImporter: (URL, String, @escaping (VideoLibraryImport.Outcome) -> Void) -> Void = {
        VideoLibraryImport.move($0, originalFilename: $1, completion: $2)
    }
    func setVideoImporter(_ importer: @escaping (URL, String, @escaping (VideoLibraryImport.Outcome) -> Void) -> Void) {
        videoImporter = importer
    }

    /// Seam: writes a collected still into Photos (`savePhotoToLibrary`);
    /// tests substitute a saver that reports an outcome without Photos.
    var photoSaver: (Data, String, @escaping (Bool) -> Void) -> Void = {
        MulticamController.savePhotoToLibrary($0, originalFilename: $1, completion: $2)
    }
    func setPhotoSaver(_ saver: @escaping (Data, String, @escaping (Bool) -> Void) -> Void) {
        photoSaver = saver
    }

    /// A clip that reached the director but could not be moved into Photos
    /// is a FAILED collection: the lane's tile shows it and offers the retry
    /// (the camera still holds the file — multicam clips are copied, not
    /// moved, on the camera).
    private func handleClipImportFailed(_ peer: MCPeerID) {
        guard let link = links[peer], link.collection == .collected else { return }
        link.collection = .failed
    }

    /// The transport hands the director a temp file per received clip; the
    /// controller owns it and must not leak it on any path that doesn't move it
    /// into the photo library.
    private static func discardTempFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Re-request a failed lane's footage (the camera still holds it).
    public nonisolated func retryCollection(for peer: MCPeerID) { tell(MCPeerCommand(.retryCollection, peer)) }

    private func handleRetryCollection(_ peer: MCPeerID) {
        guard let link = links[peer], link.collection == .failed else { return }
        link.collection = .transferring(0)
        sendTo(peer, RemoteCmd.RequestVideoResend(captureId: lastCaptureID ?? ""))
    }

    private static func isHEIC(_ data: Data) -> Bool {
        data.count > 12 && data[4] == 0x66 && data[5] == 0x74 && data[6] == 0x79 && data[7] == 0x70
    }

    private static func savePhotoToLibrary(_ data: Data, originalFilename: String,
                                           completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization { status in
            guard status == .authorized else {
                completion(false)
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = originalFilename
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: options)
                RemoteShutterAlbum.add(request)
            }, completionHandler: { ok, _ in
                print(ok ? "Director collected photo \(originalFilename)" : "collect photo failed")
                completion(ok)
            })
        }
    }

    private func saveVideoToLibrary(at url: URL, originalFilename: String, from peer: MCPeerID) {
        videoImporter(url, originalFilename) { [weak self] outcome in
            switch outcome {
            case .saved:
                CaptureTally.recordAndMaybeRequestReview()
            case .accessDenied:
                DispatchQueue.main.async { showPhotosAccessDeniedModal(for: .video) }
                self?.tell(ClipImportFailed(peer: peer))
            case .failed(let error):
                logWarning("Director could not save clip \(originalFilename): \(String(describing: error))")
                self?.tell(ClipImportFailed(peer: peer))
            }
        }
    }

    /// A lane's stall watchdog fired — re-request a frame to unstick just that
    /// camera's pump (the others are unaffected).
    public nonisolated func nudgeFrame(for peer: MCPeerID) { tell(MCPeerCommand(.nudgeFrame, peer)) }

    /// One `RequestFrame` to one camera: a credit for a consumed frame, or a
    /// stall nudge. The camera's window treats a stray one as a no-op.
    private func handleRequestFrame(_ peer: MCPeerID) {
        guard links[peer] != nil else { return }
        sendTo(peer, RemoteCmd.RequestFrame(sender: nil))
    }

    /// A lane's decoder desynced — force a keyframe, but only from a camera
    /// that has proven it speaks VP9 (else an old peer reads the unknown
    /// action as TakePicture). Mirrors the 1:1 `requestKeyframeIfVP9` gate.
    public nonisolated func requestKeyframe(for peer: MCPeerID) { tell(MCPeerCommand(.requestKeyframe, peer)) }

    private func handleRequestKeyframe(_ peer: MCPeerID) {
        guard links[peer]?.sawVP9 == true else { return }
        sendTo(peer, RemoteCmd.RequestKeyframe(sender: nil), mode: .reliable)
    }

    // MARK: - Clock sync

    private func startClockSyncLoop() {
        clockSyncTask.value?.cancel()
        let interval = clockSyncInterval
        clockSyncTask.value = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                await self.pingClocks()
            }
        }
    }

    private func pingClocks() {
        for peer in order where links[peer]?.supportsMulticam == true {
            sendTo(peer, RemoteCmd.ClockSyncPing(t0Millis: SyncClock.nowMillis()))
        }
    }

    // MARK: - Sending

    @discardableResult
    private func sendTo(_ peer: MCPeerID, _ msg: Message,
                        mode: MCSessionSendDataMode = .reliable) -> Bool {
        let ok = transportShared.value?.send(msg, to: [peer], mode: mode) ?? false
        if !ok { logWarning("director: send \(type(of: msg)) → \(peer.displayName) FAILED") }
        return ok
    }

    /// Log helpers: peers by display name, capture ids by their first 8 chars.
    private func names(_ peers: [MCPeerID]) -> String {
        peers.map(\.displayName).joined(separator: ", ")
    }
    private func shortID(_ id: String) -> String { String(id.prefix(8)) }

    // MARK: - Snapshots

    // Each lane declares its own snapshot (see `CameraLink.snapshot`); the
    // controller gathers them in order, deriving the cross-cutting fields —
    // `isFocused` from `focusedPeer`, the re-match badge from the active rig
    // quality — at render time. Never stored, never synced.
    private func laneSnapshot() -> [MulticamLaneInfo] {
        order.compactMap { peer in
            guard let link = links[peer] else { return nil }
            let needsRematch: Bool
            if let active = activeVideoQuality,
               let info = link.capabilities?.getCurrentCameraInfo() {
                needsRematch = !RigQualityMenu.cameraCanMatch(
                    info, resolution: active.resolution, frameRate: active.frameRate)
            } else {
                needsRematch = false
            }
            return link.snapshot(isFocused: peer == focusedPeer, needsQualityRematch: needsRematch)
        }
    }

    private func isPeerCompatible(_ became: RemoteCmd.RoleAnnouncement) -> Bool {
        PeerAppCompatibility.isCompatible(remoteShortVersion: became.shortVersion)
    }
}

/// Wraps a camera-addressed inbound message with its source peer, so the
/// nonisolated delegate can enqueue routing work onto the FIFO inbox without
/// losing the `from` that Seam A preserved.
final class RoutedMessage: Message, @unchecked Sendable {
    let message: Message
    let peer: MCPeerID
    init(message: Message, peer: MCPeerID) {
        self.message = message
        self.peer = peer
        super.init(sender: nil)
    }
}

/// A clock-sync pong with its arrival time already stamped at receipt, so the
/// RTT is measured before inbox queuing but the record is still ordered.
final class ClockPongMeasured: Message, @unchecked Sendable {
    let pong: RemoteCmd.ClockSyncPong
    let t3: UInt64
    let peer: MCPeerID
    init(pong: RemoteCmd.ClockSyncPong, t3: UInt64, peer: MCPeerID) {
        self.pong = pong
        self.t3 = t3
        self.peer = peer
        super.init(sender: nil)
    }
}

// MARK: - MultipeerServiceDelegate

extension MulticamController: MultipeerServiceDelegate {

    public nonisolated func didReceiveMessage(_ message: Message, from peer: MCPeerID) {
        // Stamp the pong's arrival time (`t3`) here, at receipt, so the RTT is
        // measured before any queuing — then route it through the inbox like
        // everything else, so ordering and `waitForIdle` hold. Everything else
        // carries its source through `RoutedMessage`.
        if let pong = message as? RemoteCmd.ClockSyncPong {
            tell(ClockPongMeasured(pong: pong, t3: SyncClock.nowMillis(), peer: peer))
            return
        }
        tell(RoutedMessage(message: message, peer: peer))
    }

    private func storePong(_ pong: RemoteCmd.ClockSyncPong, t3: UInt64, from peer: MCPeerID) {
        guard let link = links[peer] else { return }
        link.clockEstimator.recordExchange(
            t0Millis: pong.echoT0Millis,
            cameraClockMillis: pong.cameraClockMillis,
            t3Millis: t3)
    }

    public nonisolated func didReceiveFrameRequest(_ request: RemoteCmd.RequestFrame) {
        // The director never sends frames, so a frame-credit ack is a no-op.
    }

    public nonisolated func didReceiveFrame(_ frame: RemoteCmd.SendFrame, from peer: MCPeerID) {
        tell(RemoteCmd.OnFrame(forwarding: frame, from: peer))
    }

    public nonisolated func peerDidConnect(_ peer: MCPeerID) {
        tell(OnConnectToDevice(peer: peer, sender: nil))
    }

    public nonisolated func peerDidDisconnect(_ peer: MCPeerID) {
        tell(DisconnectPeer(peer: peer, sender: nil))
    }

    public nonisolated func didDetectIncompatibility() {}

    public nonisolated func browserDidFindPeer(_ peer: MCPeerID) {
        tell(UICmd.BrowserFoundPeer(peer: peer))
    }

    public nonisolated func browserDidLosePeer(_ peer: MCPeerID) {
        tell(UICmd.BrowserLostPeer(peer: peer))
    }

    public nonisolated func browserDidFail(_ error: Error) {}
    public nonisolated func advertiserDidFail(_ error: Error) {}

    public nonisolated func didStartReceivingResource(name: String, from peer: MCPeerID, progress: Progress) {
        tell(ResourceTransferStarted(peer: peer, name: name, progress: progress))
    }

    public nonisolated func didFinishReceivingResource(name: String, from peer: MCPeerID, at localURL: URL?, error: Error?) {
        tell(ResourceTransferFinished(peer: peer, name: name, localURL: localURL, error: error))
    }
}

/// A footage transfer from one camera started (carries a `Progress` to observe).
final class ResourceTransferStarted: Message, @unchecked Sendable {
    let peer: MCPeerID
    let name: String
    let progress: Progress
    init(peer: MCPeerID, name: String, progress: Progress) {
        self.peer = peer; self.name = name; self.progress = progress
        super.init(sender: nil)
    }
}

/// A running footage transfer crossed a whole percent.
final class ResourceTransferProgressed: Message, @unchecked Sendable {
    let peer: MCPeerID
    let fraction: Double
    init(peer: MCPeerID, fraction: Double) {
        self.peer = peer; self.fraction = fraction
        super.init(sender: nil)
    }
}

/// A footage transfer from one camera finished (or failed).
final class ResourceTransferFinished: Message, @unchecked Sendable {
    let peer: MCPeerID
    let name: String
    let localURL: URL?
    let error: Error?
    init(peer: MCPeerID, name: String, localURL: URL?, error: Error?) {
        self.peer = peer; self.name = name; self.localURL = localURL; self.error = error
        super.init(sender: nil)
    }
}

/// The Photos import of a collected clip failed (inbox message so the lane
/// state changes on the pump, like every other state change).
final class ClipImportFailed: Message, @unchecked Sendable {
    let peer: MCPeerID
    init(peer: MCPeerID) { self.peer = peer; super.init(sender: nil) }
}

// MARK: - Director UI-command messages (single-entry inbox)
//
// Every UI intent is a message on the same FIFO inbox as transport events, so
// there is one arrival-ordered stream and one place state changes — the pump.
// (`install`/`setDisplay` stay direct: they run before the pump matters.)

enum MulticamTimedAction { case photo, record }

final class MCCapturePhoto: Message, @unchecked Sendable {}
final class MCFlipCamera: Message, @unchecked Sendable {
    let target: MCPeerID
    init(target: MCPeerID) { self.target = target; super.init(sender: nil) }
}
final class MCSelectCameraDevice: Message, @unchecked Sendable {
    let uniqueID: String
    let target: MCPeerID
    init(uniqueID: String, target: MCPeerID) {
        self.uniqueID = uniqueID; self.target = target
        super.init(sender: nil)
    }
}
final class MCFocusAtPoint: Message, @unchecked Sendable {
    let x: Float
    let y: Float
    let target: MCPeerID
    init(x: Float, y: Float, target: MCPeerID) {
        self.x = x; self.y = y; self.target = target
        super.init(sender: nil)
    }
}
final class MCStartRecording: Message, @unchecked Sendable {}
final class MCStopRecording: Message, @unchecked Sendable {}
final class MCAutomaticVideoQuality: Message, @unchecked Sendable {}
final class MCAutomaticPhotoQuality: Message, @unchecked Sendable {}
final class MCTimerAdvance: Message, @unchecked Sendable {
    /// The countdown generation this tick belongs to (see `countdownGeneration`).
    let generation: Int
    init(generation: Int) { self.generation = generation; super.init(sender: nil) }
}

/// The capture-ack deadline for `captureID` passed — settle any silent lanes.
final class MCAckTimeout: Message, @unchecked Sendable {
    let captureID: String
    init(captureID: String) { self.captureID = captureID; super.init(sender: nil) }
}

/// The reply deadline for one control command passed.
final class MCControlTimeout: Message, @unchecked Sendable {
    let peer: MCPeerID
    let action: RemoteShutter_CommandAction
    init(peer: MCPeerID, action: RemoteShutter_CommandAction) {
        self.peer = peer; self.action = action
        super.init(sender: nil)
    }
}

final class MCPeerCommand: Message, @unchecked Sendable {
    enum Kind {
        case focus, invite, remove, disconnect, retryCollection
        case ackFrame, nudgeFrame, requestKeyframe, reconnectTick, capsRetryTick
    }
    let kind: Kind
    let peer: MCPeerID
    init(_ kind: Kind, _ peer: MCPeerID) { self.kind = kind; self.peer = peer; super.init(sender: nil) }
}

final class MCToggleTorch: Message, @unchecked Sendable {
    let target: MCPeerID
    init(target: MCPeerID) { self.target = target; super.init(sender: nil) }
}
final class MCToggleFlash: Message, @unchecked Sendable {
    let target: MCPeerID
    init(target: MCPeerID) { self.target = target; super.init(sender: nil) }
}
final class MCSetExposure: Message, @unchecked Sendable {
    let intent: ExposureIntent
    let target: MCPeerID
    init(_ intent: ExposureIntent, target: MCPeerID) {
        self.intent = intent; self.target = target
        super.init(sender: nil)
    }
}
final class MCSetZoom: Message, @unchecked Sendable {
    let factor: CGFloat
    let target: MCPeerID
    init(_ factor: CGFloat, target: MCPeerID) {
        self.factor = factor; self.target = target
        super.init(sender: nil)
    }
}

final class MCSetVideoQuality: Message, @unchecked Sendable {
    let resolution: VideoResolution
    let frameRate: VideoFrameRate
    init(_ resolution: VideoResolution, _ frameRate: VideoFrameRate) {
        self.resolution = resolution; self.frameRate = frameRate; super.init(sender: nil)
    }
}

final class MCSetPhotoQuality: Message, @unchecked Sendable {
    let format: PhotoFormat
    let hdr: HDRMode
    init(_ format: PhotoFormat, _ hdr: HDRMode) { self.format = format; self.hdr = hdr; super.init(sender: nil) }
}

final class MCSetCameraMode: Message, @unchecked Sendable {
    let mode: RecordingMode
    init(_ mode: RecordingMode) { self.mode = mode; super.init(sender: nil) }
}

final class MCSetAspectRatio: Message, @unchecked Sendable {
    let ratio: AspectRatio
    init(_ ratio: AspectRatio) { self.ratio = ratio; super.init(sender: nil) }
}

final class MCSetPortrait: Message, @unchecked Sendable {
    let aperture: Float
    init(aperture: Float) { self.aperture = aperture; super.init(sender: nil) }
}

final class MCSetExposureControls: Message, @unchecked Sendable {
    let on: Bool
    init(_ on: Bool) { self.on = on; super.init(sender: nil) }
}
final class MCSetRigStandby: Message, @unchecked Sendable {
    let on: Bool
    init(_ on: Bool) { self.on = on; super.init(sender: nil) }
}
final class MCSetDualCamera: Message, @unchecked Sendable {
    let on: Bool
    init(_ on: Bool) { self.on = on; super.init(sender: nil) }
}
final class MCSetRigTimer: Message, @unchecked Sendable {
    let seconds: Int
    init(_ seconds: Int) { self.seconds = seconds; super.init(sender: nil) }
}
