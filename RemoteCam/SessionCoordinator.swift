//
//  SessionCoordinator.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

// swiftlint:disable file_length cyclomatic_complexity function_body_length type_body_length
// The per-state message switches ARE the state machine — their width is the
// protocol's width, previously spread across seven Theater state files.

import Atomics
import Foundation
import MPCCompat
import Stormo
import Combine
import UIKit
import Photos

// MARK: - State

/// Which capture mode the director is in; shared with the tray and rig menu.
enum MonitorMode: Equatable {
    case photo
    case portrait
    case video

    /// The session configuration the cameras run for this mode.
    var recordingMode: RecordingMode {
        switch self {
        case .photo: return .Photo
        case .portrait: return .Portrait
        case .video: return .Video
        }
    }
}

/// The session's complete state space — every `become` state of the old
/// Theater machine as a compiler-checked case. Transient states carry their
/// timeout generation; states whose "stack parent" varies carry where they
/// return to.
enum SessionState: Equatable {
    case waitingForLobby
    case lobby
    case scanning
    /// The session peer's link ended and we want it back. Distinct from
    /// `scanning` because the difference matters later: scanning wants any
    /// peer, this wants one, and the machine put itself here rather than the
    /// user asking for it.
    case reconnecting(peer: MCPeerID)
    case connected

    // Camera family
    case camera
    case cameraTakingPic(sendMediaToPeer: Bool, generation: Int)
    case cameraRecordingVideo
    case cameraTransmittingVideo

    // Watch family (no transport, no lobby)
    case watchCamera
    case watchCameraTakingPic(generation: Int)
    case watchCameraStartingVideo(generation: Int)
    case watchCameraRecordingVideo(stopGeneration: Int?)

    /// The old state-name vocabulary, for tests and logs.
    var name: RemoteCamState {
        switch self {
        case .waitingForLobby: return .idle
        case .lobby: return .idle
        case .scanning: return .scanning
        case .reconnecting: return .reconnecting
        case .connected: return .connected
        case .camera: return .camera
        case .cameraTakingPic: return .cameraTakingPic
        case .cameraRecordingVideo: return .cameraRecordingVideo
        case .cameraTransmittingVideo: return .cameraTransmittingVideo
        case .watchCamera: return .watchRemoteCamera
        case .watchCameraTakingPic: return .watchRemoteCameraTakingPic
        case .watchCameraStartingVideo: return .watchRemoteCameraStartingVideo
        case .watchCameraRecordingVideo: return .watchRemoteCameraRecordingVideo
        }
    }

    /// The peer we are waiting for, when that is what we are doing.
    var awaitedPeer: MCPeerID? {
        if case .reconnecting(let peer) = self { return peer }
        return nil
    }

    /// The camera family. The camera is a SERVER: it holds its post through a
    /// peer drop (any of these states) and merely reports its truth; only the
    /// monitor — the dialer — treats a dead link as a reason to return to the
    /// scanner. `.reconnecting` is therefore a monitor-only state.
    var isCameraRole: Bool {
        switch self {
        case .camera, .cameraTakingPic, .cameraRecordingVideo, .cameraTransmittingVideo:
            return true
        default:
            return false
        }
    }
}

// MARK: - Internal messages

/// Deferred transitions — the old machine enqueued these back onto its mailbox
/// so already-queued messages could land in the current state first. The FIFO
/// inbox reproduces that exactly.
final class DeferredPopToCamera: Message, @unchecked Sendable {}
/// A deliberate exit (the scanner came on screen) observed mid-transfer.
final class DeferredPopAndScan: Message, @unchecked Sendable {}
/// Incompatibility detected by the transport (routed through the inbox — the
/// old code mutated state directly on the delegate thread).
final class IncompatibilityDetected: Message, @unchecked Sendable {}
/// Camera side: a scheduled multicam capture's fire time has arrived. Enqueued
/// by the off-actor delay task so the shutter is pulled by the message pump,
/// in order with every other state transition — never racing it.
final class FireScheduledCapture: Message, @unchecked Sendable {
    let metadata: CaptureSyncMetadata
    /// The director's "Send Media to Remote" setting for this shot.
    let sendMediaToPeer: Bool
    init(metadata: CaptureSyncMetadata, sendMediaToPeer: Bool) {
        self.metadata = metadata
        self.sendMediaToPeer = sendMediaToPeer
        super.init(sender: nil)
    }
}
/// Retry tick for the capabilities ladder.
final class RetryCapabilities: Message, @unchecked Sendable {
    let attempt: Int
    init(attempt: Int) {
        self.attempt = attempt
        super.init()
    }
}

// MARK: - Coordinator

/**
 The session state machine: a Swift actor with a FIFO inbox.

 Messages enter through `tell(_:)` (any thread, ordered) and are processed
 one at a time by the pump task — the same serialization contract as the
 Theater mailbox it replaces, but with the state space as a compiler-checked
 enum: adding an event and forgetting a state is now a build error, and
 dropped messages are explicit `default` branches instead of silent falls
 through a closure stack.
 */
public actor SessionCoordinator {

    // MARK: Inbox

    private nonisolated let inboxContinuation: Locked<AsyncStream<Message>.Continuation?> = Locked(nil)
    private nonisolated let pendingCount = ManagedAtomic(0)

    public init() {
        var continuation: AsyncStream<Message>.Continuation!
        let stream = AsyncStream<Message>(bufferingPolicy: .unbounded) { continuation = $0 }
        self.inboxContinuation.value = continuation
        let pending = pendingCount
        // The pump task keeps itself alive until the stream finishes (stop()),
        // so no reference is retained here.
        Task { [weak self] in
            for await msg in stream {
                guard let self else { break }
                await self.handle(msg)
                pending.wrappingDecrement(ordering: .relaxed)
            }
        }
    }

    /// Fire-and-forget, callable from any thread; delivery order is the call
    /// order (the stream continuation is the serialization point).
    public nonisolated func tell(_ msg: Message) {
        pendingCount.wrappingIncrement(ordering: .relaxed)
        inboxContinuation.value?.yield(msg)
    }

    /// Test support: suspends until every message enqueued so far is processed.
    public nonisolated func waitForIdle() async {
        while pendingCount.load(ordering: .relaxed) > 0 {
            await Task.yield()
        }
    }

    /// Shuts the session down: stops the transport and closes the inbox.
    /// Callable from deinit paths (any thread).
    public nonisolated func stop() {
        transportShared.value?.stopSession()
        inboxContinuation.value?.finish()
    }

    // MARK: State & context

    private(set) var state: SessionState = .waitingForLobby

    private var lobby: WeakScannerLobby?
    /// The camera as the screen handed it over.
    private var hostCtrl: CameraControlling?
    /// The camera this session drives right now: the one handed over, or the
    /// camera standing in for it while the phone shoots with both
    /// (`CameraControlling.activeControl`). Read fresh by every handler, so
    /// the swap needs no message of its own.
    private var ctrl: CameraControlling? {
        get { hostCtrl?.activeControl }
        set { hostCtrl = newValue }
    }

    /// Camera side: the sync metadata for a scheduled multicam capture that is
    /// about to fire. Set when `FireScheduledCapture` triggers the shutter and
    /// consumed by the next `OnPicture`, so exactly that photo is stamped and
    /// saved under the file name the director sent. Nil for ordinary
    /// single-camera captures, which save exactly as before.
    private var pendingSyncMetadata: CaptureSyncMetadata?
    /// The sync metadata for the multicam clip currently being recorded, used
    /// to name its auto-collect transfer and to stagger the send by camera
    /// index. Kept until the next recording so a director retry
    /// (`RequestVideoResend`) can re-send from `lastMulticamClipURL`.
    private var pendingVideoSyncMetadata: CaptureSyncMetadata?
    private var lastMulticamClipURL: URL?
    /// Per-camera transfer stagger, so N×4K clips don't all hit the link at once.
    private var multicamTransferStaggerSeconds: Double = 2
    /// Test seam.
    func setMulticamTransferStaggerForTesting(_ s: Double) { multicamTransferStaggerSeconds = s }

    /// How far in the past a scheduled fire time may be before the camera
    /// refuses it (clock error and one retransmit can nudge it slightly late;
    /// beyond this it is stale and would fire out of sync).
    private let scheduledCaptureMaxLatenessMillis: Int64 = 1000
    /// The director schedules fires ~150ms ahead (its `captureLeadMillis`); a
    /// computed wait beyond this bound is a CLOCK ERROR (skewed offset
    /// estimate — asymmetric congestion, a slept uptime clock), not an
    /// instruction. The camera never sleeps on a wrong clock: the wait is
    /// clamped and the take fires near-now, which for a bad estimate is far
    /// closer to the director's intent than the garbage instant.
    private let scheduledFireMaxFutureMillis: Int64 = 2000

    /// The clamped sleep for a scheduled fire, with a console note when the
    /// clamp engages — the one place a fire instant becomes a wait.
    private func scheduledFireDelayMillis(_ lateness: Int64) -> Int64 {
        let delay = max(0, -lateness)
        if delay > scheduledFireMaxFutureMillis {
            logWarning("scheduled fire \(delay)ms in the future — clock skew; clamped to \(scheduledFireMaxFutureMillis)ms")
            SessionDebug.note("⚠︎ scheduled fire +\(delay)ms — clock skew, clamped")
            return scheduledFireMaxFutureMillis
        }
        return delay
    }

    /// Camera side: who is driving this session. `.solo` is an ordinary 1:1
    /// session (or none yet); `.director` latches the first time any scheduled
    /// multicam command arrives, and is cleared when the session ends
    /// (`popToScanning`). It gates the ONE behavior change on the camera — keep
    /// recording through a director drop instead of stopping — so a
    /// single-camera session is never affected. A reconnect goes through
    /// `.reconnecting`, not teardown, so the latch survives a transient drop.
    private enum CameraDriver: Equatable {
        case solo
        case director
    }
    private var cameraDriver: CameraDriver = .solo

    /// Test support.
    func inMulticamSessionForTesting() -> Bool { cameraDriver == .director }

    /// Multicam director "collecting" mode. Off by default and only ever set
    /// by the scanner for the monitor role, so every
    /// non-multicam path is byte-identical. While set, a peer connecting in
    /// `.scanning` is accumulated (the machine stays scanning, keeps browsing)
    /// instead of transitioning to `.connected` and auto-advancing to the 1:1
    /// monitor; the scanner reads `multicamCollectedPeers` on "Start".
    private var multicamCollecting = false
    private var multicamCollectedPeers: [MCPeerID] = []
    /// Per-peer invite attempts during a multicam "Connect (N)" — the scanner
    /// invites the whole selected set at once, so retry/timeout is tracked per
    /// camera rather than through the single-peer `link`.
    private var multicamInviteAttempts: [MCPeerID: Int] = [:]

    /// Test support.
    func multicamCollectingForTesting() -> Bool { multicamCollecting }
    func multicamCollectedPeersForTesting() -> [MCPeerID] { multicamCollectedPeers }

    /// Test support.

    /// Test support: the generation of the most recently armed timeout.
    func currentTimeoutGeneration() -> Int { timeoutGeneration }

    /// Test support: the old state-name vocabulary.
    func currentStateName() -> RemoteCamState {
        state.name
    }

    /// Test support: the full state, for assertions the name vocabulary cannot
    /// express — a capture's `CapturePhase`, for one.
    func currentState() -> SessionState {
        state
    }

    /// Test support: place the machine directly into a state with context.
    func seed(state: SessionState,
              lobby: WeakScannerLobby? = nil,
              peer: MCPeerID? = nil,
              ctrl: CameraControlling? = nil) {
        self.state = state
        if let lobby { self.lobby = lobby }
        if let peer { self.link = .linked(peer) }
        if let ctrl { self.ctrl = ctrl }
    }

    /// Test support: the current standing with the session peer.
    func currentLink() -> PeerLink { link }

    // MARK: Seams (injectable for tests)

    var alertPresenter: AlertPresenting = UIAlertPresenter()
    var watchStatePusher: WatchStatePushing = WatchSessionManager.shared
    var isPhoneBackgrounded: () -> Bool = { AppActivityMonitor.shared.isBackgrounded }
    lazy var photoLibrarySaver: (Data) -> Void = { [weak self] data in
        self?.savePictureToLibrary(data)
    }
    /// Seconds left on a Watch-initiated self-timer (0 = none). Mirrored from
    /// `TimerCountdown` ticks so every watch push carries the live countdown.
    var watchCountdownRemaining: Int32 = 0

    func setAlertPresenter(_ presenter: AlertPresenting) { alertPresenter = presenter }
    func setReconnectRetryDelay(_ delay: TimeInterval) { reconnectRetryDelay = delay }
    func setPeerLinkStatus(_ status: PeerLinkStatus) { peerLinkStatus = status }
    func setWatchStatePusher(_ pusher: WatchStatePushing) { watchStatePusher = pusher }
    func setIsPhoneBackgrounded(_ provider: @escaping () -> Bool) { isPhoneBackgrounded = provider }
    func setPhotoLibrarySaver(_ saver: @escaping (Data) -> Void) { photoLibrarySaver = saver }
    func setMultipeerService(_ service: any MultipeerServiceProtocol) {
        multipeerService = service
        transportShared.value = service
    }

    // MARK: Transport

    var multipeerService: (any MultipeerServiceProtocol)?
    /// Lock-boxed mirror for the frame path (FrameSender sends from the
    /// capture data queue without entering the actor).
    let transportShared = Locked<(any MultipeerServiceProtocol)?>(nil)

    /// The frame streamer, wired by whichever screen owns the session's
    /// lifetime. Lock-boxed: the transport delegate routes `RequestFrame`
    /// acks to it directly from the delegate thread, bypassing the inbox
    /// (frame pacing must not queue behind state-machine work).
    let frameSenderShared = Locked<FrameSender?>(nil)
    var frameSender: FrameSender? { frameSenderShared.value }
    nonisolated func setFrameSender(_ sender: FrameSender?) { frameSenderShared.value = sender }

    var connectedPeers: [MCPeerID] { multipeerService?.connectedPeers ?? [] }

    /// The name this device advertised when it went online: the director
    /// sees the same one, so files named on both ends agree. Nil without a
    /// live transport.
    private var advertisedName: String? { multipeerService?.session?.myPeerID.displayName }

    /// How many cameras the collecting scanner has connected. The scanner
    /// reads this on "Start" to choose the single-camera vs director path.
    func multicamConnectedCount() -> Int { multicamCollecting ? connectedPeers.count : 0 }

    /// Hand the live transport (and the cameras it is connected to) to a
    /// `MulticamController`. Detaches this coordinator from the transport —
    /// nils its references without stopping the session — so the multicam
    /// controller becomes the sole delegate and this coordinator's `stop()`
    /// (on scanner teardown) cannot kill a session the director is using.
    /// Returns nil unless collecting with at least one camera.
    func detachTransportForMulticam() -> (transport: any MultipeerServiceProtocol, peers: [MCPeerID])? {
        guard multicamCollecting, let transport = multipeerService else { return nil }
        let peers = transport.connectedPeers
        guard !peers.isEmpty else { return nil }
        multipeerService = nil
        transportShared.value = nil
        multicamCollecting = false
        multicamCollectedPeers = []
        multicamInviteAttempts = [:]
        return (transport, peers)
    }

    private func unableToProcessError(_ msg: Message) async -> NSError {
        logWarning("session: \(type(of: msg)) REFUSED — wrong state \(currentStateName())")
        let deviceName = await MainActor.run { DeviceNamePreference.name }
        return NSError(
            domain: "Unable to process \(type(of: msg)) command, since \(deviceName) is not in the camera screen.", code: 0, userInfo: nil)
    }

    @discardableResult
    func sendMessage(_ msg: Message, to peers: [MCPeerID]? = nil,
                     mode: MCSessionSendDataMode = .reliable) -> Bool {
        guard let multipeerService else {
            // Watch Remote mode never starts a multipeer session.
            return false
        }
        return multipeerService.send(msg, to: peers ?? connectedPeers, mode: mode)
    }

    /// Send, or pop to scanning with a connection-error alert on failure —
    /// the old `sendCommandOrGoToScanning`. `peers` nil = all connected
    /// (identical for this 1:1 coordinator; the param exists so per-peer
    /// sends like frame acks address only their source).
    ///
    /// The single point of the role-split failure policy: the camera is a
    /// server, so with NO peer connected a failed send is the expected shape
    /// of "the remote is away" — the message is dropped, the camera holds its
    /// post, and the rejoin handshake re-delivers state. Every other failure
    /// (a send that dies on a live link, or any monitor-side failure) still
    /// tears down to scanning.
    ///
    /// Returns whether the session survived — false means the machine popped
    /// to scanning, so the caller must not keep transitioning.
    @discardableResult
    func sendOrGoToScanning(_ msg: Message, to peers: [MCPeerID]? = nil,
                            mode: MCSessionSendDataMode = .reliable) async -> Bool {
        guard multipeerService != nil else {
            // Watch Remote mode: there is no peer and no scanning state to fall back to.
            debugLog("sendOrGoToScanning: no multipeer session, dropping \(type(of: msg))")
            return true
        }
        if !sendMessage(msg, to: peers, mode: mode) {
            if state.isCameraRole && connectedPeers.isEmpty {
                debugLog("sendOrGoToScanning: no peer — dropped \(type(of: msg)) while the camera holds its post")
                return true
            }
            await popToScanning()
            let presenter = alertPresenter
            OperationQueue.main.addOperation {
                presenter.showError(title: NSLocalizedString("Connection error", comment: ""))
            }
            return false
        }
        return true
    }

    // MARK: The peer link

    /// What the transport is doing about a peer. Why we want one — and which
    /// one, when we are waiting for a specific peer to come back — is the
    /// machine's state, not this.
    enum PeerLink {
        /// No peer, and none wanted. Cancel and deliberate exits land here,
        /// which is what makes them final: there is nobody left to return to.
        case none
        /// An invitation is in flight. A declined or timed-out invitation
        /// arrives only as the peer going `.notConnected`, so `attempt` is what
        /// tells that apart from a stray drop; the second try rides the link
        /// the first one warmed up.
        case inviting(MCPeerID, attempt: Int)
        /// The session is up.
        case linked(MCPeerID)

        /// The peer at the other end, whatever we are doing about it.
        var peer: MCPeerID? {
            switch self {
            case .none: return nil
            case .inviting(let peer, _), .linked(let peer): return peer
            }
        }

        /// The invitation in flight, if there is one.
        var invited: (peer: MCPeerID, attempt: Int)? {
            if case .inviting(let peer, let attempt) = self { return (peer, attempt) }
            return nil
        }
    }

    private var link: PeerLink = .none

    /// The peer this session is about: the one we are talking to or dialing, or
    /// the one we are waiting for.
    private var peer: MCPeerID? { link.peer ?? state.awaitedPeer }

    private var peerLinkStatus: PeerLinkStatus = .shared
    private var reconnectRetryTask: Task<Void, Never>?
    /// Fixed cadence for the wait's tick (no backoff by design); injectable for
    /// tests. Each tick rebuilds the browser rather than dialing, so it is
    /// paced to how long discovery needs to surface a peer, not to how fast we
    /// can retry.
    private var reconnectRetryDelay: TimeInterval = 3
    /// A QUIC dial + TLS + PeerHello needs seconds; ticking faster than
    /// this would restart handshakes instead of completing them.
    private let reconnectInviteTimeout: TimeInterval = 10
    private let inviteTimeout: TimeInterval = 20
    private let maxConnectAttempts = 2

    /// Rebuild the radios this role needs, and nothing else. Both come back
    /// from scratch underneath — a fresh listener per call, the browser stopped
    /// then started — which is what recovers discovery that died while the
    /// process was suspended. No `disconnect()`, which would drop an invitation
    /// in flight, and no lobby reset, so this is safe while already scanning.
    private func restartDiscovery(lobby: ScannerLobby) {
        switch lobby.role {
        case .camera:
            multipeerService?.startAdvertisingOnly(discoveryInfo: ["role": "camera"])
        case .monitor:
            multipeerService?.startBrowsingOnly()
            OperationQueue.main.addOperation {
                lobby.scannerViewModel.discoveryRestarted()
            }
        }
    }

    private func startScanning(lobby: ScannerLobby) {
        // Scanning wants any peer, so it holds none: a session or a dial in
        // flight cannot survive arriving here.
        link = .none
        // The name is the transport's identity. After a rename the old
        // transport would keep advertising the old name, so build a new one,
        // the same way leaving and reopening the scanner does.
        if let stale = multipeerService, let name = advertisedName,
           name != lobby.peerID.displayName {
            stale.stopSession()
            multipeerService = nil
            transportShared.value = nil
        }
        if multipeerService == nil {
            // The one transport composition root — Debug builds interpose the
            // session console's wiretap here (identity in Release).
            // `LaneMux` is outermost: it carries a second camera of the same
            // device over this one connection (LaneTransport.swift).
            let service = LaneMux(SessionDebug.instrument(MultipeerService(peerID: lobby.peerID)))
            service.delegate = self
            multipeerService = service
            transportShared.value = service
        } else {
            multipeerService?.disconnect()
        }

        restartDiscovery(lobby: lobby)

        OperationQueue.main.addOperation {
            lobby.returnToLobby()
            lobby.scannerViewModel.startedScanning()
        }
    }

    /// Re-check the session on return to the foreground.
    ///
    /// A suspended app loses its QUIC session within seconds (transport idle
    /// timeout) and the notice lands on a frozen process, so the link is the
    /// authority here rather than what the machine believes: with nothing
    /// connected, the radios are stale and a role state has no peer behind it.
    /// Leaving that state re-arms advertising, which a camera cannot do while
    /// it still thinks it has a session.
    private func rearmAfterForeground() async {
        guard multipeerService != nil else { return }
        // Camera role first, and WITHOUT consulting `connectedPeers`:
        // suspension kills the link every time, and its death notice can
        // still be queued behind this very wake — the wake is the authority,
        // not the transport's membership list. Re-arming the advertiser over
        // a link that somehow survived is harmless.
        if state.isCameraRole {
            if connectedPeers.isEmpty {
                holdCameraRoleThroughDrop()
            } else if let liveLobby = lobby?.value {
                restartDiscovery(lobby: liveLobby)
            }
            if case .cameraTransmittingVideo = state, connectedPeers.isEmpty {
                // The transfer died with the suspended link; the clip is
                // already saved locally — settle to the idle camera.
                tell(DeferredPopToCamera())
            }
            // The wake reconciles this machine against the PIPELINE — the
            // source of truth suspension can diverge us from. A recording
            // state whose pipeline is not recording (the interruption
            // finalized it, or an arming start died with the suspension)
            // is a lie: cancel any leftover arming and settle; the settle
            // reports the idle truth. A pipeline still rolling (a blip the
            // interruption never touched) keeps its state untouched.
            if case .cameraRecordingVideo = state, ctrl?.currentRecordingStartedAt() == nil {
                ctrl?.stopRecordingVideo(false)
                await transition(to: .camera)
            }
            return
        }
        guard connectedPeers.isEmpty else { return }
        switch state {
        case .waitingForLobby, .lobby, .watchCamera, .watchCameraTakingPic,
             .watchCameraStartingVideo, .watchCameraRecordingVideo:
            // No peer session to re-arm.
            break
        case .scanning:
            if let liveLobby = lobby?.value { restartDiscovery(lobby: liveLobby) }
        case .reconnecting(let awaited):
            // Still wanted; re-entering rebuilds the radios and the tick.
            await transition(to: .reconnecting(peer: awaited))
        default:
            await popToScanning()
        }
    }

    // MARK: Timeouts

    private var timeoutGeneration = 0

    /// Arms a 10s watchdog; the generation invalidates stale timers.
    private func scheduleTimeout(_ name: RemoteCamState) -> Int {
        timeoutGeneration += 1
        let generation = timeoutGeneration
        DispatchQueue.global().asyncAfter(deadline: .now() + 10.0) { [weak self] in
            self?.tell(UICmd.StateTimeout(stateName: name, generation: generation))
        }
        return generation
    }

    // MARK: Transitions

    /// Enter a state and run its entry behavior. Used for pushes, pops and
    /// in-place swaps alike — the old machine delivered `OnEnter` after every
    /// `become` AND every `unbecome`, and that re-entry behavior (re-render,
    /// re-request frames, re-bind the frame sender) is load-bearing.
    private func transition(to newState: SessionState) async {
        // The waiting overlay and the wait's tick belong to `.reconnecting`, so
        // leaving it takes both down and nothing else has to remember to.
        if newState.awaitedPeer == nil {
            reconnectRetryTask?.cancel()
            reconnectRetryTask = nil
        }
        let previous = state
        state = newState
        if case .cameraRecordingVideo = newState {} else {
            cameraTimerTickTask?.cancel()
            cameraTimerTickTask = nil
        }
        SessionDebug.stateChanged(newState.name.rawValue)
        publishWaitingOverlay()
        await didEnter(newState, from: previous)
    }

    private func didEnter(_ newState: SessionState, from previous: SessionState) async {
        switch newState {
        case .waitingForLobby, .lobby:
            break

        case .scanning:
            if let lobby = lobby?.value {
                startScanning(lobby: lobby)
            }

        case .reconnecting(let lostPeer):
            // Same screen as scanning, with the overlay over it, and the radios
            // rebuilt so the peer can be found at an address that still exists.
            if let lobby = lobby?.value {
                restartDiscovery(lobby: lobby)
                OperationQueue.main.addOperation {
                    lobby.returnToLobby()
                    lobby.scannerViewModel.startedScanning()
                }
            }
            armReconnectRetry(lostPeer)

        case .connected:
            multipeerService?.stopAdvertisingAndBrowsing()
            if let lobby = lobby?.value {
                OperationQueue.main.addOperation {
                    lobby.scannerViewModel.stoppedScanning()
                    lobby.scannerViewModel.clearPeers()
                }
            }

        case .camera:
            if let peer, let transport = multipeerService {
                frameSender?.setSession(peer: peer, transport: transport)
            }
            // The remote is an observer of camera state: a capture phase
            // settling back to idle — any stop path, whoever initiated it —
            // reports the new truth on the one state channel, and the
            // monitor's projection does the rest. Only WITHIN an established
            // session (arriving from another camera state): the first entry's
            // report belongs to the announcement flow, behind the version
            // gate. Entering the RECORDING state deliberately reports
            // nothing: the pipeline is still arming there, and the start ack
            // triggers the report once frames flow.
            if previous.isCameraRole {
                sendCameraStateReport()
            }

        case .cameraRecordingVideo:
            if let peer, let transport = multipeerService {
                frameSender?.setSession(peer: peer, transport: transport)
            }
            cameraTimerTickTask?.cancel()
            cameraTimerTickTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self, !Task.isCancelled else { return }
                    await self.sendRecordingTick()
                }
            }

        case .cameraTakingPic, .cameraTransmittingVideo:
            break

        case .watchCamera:
            watchCountdownRemaining = 0
            await pushWatchState()

        case .watchCameraTakingPic, .watchCameraStartingVideo, .watchCameraRecordingVideo:
            break
        }
    }

    /// Pop to scanning (stops at the lobby floor like the old machine) and
    /// restart discovery via `.scanning`'s entry behavior.
    func popToScanning() async {
        // The session is being torn down for good (deliberate leave, EndSession,
        // or a dead link) — a fresh session starts single-cam until a director
        // says otherwise. A reconnect goes through `.reconnecting`, not here, so
        // the latch survives a transient director drop.
        cameraDriver = .solo
        pendingSyncMetadata = nil
        switch state {
        case .scanning:
            // Already there — re-entering would restart discovery and reset
            // the lobby UI on every straggler failure after a disconnect.
            break
        case .waitingForLobby, .lobby, .watchCamera, .watchCameraTakingPic,
             .watchCameraStartingVideo, .watchCameraRecordingVideo:
            // No scanning below these states — nothing to pop to.
            break
        default:
            await transition(to: .scanning)
        }
    }

    // MARK: Message dispatch

    func handle(_ msg: Message) async {
        // Reception trace: every command with the state that will judge it —
        // the seam for chasing wrong-state refusals. The frame stream is
        // excluded (it would drown everything at 20fps).
        if !(msg is RemoteCmd.SendFrame || msg is RemoteCmd.RequestFrame) {
            logInfo("session rx \(type(of: msg)) [\(currentStateName())]")
        }
        switch state {
        case .waitingForLobby:
            await inWaitingForLobby(msg)
        case .lobby:
            await inLobby(msg)
        case .scanning:
            await inScanning(msg)
        case .reconnecting(let awaited):
            await inReconnecting(msg, awaited: awaited)
        case .connected:
            await inConnected(msg)
        case .camera:
            await inCamera(msg)
        case .cameraTakingPic(let sendMediaToPeer, let generation):
            await inCameraTakingPic(msg, sendMediaToPeer: sendMediaToPeer, generation: generation)
        case .cameraRecordingVideo:
            await inCameraRecordingVideo(msg)
        case .cameraTransmittingVideo:
            await inCameraTransmittingVideo(msg)
        case .watchCamera:
            await inWatchCamera(msg)
        case .watchCameraTakingPic(let generation):
            await inWatchCameraTakingPic(msg, generation: generation)
        case .watchCameraStartingVideo(let generation):
            await inWatchCameraStartingVideo(msg, generation: generation)
        case .watchCameraRecordingVideo(let stopGeneration):
            await inWatchCameraRecordingVideo(msg, stopGeneration: stopGeneration)
        }
    }

    // MARK: - Floor states

    private func inWaitingForLobby(_ msg: Message) async {
        switch msg {
        case let setLobby as SetScannerLobby:
            lobby = WeakScannerLobby(setLobby.lobby)
            state = .lobby
        default:
            await handleRoot(msg)
        }
    }

    private func inLobby(_ msg: Message) async {
        switch msg {
        case is UICmd.StartScanning:
            await transition(to: .scanning)
        default:
            await handleRoot(msg)
        }
    }

    // MARK: - Scanning / connected

    private func inScanning(_ msg: Message) async {
        guard let liveLobby = lobby?.value else { return } // dead lobby: drop

        switch msg {
        case is UICmd.BecomeCamera, is UICmd.StartScanning:
            startScanning(lobby: liveLobby)

        case let connect as ConnectToDevice:
            if multicamCollecting {
                // "Connect (N)" fires an invite per selected camera; each is
                // tracked independently (retry/timeout per peer) rather than
                // through the single-peer `link`.
                multicamInviteAttempts[connect.peer] = 1
                multipeerService?.invitePeer(connect.peer, timeout: inviteTimeout)
                break
            }
            link = .inviting(connect.peer, attempt: 1)
            multipeerService?.invitePeer(connect.peer, timeout: inviteTimeout)
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.connectingToPeer()
            }

        case let disconnected as DisconnectPeer:
            if multicamCollecting, let peer = disconnected.peer,
               let attempt = multicamInviteAttempts[peer] {
                // A selected camera's invite dropped/timed out — retry once,
                // then report it failed so the scanner can proceed with the
                // cameras that did connect.
                if attempt < maxConnectAttempts {
                    multicamInviteAttempts[peer] = attempt + 1
                    multipeerService?.invitePeer(peer, timeout: inviteTimeout)
                } else {
                    multicamInviteAttempts[peer] = nil
                    OperationQueue.main.addOperation {
                        liveLobby.didFailMulticamCamera(peer)
                    }
                }
                break
            }
            guard let invited = link.invited, invited.peer == disconnected.peer else {
                startScanning(lobby: liveLobby)
                break
            }
            if invited.attempt < maxConnectAttempts {
                link = .inviting(invited.peer, attempt: invited.attempt + 1)
                multipeerService?.invitePeer(invited.peer, timeout: inviteTimeout)
            } else {
                link = .none
                OperationQueue.main.addOperation {
                    liveLobby.scannerViewModel.connectionFailed()
                }
            }

        case is UICmd.CancelConnect:
            link = .none
            // Tearing the session down is the only way to abort an in-flight
            // invite; the next invite starts from a fresh session anyway.
            multipeerService?.disconnect()
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.connectCancelled()
            }

        case is UICmd.StopScanning:
            link = .none

        case is UICmd.ScannerDidAppear:
            // The machine popped its own way back here; nothing to end.
            break

        case let connected as OnConnectToDevice:
            if multicamCollecting {
                // A selected camera established. Accumulate and stay scanning
                // (no transition to `.connected`, which would stop browsing);
                // report the full connected set so the scanner advances the
                // row to "connected" and, once every invite settles, hands off.
                multicamInviteAttempts[connected.peer] = nil
                if !multicamCollectedPeers.contains(connected.peer) {
                    multicamCollectedPeers.append(connected.peer)
                }
                let peers = connectedPeers
                OperationQueue.main.addOperation {
                    liveLobby.didCollectMulticamCameras(peers)
                }
                break
            }
            link = .linked(connected.peer)
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.connectedToPeer()
            }
            await transition(to: .connected)
            OperationQueue.main.addOperation {
                liveLobby.goToRole()
            }

        case let found as UICmd.BrowserFoundPeer:
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.addPeer(found.peer)
            }

        case let lost as UICmd.BrowserLostPeer:
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.removePeer(lost.peer)
            }

        case is UICmd.BrowserFailed:
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.scanningFailed()
                liveLobby.presentScanningError()
            }

        default:
            await handleRoot(msg)
        }
    }

    /// Waiting for one specific peer to come back.
    ///
    /// The scanner is on screen with the overlay over it, but this is not
    /// scanning: the only peer that ends the wait is `awaited`, and the machine
    /// put itself here — so the scanner announcing its arrival, which the pop
    /// to it caused, is not handled and cannot end anything.
    private func inReconnecting(_ msg: Message, awaited: MCPeerID) async {
        guard let liveLobby = lobby?.value else { return }

        switch msg {
        case let retry as UICmd.RetryReconnect:
            guard retry.peer == awaited else { break }
            // Rebuild the browser: the endpoint we hold died with the link, so
            // dialing it can never connect. A fresh browse re-reports the peer,
            // and `BrowserFoundPeer` below sends the invitation.
            //
            // Monitor only — rebuilding the camera's listener publishes a new
            // one and cancels the old, cutting off any inbound handshake. The
            // camera re-arms on entry here and when the app foregrounds.
            if liveLobby.role == .monitor, link.invited == nil {
                restartDiscovery(lobby: liveLobby)
            }
            armReconnectRetry(awaited)

        case let found as UICmd.BrowserFoundPeer:
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.addPeer(found.peer)
            }
            // Finding the awaited peer is the moment its endpoint is real
            // again — invite it now. Only the monitor invites; the camera waits
            // to be invited, which advertising already arranges. An invitation
            // in flight is left alone: `invitePeer` rebuilds the session and
            // would drop a handshake mid-dial.
            if found.peer == awaited, liveLobby.role == .monitor, link.invited == nil {
                link = .inviting(awaited, attempt: 1)
                multipeerService?.invitePeer(awaited, timeout: reconnectInviteTimeout)
            }

        case let lost as UICmd.BrowserLostPeer:
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.removePeer(lost.peer)
            }

        case let disconnected as DisconnectPeer:
            // Our dial failed. Tick again, which rebuilds discovery so the next
            // one has a live endpoint to aim at.
            guard disconnected.peer == awaited else { break }
            link = .none
            armReconnectRetry(awaited)

        case let connected as OnConnectToDevice:
            link = .linked(connected.peer)
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.connectedToPeer()
            }
            await transition(to: .connected)
            OperationQueue.main.addOperation {
                liveLobby.goToRole()
            }

        case is UICmd.PeerTrafficObserved:
            // Inbound traffic proves the link is alive, whatever the membership
            // bookkeeping says — the whole reason to wait was a callback that a
            // frozen process may have missed, so the wire outranks it. Resume
            // through the same door a fresh connection uses; if the link is
            // truly dead the next send fails and the machine handles that as
            // it always does.
            tell(OnConnectToDevice(peer: awaited, sender: nil))

        case is UICmd.CancelReconnect, is UICmd.StopScanning:
            link = .none
            await stopWaiting()

        case let connect as ConnectToDevice:
            // The user chose a peer from the list; that decision outranks the
            // wait. Drop to scanning (overlay and tick fall with it) and let
            // the scanning state dial the choice.
            await transition(to: .scanning)
            tell(connect)

        case is UICmd.ScannerDidAppear:
            // Our own pop put the scanner on screen; there is nothing to end.
            // Ignored by design — a test pins that this cannot end the wait.
            break

        case is UICmd.BrowserFailed:
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.scanningFailed()
            }

        default:
            await handleRoot(msg)
        }
    }

    private func inConnected(_ msg: Message) async {
        guard lobby?.value != nil else {
            await popToScanning()
            return
        }

        switch msg {
        case let become as UICmd.BecomeCamera:
            ctrl = become.ctrl
            // The standby screen shows who is driving the camera.
            become.ctrl.cameraViewModel.setConnectedPeerName(peer?.displayName)
            await transition(to: .camera)
            await sendOrGoToScanning(RemoteCmd.PeerBecameCamera.createWithDefaults())

        case let became as RemoteCmd.RoleAnnouncement:
            await enforcePeerAppVersion(became)

        case is UICmd.ScannerDidAppear:
            await leaveSession()

        case let disconnected as DisconnectPeer:
            if let lost = disconnected.peer, lost == peer, connectedPeers.isEmpty {
                await loseSessionPeer(lost)
            }

        default:
            await handleRoot(msg)
        }
    }

    // MARK: - Camera family

    private func inCamera(_ msg: Message) async {
        guard let ctrl else { return }
        guard lobby?.value != nil else {
            await popToScanning()
            return
        }

        switch msg {
        case let became as RemoteCmd.PeerBecameMonitor:
            // Version-gate the monitor before answering: a peer on another major
            // can neither hold a session nor decode this camera's VP9 preview,
            // and the refusal leaves the camera state, so nothing is streamed to
            // it and no capabilities are negotiated.
            guard await enforcePeerAppVersion(became) else { break }
            await attemptToSendCapabilities(attempt: 0)

        case is RemoteCmd.RequestCameraCapabilities:
            await attemptToSendCapabilities(attempt: 0)

        case is RemoteCmd.RequestKeyframe:
            // The monitor's VP9 decoder desynced — force the next preview frame
            // to be a keyframe. Straight to the streamer; no state change.
            frameSender?.requestKeyframe()

        case is RemoteCmd.RequestFrame, is RemoteCmd.SendFrame:
            break // frame plumbing is FrameSender's job

        case is RemoteCmd.StartRecordingVideo:
            guard ctrl.isMicrophoneAuthorized else {
                await refuseRecordingWithoutMicrophone(
                    RemoteCmd.StartRecordingVideoAck(sender: nil, refusal: .microphonedenied))
                break
            }
            ctrl.currentCameraMode = .Video
            ctrl.updateCameraStatus()
            ctrl.startRecordingVideo()
            await transition(to: .cameraRecordingVideo)

        case is UICmd.MicrophoneAccessDenied:
            await sendOrGoToScanning(RemoteCmd.StopRecordingVideoAck(sender: nil), mode: .reliable)
            await sendOrGoToScanning(RemoteCmd.StopRecordingVideoResp(error: unableToProcessError(msg)), mode: .reliable)

        case let pic as RemoteCmd.TakePic:
            ctrl.currentCameraMode = ctrl.currentCameraMode.stillMode
            ctrl.updateCameraStatus()
            ctrl.takePicture(pic.sendMediaToPeer)
            let generation = scheduleTimeout(.cameraTakingPic)
            await showCameraAlert(NSLocalizedString("Taking picture", comment: ""))
            await transition(to: .cameraTakingPic(sendMediaToPeer: pic.sendMediaToPeer, generation: generation))

        case let scheduled as RemoteCmd.ScheduledCapture:
            await handleScheduledCapture(scheduled)

        case let scheduled as RemoteCmd.ScheduledStartRecording:
            await handleScheduledStartRecording(scheduled)

        case let profile as RemoteCmd.SetStreamProfile:
            ctrl.applyStreamProfile(StreamProfile(
                maxLongEdge: CGFloat(profile.maxLongEdge),
                bitrateKbps: UInt32(max(0, profile.bitrateKbps)),
                fps: UInt32(max(0, profile.fps))))

        case let fire as FireScheduledCapture:
            // The fire instant arrived (enqueued by the off-actor delay task).
            // Pull the shutter through the normal photo path: save locally
            // stamped, and return the (stamped) still to the director so it
            // auto-collects every angle — unless the director's "Send Media
            // to Remote" setting is off, in which case the still stays here.
            pendingSyncMetadata = fire.metadata
            ctrl.currentCameraMode = ctrl.currentCameraMode.stillMode
            ctrl.updateCameraStatus()
            ctrl.takePicture(fire.sendMediaToPeer)
            let generation = scheduleTimeout(.cameraTakingPic)
            await showCameraAlert(NSLocalizedString("Taking picture", comment: ""))
            await transition(to: .cameraTakingPic(sendMediaToPeer: fire.sendMediaToPeer, generation: generation))

        case let countdown as RemoteCmd.TimerCountdown:
            ctrl.updateTimerCountdown(value: countdown.value)

        case let focus as RemoteCmd.FocusAtPoint:
            // Fire-and-forget: the monitor already showed its reticle. A device
            // without a focus point simply ignores it.
            try? await ctrl.focusAtPoint(x: focus.x, y: focus.y)

        case let disconnected as DisconnectPeer:
            if let lost = disconnected.peer, lost == peer, connectedPeers.isEmpty {
                // Same policy as every camera state: hold the post. The idle
                // camera keeps its screen and its rig (no teardown/rebuild
                // cycle on a blip), re-arms advertising, and shows the chip;
                // the operator's back button is the deliberate exit.
                holdCameraRoleThroughDrop()
            }

        case let connected as OnConnectToDevice:
            await rebindCameraPeer(connected)

        case is UICmd.ScannerDidAppear:
            await leaveSession()

        case is UICmd.UnbecomeCamera:
            await transition(to: .connected)

        default:
            if await handleControl(msg, phase: .idle) { return }
            await handleRoot(msg)
        }
    }

    // MARK: - Control commands (one handler, every camera state)

    /// What the camera is doing, as far as control commands care. Decides,
    /// with `ControlPolicy`, whether a command is applied or refused — a
    /// command is never dropped in silence on the camera screen.
    enum ControlPhase { case idle, takingPicture, recording, transmittingVideo, notCamera }

    /// Why a control command cannot be applied in this phase (nil = go ahead).
    /// Pure and table-shaped so the loopback reply matrix can pin it.
    static func controlRefusal(_ msg: Message, phase: ControlPhase) -> String? {
        let busy = NSLocalizedString("Camera is busy", comment: "control refused mid-capture")
        let recording = NSLocalizedString("Locked while recording", comment: "control refused while rolling")
        switch (msg, phase) {
        case (_, .idle):
            return nil
        case (_, .notCamera):
            return NSLocalizedString("Not on the camera screen", comment: "control refused: peer is not a camera")
        case (_, .takingPicture):
            return busy
        case (is RemoteCmd.SetZoom, _), (is RemoteCmd.SwitchLens, _), (is RemoteCmd.ToggleTorch, _),
             (is RemoteCmd.SetPhotoQuality, _), (is RemoteCmd.SetAspectRatio, _),
             (is RemoteCmd.SetCameraPreviewMode, _), (is RemoteCmd.SetExposure, _),
             (is RemoteCmd.SetPortrait, _):
            return nil
        case (is RemoteCmd.ToggleFlash, _), (is RemoteCmd.SetVideoQuality, _),
             (is RemoteCmd.SetCameraMode, _):
            return recording
        case (is RemoteCmd.ToggleCamera, .recording), (is RemoteCmd.SelectCameraDevice, .recording):
            return recording
        default:
            return busy
        }
    }

    /// Handles a control command if `msg` is one: applies it (or refuses it
    /// per the phase policy) and answers with the camera's full state under
    /// the command's own action — the ONE reply shape every control command
    /// gets (Docs/control-plane.md). Returns false for anything else so the
    /// caller falls through to `handleRoot`.
    private func handleControl(_ msg: Message, phase: ControlPhase) async -> Bool {
        let action: RemoteShutter_CommandAction
        switch msg {
        case is RemoteCmd.SetZoom: action = .setzoom
        case is RemoteCmd.SwitchLens: action = .switchlens
        case is RemoteCmd.ToggleFlash: action = .toggleflash
        case is RemoteCmd.ToggleTorch: action = .toggletorch
        case is RemoteCmd.ToggleCamera: action = .togglecamera
        case is RemoteCmd.SelectCameraDevice: action = .selectcameradevice
        case is RemoteCmd.SetVideoQuality: action = .setvideoquality
        case is RemoteCmd.SetPhotoQuality: action = .setphotoquality
        case is RemoteCmd.SetAspectRatio: action = .setaspectratio
        case is RemoteCmd.SetCameraPreviewMode: action = .setcamerapreviewmode
        case is RemoteCmd.SetExposure: action = .setexposure
        case is RemoteCmd.SetCameraMode: action = .setcameramode
        case is RemoteCmd.SetPortrait: action = .setportrait
        case is RemoteCmd.SetDualCamera: action = .setdualcamera
        default: return false
        }
        if let refusal = Self.controlRefusal(msg, phase: phase) {
            logWarning("session: \(type(of: msg)) REFUSED in \(currentStateName()) — \(refusal)")
            await replyWithState(action, error: NSError(domain: refusal, code: 0, userInfo: nil))
            return true
        }
        guard let ctrl else { return false }
        do {
            switch msg {
            case let zoom as RemoteCmd.SetZoom:
                _ = try await ctrl.setZoom(zoomFactor: zoom.zoomFactor)
            case let lens as RemoteCmd.SwitchLens:
                _ = try await ctrl.switchLens(to: lens.lensType)
            case is RemoteCmd.ToggleFlash:
                _ = try await ctrl.toggleFlash()
            case is RemoteCmd.ToggleTorch:
                _ = try await ctrl.toggleTorch()
            case is RemoteCmd.ToggleCamera:
                let before = await ctrl.currentCameraDevice()?.uniqueID
                _ = try await ctrl.toggleCamera()
                try await confirmFrameDelivery(ctrl)
                // A switch whose graph cannot start is reverted by the engine
                // within milliseconds; frames then flow from the restored
                // device and the confirm above passes. Landing back on the
                // pre-toggle device means the switch failed — say so instead
                // of reporting a no-op success.
                if let before, await ctrl.currentCameraDevice()?.uniqueID == before {
                    throw couldNotSwitchCameraError()
                }
            case let select as RemoteCmd.SelectCameraDevice:
                _ = try await ctrl.selectCameraDevice(uniqueID: select.uniqueID)
                try await confirmFrameDelivery(ctrl)
                // Same truth check as the toggle: not on the requested device
                // after the confirm ⇒ the engine reverted a failed switch.
                if await ctrl.currentCameraDevice()?.uniqueID != select.uniqueID {
                    throw couldNotSwitchCameraError()
                }
            case let quality as RemoteCmd.SetVideoQuality:
                guard await ctrl.setVideoQuality(resolution: quality.resolution,
                                                 frameRate: quality.frameRate) != nil else {
                    throw await unableToProcessError(msg)
                }
            case let quality as RemoteCmd.SetPhotoQuality:
                guard await ctrl.setPhotoQuality(format: quality.format, hdrMode: quality.hdrMode) != nil else {
                    throw await unableToProcessError(msg)
                }
            case let ratio as RemoteCmd.SetAspectRatio:
                _ = await ctrl.setAspectRatio(ratio.aspectRatio)
            case let preview as RemoteCmd.SetCameraPreviewMode:
                await ctrl.setPreviewMode(preview.mode)
            case let exposure as RemoteCmd.SetExposure:
                try await ctrl.setExposure(exposure.intent)
            case let mode as RemoteCmd.SetCameraMode:
                ctrl.currentCameraMode = mode.mode
                ctrl.updateCameraStatus()
            case let portrait as RemoteCmd.SetPortrait:
                await ctrl.setPortrait(aperture: portrait.aperture)
            case let dual as RemoteCmd.SetDualCamera:
                // The reply below reads `self.ctrl` again, so it already
                // describes whichever camera drives this session afterwards.
                try await ctrl.setDualCamera(dual.enabled)
            default:
                break
            }
            await replyWithState(action, error: nil)
        } catch let error as DualCameraError {
            // The director reads a refusal's message from the error's domain.
            await replyWithState(action, error: NSError(domain: error.localizedDescription, code: 0, userInfo: nil))
        } catch {
            await replyWithState(action, error: error as NSError)
        }
        return true
    }

    /// The one reply: the camera's full state tagged with the command it
    /// answers. A device swap refreshes the cached hardware matrix first.
    private func replyWithState(_ action: RemoteShutter_CommandAction, error: NSError?) async {
        if action == .togglecamera || action == .selectcameradevice {
            await ctrl?.gatherAllCameraCapabilities()
        }
        let reply = await ctrl?.gatherCurrentCameraCapabilities()
            ?? RemoteCmd.CameraCapabilitiesResp(frontCamera: nil, backCamera: nil, currentCamera: .back,
                                                currentLens: .wideAngle, currentZoom: 1, error: nil)
        reply.inReplyTo = action
        reply.error = error
        await sendOrGoToScanning(reply)
    }

    /// A camera can accept an input swap and still never deliver a frame (a
    /// wedged virtual camera): a switch is only *successful* once a frame
    /// actually arrives, so the monitor gets a real error instead of a
    /// silently black preview. Bounded wait — shorter than the rig watchdog
    /// (5s, which restores a working device) and the monitor's state timeout
    /// (10s). Deliberately blocks this camera's inbox meanwhile: the peer is
    /// waiting on this exact response, and busy states already reject
    /// concurrent commands.
    private func confirmFrameDelivery(_ ctrl: CameraControlling) async throws {
        guard await ctrl.awaitFrameDelivery(timeout: 4) else {
            let name = await ctrl.currentCameraDevice()?.localizedName ?? "Camera"
            throw NSError(
                domain: String(format: NSLocalizedString("%@ is not delivering video", comment: "dead camera"), name),
                code: 0, userInfo: nil)
        }
    }

    /// "The switch didn't stick." The message rides in the NSError domain —
    /// the convention every monitor's error display reads (`error._domain`).
    private func couldNotSwitchCameraError() -> NSError {
        NSError(domain: NSLocalizedString(
                    "Couldn't switch camera",
                    comment: "a camera switch failed; the previous camera keeps running"),
                code: 0, userInfo: nil)
    }

    // MARK: - Camera state report (the ONE recording-truth channel)

    /// Monotonic ACROSS camera restarts, not just within one session: seeded
    /// from the wall clock (Unix ms) at init and incremented per report, so a
    /// camera that relaunches mid-session still outranks every report its
    /// previous life sent (increments are tiny against millisecond time).
    /// Receivers additionally zero their cursor on `PeerBecameCamera`, which
    /// covers the one hole a wall-clock seed has — a clock set backwards.
    private var cameraStateReportSeq = UInt64(Date().timeIntervalSince1970 * 1000)

    /// THE producer of recording truth on the wire. Called on every recording
    /// state change (start ack, settle to idle), on link-up, with every
    /// capabilities answer. Peerless sends are simply skipped — the rejoin
    /// flow re-delivers.
    private func sendCameraStateReport() {
        guard !connectedPeers.isEmpty else { return }
        // Elapsed is computed HERE, from two values on the same clock — the
        // camera drives the remote's timer; remotes display, never compute.
        let state: RemoteCmd.CameraStateReport.RecordingState =
            ctrl?.currentRecordingStartedAt().map {
                .recording(elapsedMillis: UInt64(max(0, Date().timeIntervalSince($0)) * 1000))
            } ?? .idle
        cameraStateReportSeq += 1
        sendMessage(RemoteCmd.CameraStateReport(seq: cameraStateReportSeq, state: state))
    }

    /// The camera's timer tick: ~1/s while recording, a `CameraStateReport`
    /// carrying fresh elapsed-ms. Armed on entering the recording state,
    /// cancelled on leaving it.
    private var cameraTimerTickTask: Task<Void, Never>?

    private func sendRecordingTick() {
        guard case .cameraRecordingVideo = state,
              ctrl?.currentRecordingStartedAt() != nil else { return }
        sendCameraStateReport()
    }

    /// Capabilities retry ladder: the capture device isn't ready right after
    /// setup, so retry with growing delays (0.2s × attempt, max 5).
    /// Every capabilities answer is accompanied by a fresh state report:
    /// caps say what the camera HAS, the report says what it is DOING.
    private func attemptToSendCapabilities(attempt: Int) async {
        guard let ctrl else { return }
        await ctrl.gatherAllCameraCapabilities()
        if let capabilities = await ctrl.gatherCurrentCameraCapabilities() {
            await sendOrGoToScanning(capabilities)
            sendCameraStateReport()
        } else if attempt < 5 {
            let next = attempt + 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2 * Double(next)) { [weak self] in
                self?.tell(RetryCapabilities(attempt: next))
            }
        }
    }

    /// The whole of "can we hold a session with this peer", asked the moment
    /// roles are announced. Both announcements carry the peer's `shortVersion`,
    /// so nothing is asked of the peer — a peer too old to answer cannot stall
    /// the check. Returns true when the session may continue, false when it
    /// left with the update prompt.
    ///
    /// One gate, not two: what a peer can decode follows from the app major it
    /// is on, so the version policy already answers every feature question a
    /// second gate could ask. A codec or protocol change that older builds
    /// cannot follow is a major bump — see `PeerAppCompatibility`.
    @discardableResult
    private func enforcePeerAppVersion(_ became: RemoteCmd.RoleAnnouncement) async -> Bool {
        // No local version to compare against means we cannot judge; never
        // blame the peer for this device's own malformed Info.plist.
        guard let local = PeerAppCompatibility.localVersion else { return true }

        let verdict = PeerAppCompatibility.decide(local: local,
                                                 remoteShortVersion: became.shortVersion)
        guard verdict != .compatible else { return true }

        debugLog("""
            peer \(became.platform) on \(became.shortVersion) (build \(became.bundleVersion)) \
            vs local \(local): \(verdict), requesting update
            """)
        await showIncompatibilityMessage(verdict)
        return false
    }

    /// Camera side of a synced multicam shot. Acks (or nacks) immediately so
    /// the director can aggregate without waiting for the photo, then schedules
    /// the shutter for the fire instant. The delay runs off the actor and only
    /// enqueues `FireScheduledCapture`, so the capture is pulled by the message
    /// pump in order — never racing a state transition.
    private func handleScheduledCapture(_ scheduled: RemoteCmd.ScheduledCapture) async {
        cameraDriver = .director
        let now = SyncClock.nowMillis()
        let lateness = Int64(now) - Int64(scheduled.fireAtCameraClockMillis)
        guard lateness <= scheduledCaptureMaxLatenessMillis else {
            logWarning("session: ScheduledCapture \(scheduled.captureId.prefix(8)) NACKED — \(lateness)ms late")
            await sendOrGoToScanning(RemoteCmd.ScheduledCaptureAck(
                captureId: scheduled.captureId,
                error: NSError(domain: "Scheduled capture fire time already passed",
                               code: 0, userInfo: nil)))
            return
        }
        guard CaptureFileName.isValid(scheduled.fileName) else {
            logWarning("session: ScheduledCapture \(scheduled.captureId.prefix(8)) NACKED — bad file name")
            await sendOrGoToScanning(RemoteCmd.ScheduledCaptureAck(
                captureId: scheduled.captureId,
                error: NSError(domain: "Scheduled capture has no usable file name",
                               code: 0, userInfo: nil)))
            return
        }
        await sendOrGoToScanning(RemoteCmd.ScheduledCaptureAck(captureId: scheduled.captureId))

        // Photo configuration is armed at arrival: the session reconfigures
        // during the countdown, never between the cameras' fire instants.
        if let ctrl { ctrl.currentCameraMode = ctrl.currentCameraMode.stillMode }
        ctrl?.updateCameraStatus()

        let metadata = CaptureSyncMetadata(
            sessionID: scheduled.sessionId,
            captureID: scheduled.captureId,
            cameraIndex: scheduled.cameraIndex,
            anchorMillis: scheduled.anchorMillis,
            // The camera does not compute its own clock offset — the director
            // did, when it translated the fire time into this clock. The
            // shared `anchorMillis` is the alignment key; these are diagnostics.
            clockOffsetMillis: scheduled.clockOffsetMillis,
            roundTripMillis: 0,
            fileName: scheduled.fileName,
            firedAtUnixMillis: scheduled.firedAtUnixMillis)

        let delayMillis = scheduledFireDelayMillis(lateness)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delayMillis) * 1_000_000)
            self?.tell(FireScheduledCapture(metadata: metadata,
                                            sendMediaToPeer: scheduled.sendMediaToPeer))
        }
    }

    /// Camera side of a synced multicam recording start. Same ack-now,
    /// schedule-off-the-actor pattern as `handleScheduledCapture`; the fire
    /// message rolls the recording through the normal pipeline.
    private func handleScheduledStartRecording(_ scheduled: RemoteCmd.ScheduledStartRecording) async {
        if let ctrl, !ctrl.isMicrophoneAuthorized {
            await refuseRecordingWithoutMicrophone(RemoteCmd.ScheduledRecordingAck(
                captureId: scheduled.captureId, isStop: false, refusal: .microphonedenied))
            return
        }
        guard CaptureFileName.isValid(scheduled.fileName) else {
            logWarning("session: ScheduledStartRecording \(scheduled.captureId.prefix(8)) NACKED — bad file name")
            await sendOrGoToScanning(RemoteCmd.ScheduledRecordingAck(
                captureId: scheduled.captureId, isStop: false,
                error: NSError(domain: "Scheduled recording has no usable file name",
                               code: 0, userInfo: nil)))
            return
        }
        cameraDriver = .director
        // Recording obeys NO clocks: fire the moment the command arrives.
        // Sleeping until a computed instant turned clock-offset error
        // (congestion asymmetry, uptime clocks paused by sleep) into
        // multi-second phantom waits on a live shutter press. Cross-camera
        // alignment rides the sync points the recorder writes into the clip:
        // its real first and last frame, on the director's clock.
        await sendOrGoToScanning(RemoteCmd.ScheduledRecordingAck(
            captureId: scheduled.captureId, isStop: false))
        let metadata = CaptureSyncMetadata(
            sessionID: scheduled.sessionId, captureID: scheduled.captureId,
            cameraIndex: scheduled.cameraIndex, anchorMillis: scheduled.anchorMillis,
            clockOffsetMillis: scheduled.clockOffsetMillis, roundTripMillis: 0,
            fileName: scheduled.fileName,
            firedAtUnixMillis: scheduled.firedAtUnixMillis)
        // Fire INLINE — no re-enqueue through the inbox (the deferred-fire
        // indirection died with the sleep). Stamp the recording with its
        // sync metadata (QuickTime keys + the director's file name), then roll.
        guard let ctrl else { return }
        SessionDebug.pipelinePhase("start: scheduled start — firing inline")
        cameraDriver = .director
        pendingVideoSyncMetadata = metadata
        ctrl.setVideoSyncMetadata(metadata)
        ctrl.currentCameraMode = .Video
        ctrl.updateCameraStatus()
        ctrl.startRecordingVideo()
        await transition(to: .cameraRecordingVideo)
    }

    /// Video needs the microphone, and the camera never prompts mid-take:
    /// with access off, the start is refused before anything rolls (the
    /// remote says why) and the person at the camera is asked to turn it on.
    /// The camera stays idle, so photos keep working.
    private func refuseRecordingWithoutMicrophone(_ refusal: Message) async {
        logWarning("camera: record start refused — microphone access is off")
        ctrl?.requestMicrophoneAccess()
        await sendOrGoToScanning(refusal, mode: .reliable)
    }

    /// Camera side of a synced recording stop — acks now, fires the stop at the
    /// instant so every camera's clip ends together.
    private func handleScheduledStopRecording(_ scheduled: RemoteCmd.ScheduledStopRecording) async {
        // Same rule as the start: NO clocks. Stop the moment the command
        // arrives — a clip a few frames long or short beats one held hostage
        // by a skewed offset estimate.
        await sendOrGoToScanning(RemoteCmd.ScheduledRecordingAck(
            captureId: scheduled.captureId, isStop: true))
        // Fire INLINE: save locally and — if the director's "Send Media to
        // Remote" setting is on — push the clip to it (the existing
        // resource-transfer path; sync metadata rides in the file). Off keeps
        // the clip on this camera only.
        guard let ctrl else { return }
        SessionDebug.pipelinePhase("stop: scheduled stop — firing inline")
        ctrl.stopRecordingVideo(scheduled.sendMediaToPeer, clockOffsetMillis: scheduled.clockOffsetMillis)
        await transition(to: .cameraTransmittingVideo)
    }

    private func inCameraTakingPic(_ msg: Message, sendMediaToPeer: Bool, generation: Int) async {
        switch msg {
        case is RemoteCmd.RequestKeyframe:
            // The preview keeps streaming while a picture is taken, so a monitor
            // can desync here — and without this case the request falls through to
            // handleRoot's unhandled default and is dropped silently.
            frameSender?.requestKeyframe()

        case let timeout as UICmd.StateTimeout:
            guard timeout.stateName == .cameraTakingPic && timeout.generation == generation else { break }
            pendingSyncMetadata = nil
            await dismissCameraAlert()
            guard await sendOrGoToScanning(RemoteCmd.TakePicResp(
                sender: nil,
                error: NSError(domain: "Timed out taking picture", code: 0, userInfo: nil))) else { break }
            await transition(to: .camera)

        case let picture as UICmd.OnPicture:
            // A scheduled multicam capture stamps the still with its sync
            // metadata once; that same stamped image is saved locally under the
            // director's file name AND returned to the director so it collects
            // every angle. An ordinary capture saves as before.
            // The saves happen unconditionally; the sends are subject to the
            // role-split failure policy (a peerless camera keeps the still and
            // settles to idle instead of tearing down).
            let metadata = pendingSyncMetadata
            let stampedPic = picture.pic.map { pic in metadata.map { $0.stamped(pic) } ?? pic }
            if let pic = stampedPic {
                if let metadata { saveSyncedPictureToLibrary(pic, metadata: metadata) }
                else { photoLibrarySaver(pic) }
            }
            pendingSyncMetadata = nil
            await dismissCameraAlert()
            guard await sendOrGoToScanning(RemoteCmd.TakePicAck(sender: nil)) else { break }
            let resp = RemoteCmd.TakePicResp(
                sender: nil,
                pic: sendMediaToPeer ? stampedPic : nil,
                error: picture.error,
                fileName: metadata?.fileName)
            guard await sendOrGoToScanning(resp) else { break }
            await transition(to: .camera)

        case let disconnected as DisconnectPeer:
            if let lost = disconnected.peer, lost == peer, connectedPeers.isEmpty {
                // Hold the post: the in-flight capture completes and saves
                // locally, then the machine settles to the idle camera.
                holdCameraRoleThroughDrop()
            }

        case let connected as OnConnectToDevice:
            await rebindCameraPeer(connected)

        case let became as RemoteCmd.PeerBecameMonitor:
            guard await enforcePeerAppVersion(became) else { break }
            await attemptToSendCapabilities(attempt: 0)

        case is RemoteCmd.RequestCameraCapabilities:
            await attemptToSendCapabilities(attempt: 0)

        case is UICmd.ScannerDidAppear:
            await dismissCameraAlert()
            await leaveSession()

        default:
            if await handleControl(msg, phase: .takingPicture) { return }
            await handleRoot(msg)
        }
    }

    private func inCameraRecordingVideo(_ msg: Message) async {
        guard let ctrl else { return }

        switch msg {
        case let focus as RemoteCmd.FocusAtPoint:
            // Fire-and-forget; focusing is allowed while recording too.
            try? await ctrl.focusAtPoint(x: focus.x, y: focus.y)

        case is RemoteCmd.RequestKeyframe:
            // The preview stream keeps flowing while recording, so a desynced
            // monitor decoder can ask for a keyframe here too.
            frameSender?.requestKeyframe()

        case let ack as RemoteCmd.StartRecordingVideoAck:
            // The pipeline's success ack — the start handshake's answer —
            // forwarded across the wire, followed by the state report (the
            // recording-truth channel). While unlinked the send helper drops
            // them (camera holds its post); a rejoining monitor gets the
            // truth from the link-up report.
            guard await sendOrGoToScanning(ack, mode: .reliable) else { break }
            sendCameraStateReport()

        case let stop as RemoteCmd.StopRecordingVideo:
            ctrl.stopRecordingVideo(stop.sendMediaToPeer)
            await sendOrGoToScanning(RemoteCmd.StopRecordingVideoAck(sender: nil), mode: .reliable)
            await transition(to: .cameraTransmittingVideo)

        case let scheduled as RemoteCmd.ScheduledStopRecording:
            await handleScheduledStopRecording(scheduled)

        case let profile as RemoteCmd.SetStreamProfile:
            // The preview keeps streaming while recording, so a focus change
            // can retune this lane here too.
            ctrl.applyStreamProfile(StreamProfile(
                maxLongEdge: CGFloat(profile.maxLongEdge),
                bitrateKbps: UInt32(max(0, profile.bitrateKbps)),
                fps: UInt32(max(0, profile.fps))))

        case let disconnected as DisconnectPeer:
            if let lost = disconnected.peer, lost == peer, connectedPeers.isEmpty {
                // A link drop is NOT an input to the recording state machine —
                // the take keeps rolling in place, with the on-camera stop as
                // the escape hatch. A recording ends only for an explicit
                // stop, a deliberate EndSession, leaving the screen, or
                // capture failure; a rejoining remote re-derives the live
                // recording from CameraState.
                holdCameraRoleThroughDrop()
            }

        case let connected as OnConnectToDevice:
            await rebindCameraPeer(connected)

        case let became as RemoteCmd.PeerBecameMonitor:
            // The rejoined monitor announced itself — version-gate it, then
            // answer with capabilities unprompted, exactly like `.camera`
            // does. The response carries the live recording truth the
            // monitor derives its screen from.
            guard await enforcePeerAppVersion(became) else { break }
            await attemptToSendCapabilities(attempt: 0)

        case let became as RemoteCmd.RoleAnnouncement:
            await enforcePeerAppVersion(became)

        case is RemoteCmd.RequestCameraCapabilities:
            await attemptToSendCapabilities(attempt: 0)

        case is RemoteCmd.EndSession:
            // A deliberate goodbye is intent, not a drop: finalize + save,
            // then leave like any deliberate end (handleRoot pops to scanning).
            ctrl.stopRecordingVideo(false)
            await handleRoot(msg)

        case is UICmd.StopRecordingLocally:
            // The on-camera stop: finalize + save locally. The machine stays
            // HERE until the pipeline reports the stop — the recording is a
            // fact until the writer says otherwise — so the settle (and the
            // state report it sends) always carries the finalized truth.
            ctrl.stopRecordingVideo(false)

        case is RemoteCmd.StopRecordingVideoResp:
            // The pipeline finished a locally-initiated stop (on-camera stop,
            // or a capture interruption that finalized at the capture layer)
            // and already saved the clip. Settle to idle; entering `.camera`
            // reports the new truth to any linked remote.
            await transition(to: .camera)

        case is UICmd.ScannerDidAppear:
            ctrl.stopRecordingVideo(false)
            await leaveSession()

        case is UICmd.UnbecomeCamera:
            ctrl.stopRecordingVideo(false)
            await transition(to: .connected)

        case is UICmd.MicrophoneAccessDenied:
            await sendOrGoToScanning(RemoteCmd.StopRecordingVideoAck(sender: nil), mode: .reliable)
            await sendOrGoToScanning(RemoteCmd.StopRecordingVideoResp(error: unableToProcessError(msg)), mode: .reliable)
            await transition(to: .camera)

        case let terminated as UICmd.RecordingTerminated:
            // The pipeline is the source of truth and has already ended the
            // recording and saved what it could — route its error through the
            // stop-response path the monitor already handles (the send helper
            // drops it while unlinked), and return this camera to idle.
            guard await sendOrGoToScanning(RemoteCmd.StopRecordingVideoResp(error: terminated.error), mode: .reliable) else { break }
            await transition(to: .camera)

        default:
            if await handleControl(msg, phase: .recording) { return }
            await handleRoot(msg)
        }
    }

    /// The camera screen's reconnect chip (and, while recording, the on-camera
    /// stop button) are a function of exactly one fact: "on the camera screen
    /// with the remote gone". Set at the drop, cleared at the rebind; every
    /// path back to idle chrome also clears it via the rig.
    private func setAwaitingRemote(_ awaiting: Bool, ctrl: CameraControlling) {
        OperationQueue.main.addOperation {
            ctrl.cameraViewModel.isAwaitingRemoteReconnect = awaiting
        }
    }

    /// The one drop behavior for EVERY camera state: hold the post. The link
    /// clears, the advertiser re-arms so the remote can rejoin, and the screen
    /// shows the reconnect chip — no pop, no `.reconnecting` (a monitor-only
    /// state), no rig teardown. Whatever the camera was doing (idle, taking a
    /// picture, recording, transferring) simply continues or settles to idle.
    private func holdCameraRoleThroughDrop() {
        link = .none
        // Reset the TRANSPORT while holding the ROLE: the dead link's session
        // state must not leak into the next handshake (the scanner's own
        // restart path has always disconnected first — a drop deserves the
        // same hygiene, or ghost connections accumulate with every drop).
        multipeerService?.disconnect()
        if let liveLobby = lobby?.value { restartDiscovery(lobby: liveLobby) }
        if let ctrl {
            setAwaitingRemote(true, ctrl: ctrl)
            ctrl.cameraViewModel.setConnectedPeerName(nil)
        }
    }

    /// The one rejoin behavior for every camera state: re-bind in place — no
    /// role re-entry, no rig rebuild. The frame sender is pointed at the new
    /// transport and the role re-announced; the monitor's answer flow
    /// (`PeerBecameMonitor` → capabilities carrying the recording truth) does
    /// the rest.
    private func rebindCameraPeer(_ connected: OnConnectToDevice) async {
        link = .linked(connected.peer)
        if let ctrl {
            setAwaitingRemote(false, ctrl: ctrl)
            ctrl.cameraViewModel.setConnectedPeerName(connected.peer.displayName)
        }
        if let peer, let transport = multipeerService {
            frameSender?.setSession(peer: peer, transport: transport)
        }
        guard await sendOrGoToScanning(RemoteCmd.PeerBecameCamera.createWithDefaults()) else { return }
        // Link-up truth push: the rejoining remote projects its screen from
        // this report (and may additionally request one — idempotent).
        sendCameraStateReport()
    }

    private func inCameraTransmittingVideo(_ msg: Message) async {
        switch msg {
        case is RemoteCmd.RequestKeyframe:
            // A video file transfer saturates the link while the preview keeps
            // streaming, so this is one of the likeliest places to desync — and
            // the one place the request used to be dropped on the floor.
            frameSender?.requestKeyframe()

        case let started as UICmd.VideoResourceTransferStarted:
            ctrl?.cameraViewModel.startVideoTransfer(totalBytes: started.totalBytes)

        case let progress as UICmd.VideoResourceTransferProgress:
            ctrl?.cameraViewModel.updateVideoTransferProgress(
                completedBytes: progress.completedBytes, totalBytes: progress.totalBytes)
            ctrl?.cameraViewModel.updateVideoTransferSpeed(progress.transferSpeed)

        case is UICmd.VideoResourceTransferCompleted, is UICmd.VideoResourceTransferFailed:
            ctrl?.cameraViewModel.finishVideoTransfer()

        case let resp as RemoteCmd.StopRecordingVideoResp:
            guard await sendOrGoToScanning(resp) else { break }
            // Deferred so already-enqueued messages land in this state first.
            tell(DeferredPopToCamera())

        case let terminated as UICmd.RecordingTerminated:
            // The finalize failed under a remote-initiated stop: the pipeline
            // saved the salvageable fragments; report the truth instead of a
            // clean stop response.
            guard await sendOrGoToScanning(RemoteCmd.StopRecordingVideoResp(error: terminated.error), mode: .reliable) else { break }
            tell(DeferredPopToCamera())

        case is DeferredPopToCamera:
            await transition(to: .camera)

        case is DeferredPopAndScan:
            await leaveSession()

        case let disconnected as DisconnectPeer:
            if let lost = disconnected.peer, lost == peer, connectedPeers.isEmpty {
                // Hold the post — and settle: the transfer this state exists
                // for died with the link, and the clip is already saved
                // locally (the multicam director re-collects it on rejoin via
                // RequestVideoResend). Deferred so in-flight transfer events
                // land here first.
                holdCameraRoleThroughDrop()
                tell(DeferredPopToCamera())
            }

        case let connected as OnConnectToDevice:
            await rebindCameraPeer(connected)

        case is UICmd.ScannerDidAppear:
            tell(DeferredPopAndScan())

        default:
            if await handleControl(msg, phase: .transmittingVideo) { return }
            await handleRoot(msg)
        }
    }

    // MARK: - Progress alerts (camera "Taking picture" only)
    //
    // Camera-side only. The director's in-flight feedback is its lane snapshot,
    // drawn on the control the user pressed; a modal there would cover the
    // preview they are framing with.

    private var alertHandle: AlertHandle?

    private func showCameraAlert(_ title: String) async {
        let presenter = alertPresenter
        alertHandle = await withCheckedContinuation { continuation in
            OperationQueue.main.addOperation {
                continuation.resume(returning: presenter.showAlert(title: title))
            }
        }
    }

    private func dismissCameraAlert() async {
        guard let handle = alertHandle else { return }
        alertHandle = nil
        let presenter = alertPresenter
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            OperationQueue.main.addOperation {
                presenter.dismissAlert(handle)
                continuation.resume()
            }
        }
    }

    private func showErrorAlert(_ title: String) {
        let presenter = alertPresenter
        OperationQueue.main.addOperation {
            presenter.showError(title: title)
        }
    }

    // MARK: - Peer-backgrounded reconnect flow (C-5)

    /// Tell the peer we are leaving on purpose, so it stops reconnecting.
    /// Best-effort and briefly awaited: the send is queued on the connection
    /// we are about to close, so give it a moment to reach the wire.
    private func announceEndOfSession() async {
        guard peer != nil, !connectedPeers.isEmpty else { return }
        _ = sendMessage(RemoteCmd.EndSession())
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    // MARK: - A second camera's lane

    /// A phone shooting with both cameras runs its second camera as a camera
    /// session of its own, on a lane of the connection the first one already
    /// holds (`LaneTransport.swift`). This is that session's whole entry:
    /// there is no scanner and no role screen to come through, so it starts
    /// in the camera role and announces itself, which is what makes the
    /// director add it to the rig.
    func joinAsCameraLane(transport: any MultipeerServiceProtocol,
                          lobby: ScannerLobby, ctrl: CameraControlling) async {
        transport.delegate = self
        multipeerService = transport
        transportShared.value = transport
        self.lobby = WeakScannerLobby(lobby)
        self.ctrl = ctrl
        link = transport.connectedPeers.first.map { .linked($0) } ?? .none
        await transition(to: .camera)
        guard peer != nil else { return }
        await sendOrGoToScanning(RemoteCmd.PeerBecameCamera.createWithDefaults())
    }

    /// The lane is over (the phone went back to one camera): say goodbye so
    /// the director drops it rather than waiting for it to come back.
    func leaveAsCameraLane() async {
        await leaveSession()
    }

    /// Leave the session for good: announce, forget, drop.
    ///
    /// The order is load-bearing. Announcing needs the link still up, and
    /// `EndSession` is what stops the peer chasing us. Forgetting the peer is
    /// the half only this side can do — remembered, the loss that follows our
    /// own teardown reads as a drop and starts a wait. The close is explicit
    /// because `popToScanning` does nothing when we are already scanning.
    private func leaveSession() async {
        await announceEndOfSession()
        link = .none
        multipeerService?.disconnect()
        await popToScanning()
    }

    /// The overlay is a function of the state: it is up in `.reconnecting` and
    /// nowhere else. Called from `transition`, so the two move together.
    private func publishWaitingOverlay() {
        let status = peerLinkStatus
        let name = state.awaitedPeer?.displayName
        Task { @MainActor in
            if let name {
                status.setReconnecting(peerName: name)
            } else {
                status.setLinked()
            }
        }
    }

    /// The session peer's link ended. Everything the session knows survives in
    /// `.reconnecting` until the peer returns or the user gives up; the peer is
    /// forgotten as a transport target because there is nothing to talk to.
    private func loseSessionPeer(_ lostPeer: MCPeerID) async {
        link = .none
        await transition(to: .reconnecting(peer: lostPeer))
    }

    /// The user gave up on a peer that has not come back.
    private func stopWaiting() async {
        guard state.awaitedPeer != nil else { return }
        await transition(to: .scanning)
        if let liveLobby = lobby?.value {
            OperationQueue.main.addOperation {
                liveLobby.scannerViewModel.connectCancelled()
            }
        }
    }

    /// One tick of the wait. Each tick restarts the browse rather than dialing:
    /// the endpoint we hold was learned before the link died, and after the
    /// interface goes down it addresses nothing. A fresh browse re-reports the
    /// peer, and `BrowserFoundPeer` is what issues the invitation.
    ///
    /// Monitor only — the tick's one job is re-browsing, and the camera's half
    /// of a wait is advertising, re-armed on entry and on foreground (its
    /// listener must not be rebuilt on a cadence: publishing a new one cancels
    /// the old, cutting off an inbound handshake).
    private func armReconnectRetry(_ peer: MCPeerID) {
        guard lobby?.value?.role == .monitor else { return }
        reconnectRetryTask?.cancel()
        reconnectRetryTask = PeerReconnect.scheduleTick(after: reconnectRetryDelay) { [weak self] in
            self?.tell(UICmd.RetryReconnect(peer: peer))
        }
    }

    // MARK: - Root (any state whose handler delegates here)

    private func handleRoot(_ msg: Message) async {
        switch msg {
        case is RemoteCmd.EndSession:
            // The peer is leaving on purpose, so the goodbye is the end of the
            // session: leave now. The disconnect that follows matches no peer
            // and starts no wait.
            link = .none
            await popToScanning()

        case is UICmd.AppForegrounded:
            await rearmAfterForeground()

        case let collect as UICmd.SetMulticamCollecting:
            multicamCollecting = collect.on
            if collect.on {
                // Clear per-cycle bookkeeping but never a live link: seed the
                // collected set from the current connections and report them
                // to the scanner. On a first, clean scan this is a no-op.
                multicamInviteAttempts = [:]
                multicamCollectedPeers = connectedPeers
                let liveLinks = connectedPeers
                if let liveLobby = lobby?.value {
                    OperationQueue.main.addOperation {
                        liveLobby.rearmMulticamScanner(liveLinks: liveLinks)
                    }
                }
            }

        case is RemoteCmd.RequestVideoResend:
            // Auto-collect retry: the director's transfer failed. Re-send the
            // last multicam clip, which we kept for exactly this.
            if let url = lastMulticamClipURL, FileManager.default.fileExists(atPath: url.path),
               let name = pendingVideoSyncMetadata?.videoFilename() {
                for director in connectedPeers {
                    await sendVideoResourceNow(url: url, name: name, to: director)
                }
            }

        case is UICmd.PeerTrafficObserved:
            // Arrives with every inbound message; only a wait cares (see
            // `inReconnecting`), and it is swallowed here so the rest of the
            // machine does not log it as unhandled.
            break

        case is UICmd.CancelReconnect, is UICmd.StopScanning:
            // Nothing is being waited on outside `.reconnecting`.
            break

        case let become as UICmd.BecomeWatchCamera:
            ctrl = become.ctrl
            await transition(to: .watchCamera)

        case let request as UICmd.RequestWatchStateReply:
            await replyWithWatchState(request)

        case let rejected as UICmd.BecomeCamera:
            rejected.ctrl.exitCamera()

        case is RemoteCmd.TakePic:
            await sendOrGoToScanning(RemoteCmd.TakePicResp(sender: nil, error: unableToProcessError(msg)))
        case let scheduled as RemoteCmd.ScheduledCapture:
            // Not in a state that can take a picture — nack so the director's
            // ack aggregation completes instead of timing out.
            await sendOrGoToScanning(RemoteCmd.ScheduledCaptureAck(
                captureId: scheduled.captureId, error: unableToProcessError(msg)))
        case let scheduled as RemoteCmd.ScheduledStartRecording:
            await sendOrGoToScanning(RemoteCmd.ScheduledRecordingAck(
                captureId: scheduled.captureId, isStop: false, error: unableToProcessError(msg)))
        case let scheduled as RemoteCmd.ScheduledStopRecording:
            await sendOrGoToScanning(RemoteCmd.ScheduledRecordingAck(
                captureId: scheduled.captureId, isStop: true, error: unableToProcessError(msg)))
        case is RemoteCmd.StartRecordingVideo:
            await sendOrGoToScanning(RemoteCmd.StartRecordingVideoAck(sender: nil, error: unableToProcessError(msg)))
        case is RemoteCmd.StopRecordingVideo:
            await sendOrGoToScanning(RemoteCmd.StopRecordingVideoResp(error: unableToProcessError(msg)))

        case let capabilities as RemoteCmd.CameraCapabilitiesResp:
            // Forward capabilities to the connected monitor.
            await sendOrGoToScanning(capabilities)

        case let ui as UICmd.SetCameraPreviewMode:
            // Camera side: a local toggle from this device's own chrome. The
            // remote learns of it like any camera-originated change — a
            // state push. (`ctrl` is nil on a remote, so this no-ops there.)
            if let ctrl {
                await ctrl.setPreviewMode(ui.mode)
                await attemptToSendCapabilities(attempt: 0)
            }

        case let retry as RetryCapabilities:
            await attemptToSendCapabilities(attempt: retry.attempt)

        case let sendVideo as UICmd.SendVideoResource:
            await handleSendVideoResource(sendVideo)

        case let completed as UICmd.VideoResourceTransferCompleted:
            if completed.success {
                await sendOrGoToScanning(RemoteCmd.StopRecordingVideoResp())
            }

        case let failed as UICmd.VideoResourceTransferFailed:
            await sendOrGoToScanning(RemoteCmd.StopRecordingVideoResp(error: failed.error))

        case is IncompatibilityDetected:
            await showIncompatibilityMessage()

        case is FrameSendFailed:
            // Same role split as the send helper: a peerless camera expects
            // sends to fail (the remote is away) and holds its post — the
            // disconnect event owns the hold. A failure on a live link, or on
            // the monitor, still means the session is dead.
            if state.isCameraRole && connectedPeers.isEmpty { break }
            await popToScanning()
            showErrorAlert(NSLocalizedString("Connection error", comment: ""))

        default:
            // A control command outside the camera screen is still answered
            // (refused), never dropped.
            if await handleControl(msg, phase: .notCamera) { return }
            // A message with no handler in any state is DROPPED with no reply —
            // the sender's request hangs until its own timeout. Warning-level:
            // this is the bad-state trail.
            logWarning("session: \(type(of: msg)) DROPPED — no handler in \(state.name)")
        }
    }

    /// Camera side: apply + persist the local preview mode and report it back to
    /// the monitor. A no-op off the camera (no `ctrl`). The report is
    /// best-effort (`sendMessage`, not `sendOrGoToScanning`): a local toggle
    /// while briefly unlinked must never tear the session down.
    // MARK: - Video resource transfer (camera side)

    private func handleSendVideoResource(_ sendVideo: UICmd.SendVideoResource) async {
        guard sendVideo.shouldSendToPeer else {
            await sendOrGoToScanning(RemoteCmd.StopRecordingVideoResp())
            return
        }

        let peers = connectedPeers
        guard !peers.isEmpty, let multipeerService else {
            let error = NSError(domain: "VideoTransfer", code: 1, userInfo: [NSLocalizedDescriptionKey: "No connected peers"])
            tell(UICmd.VideoResourceTransferFailed(error: error, resourceName: "unknown", sender: nil))
            return
        }

        let fileSize: Int64
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: sendVideo.videoURL.path)
            fileSize = attributes[.size] as? Int64 ?? 0
        } catch {
            tell(UICmd.VideoResourceTransferFailed(error: error, resourceName: "unknown", sender: nil))
            return
        }

        // Multicam auto-collect: name the transfer with the shot's file name
        // so the director saves it under the same name, remember the clip for a
        // possible retry, and stagger the send by camera index so N clips don't
        // saturate the link at once.
        let multicamMeta = pendingVideoSyncMetadata
        let resourceName = multicamMeta?.videoFilename() ?? "video_\(UUID().uuidString).mov"
        if multicamMeta != nil { lastMulticamClipURL = sendVideo.videoURL }
        let staggerDelay = multicamMeta.map { Double($0.cameraIndex - 1) * multicamTransferStaggerSeconds } ?? 0
        tell(UICmd.VideoResourceTransferStarted(totalBytes: fileSize, resourceName: resourceName, sender: nil))

        let url = sendVideo.videoURL
        for peer in peers {
            if staggerDelay > 0 {
                let ns = UInt64(staggerDelay * 1_000_000_000)
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: ns)
                    await self?.sendVideoResourceNow(url: url, name: resourceName, to: peer)
                }
            } else {
                await sendVideoResourceNow(url: url, name: resourceName, to: peer)
            }
        }
    }

    /// The actual staggered send of one clip to one peer.
    private func sendVideoResourceNow(url: URL, name: String, to peer: MCPeerID) async {
        guard let multipeerService else { return }
        let sendProgress = multipeerService.sendResource(at: url, withName: name, toPeer: peer) { [weak self] error in
            if let error {
                self?.tell(UICmd.VideoResourceTransferFailed(error: error, resourceName: name, sender: nil))
            } else {
                self?.tell(UICmd.VideoResourceTransferCompleted(resourceName: name, success: true, sender: nil))
            }
        }
        if let progress = sendProgress {
            trackSendProgress(progress, resourceName: name, into: multipeerService)
        }
    }

    private nonisolated func trackSendProgress(_ progress: Progress,
                                               resourceName: String,
                                               into service: any MultipeerServiceProtocol) {
        final class SpeedTracker {
            var lastUpdateTime = Date()
            var lastCompletedBytes: Int64 = 0
            var lastCalculatedSpeed: Double = 0.0
        }
        let speedTracker = SpeedTracker()

        let service = service
        progress.publisher(for: \.fractionCompleted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] fractionCompleted in
                let completedBytes = Int64(Double(progress.totalUnitCount) * fractionCompleted)
                let currentTime = Date()
                let timeElapsed = currentTime.timeIntervalSince(speedTracker.lastUpdateTime)
                let bytesTransferred = completedBytes - speedTracker.lastCompletedBytes

                let transferSpeed: Double
                if timeElapsed > 0.5 && bytesTransferred > 0 {
                    transferSpeed = Double(bytesTransferred) / timeElapsed
                    speedTracker.lastUpdateTime = currentTime
                    speedTracker.lastCompletedBytes = completedBytes
                    speedTracker.lastCalculatedSpeed = transferSpeed
                } else {
                    transferSpeed = speedTracker.lastCalculatedSpeed
                }

                self?.tell(UICmd.VideoResourceTransferProgress(
                    completedBytes: completedBytes,
                    totalBytes: progress.totalUnitCount,
                    progress: fractionCompleted,
                    resourceName: resourceName,
                    transferSpeed: transferSpeed,
                    sender: nil))
            }
            .store(in: &service.progressCancellables)
    }

    // MARK: - Watch family

    private func inWatchCamera(_ msg: Message) async {
        guard let ctrl else { return }

        switch msg {
        case is RemoteCmd.TakePic:
            ctrl.currentCameraMode = ctrl.currentCameraMode.stillMode
            ctrl.takePicture(false)
            let generation = scheduleTimeout(.watchRemoteCameraTakingPic)
            await transition(to: .watchCameraTakingPic(generation: generation))

        case is RemoteCmd.StartRecordingVideo:
            guard ctrl.isMicrophoneAuthorized else {
                ctrl.requestMicrophoneAccess()
                await pushWatchState(event: .microphonedenied)
                break
            }
            ctrl.currentCameraMode = .Video
            ctrl.startRecordingVideo()
            let generation = scheduleTimeout(.watchRemoteCameraStartingVideo)
            await transition(to: .watchCameraStartingVideo(generation: generation))

        case is UICmd.MicrophoneAccessDenied:
            await pushWatchState(event: .microphonedenied)

        case let mode as UICmd.SetWatchCameraMode:
            ctrl.currentCameraMode = mode.mode
            ctrl.updateCameraStatus()
            await pushWatchState()

        case let countdown as RemoteCmd.TimerCountdown:
            ctrl.updateTimerCountdown(value: countdown.value)
            watchCountdownRemaining = Int32(max(0, countdown.value))
            await pushWatchState()

        case let picture as UICmd.OnPicture:
            // A capture finished after its sub-state already timed out —
            // correct the Watch with a truthful event.
            if let pic = picture.pic {
                photoLibrarySaver(pic)
                await pushWatchState(event: .phototaken)
            } else {
                await pushWatchState(event: .photoerror)
            }

        case is RemoteCmd.StartRecordingVideoAck, is RemoteCmd.StopRecordingVideoResp:
            await pushWatchState()

        case let zoom as RemoteCmd.SetZoom:
            if (try? await ctrl.setZoom(zoomFactor: zoom.zoomFactor)) != nil {
                await pushWatchState()
            }

        case let lens as RemoteCmd.SwitchLens:
            _ = try? await ctrl.switchLens(to: lens.lensType)
            await pushWatchState()

        case is RemoteCmd.ToggleFlash:
            _ = try? await ctrl.toggleFlash()
            await pushWatchState()

        case is RemoteCmd.ToggleTorch:
            _ = try? await ctrl.toggleTorch()
            await pushWatchState()

        case is RemoteCmd.ToggleCamera:
            _ = try? await ctrl.toggleCamera()
            await ctrl.gatherAllCameraCapabilities()
            await pushWatchState()

        case is RemoteCmd.RequestCameraCapabilities:
            await ctrl.gatherAllCameraCapabilities()
            await pushWatchState()

        case is UICmd.UnbecomeWatchCamera, is UICmd.UnbecomeCamera:
            watchStatePusher.pushDisconnectedState()
            await transition(to: .waitingForLobby)

        case is UICmd.StateTimeout:
            break // stale timeout from a completed sub-state

        default:
            await handleRoot(msg)
        }
    }

    private func inWatchCameraTakingPic(_ msg: Message, generation: Int) async {
        guard let ctrl else { return }

        switch msg {
        case let picture as UICmd.OnPicture:
            if let pic = picture.pic {
                photoLibrarySaver(pic)
                await pushWatchState(event: .phototaken)
            } else {
                await pushWatchState(event: .photoerror)
            }
            await transition(to: .watchCamera)

        case let timeout as UICmd.StateTimeout:
            guard timeout.stateName == .watchRemoteCameraTakingPic && timeout.generation == generation else { break }
            await pushWatchState(event: .photoerror)
            await transition(to: .watchCamera)

        case is RemoteCmd.TakePic:
            break // duplicate; a capture is in flight

        case is RemoteCmd.StartRecordingVideo, is UICmd.SetWatchCameraMode:
            await pushWatchState(event: .busy)

        case let zoom as RemoteCmd.SetZoom:
            if (try? await ctrl.setZoom(zoomFactor: zoom.zoomFactor)) != nil {
                await pushWatchState()
            }

        case is RemoteCmd.RequestCameraCapabilities:
            await ctrl.gatherAllCameraCapabilities()
            await pushWatchState()

        case is UICmd.UnbecomeWatchCamera, is UICmd.UnbecomeCamera:
            watchStatePusher.pushDisconnectedState()
            await transition(to: .waitingForLobby)

        default:
            await handleRoot(msg)
        }
    }

    private func inWatchCameraStartingVideo(_ msg: Message, generation: Int) async {
        guard let ctrl else { return }

        switch msg {
        case let ack as RemoteCmd.StartRecordingVideoAck:
            if ack.error != nil {
                await pushWatchState(event: .recordingfailed)
                await transition(to: .watchCamera)
            } else {
                await pushWatchState(event: .recordingstarted)
                // In-place replacement (the old discardOld swap).
                state = .watchCameraRecordingVideo(stopGeneration: nil)
            }

        case is UICmd.MicrophoneAccessDenied:
            await pushWatchState(event: .microphonedenied)
            await transition(to: .watchCamera)

        case let timeout as UICmd.StateTimeout:
            guard timeout.stateName == .watchRemoteCameraStartingVideo && timeout.generation == generation else { break }
            ctrl.stopRecordingVideo(false)
            await pushWatchState(event: .recordingfailed)
            await transition(to: .watchCamera)

        case is RemoteCmd.StopRecordingVideo:
            ctrl.stopRecordingVideo(false)
            await pushWatchState(event: .recordingstopped)
            await transition(to: .watchCamera)

        case is RemoteCmd.TakePic, is RemoteCmd.StartRecordingVideo, is UICmd.SetWatchCameraMode:
            await pushWatchState(event: .busy)

        case let zoom as RemoteCmd.SetZoom:
            if (try? await ctrl.setZoom(zoomFactor: zoom.zoomFactor)) != nil {
                await pushWatchState()
            }

        case is UICmd.UnbecomeWatchCamera, is UICmd.UnbecomeCamera:
            ctrl.stopRecordingVideo(false)
            watchStatePusher.pushDisconnectedState()
            await transition(to: .waitingForLobby)

        default:
            await handleRoot(msg)
        }
    }

    private func inWatchCameraRecordingVideo(_ msg: Message, stopGeneration: Int?) async {
        guard let ctrl else { return }

        switch msg {
        case is RemoteCmd.StopRecordingVideo:
            guard stopGeneration == nil else { break } // stop already in flight
            let generation = scheduleTimeout(.watchRemoteCameraRecordingVideo)
            state = .watchCameraRecordingVideo(stopGeneration: generation)
            ctrl.stopRecordingVideo(false)

        case is RemoteCmd.StopRecordingVideoResp:
            await pushWatchState(event: .recordingstopped)
            await transition(to: .watchCamera)

        case is UICmd.SendVideoResource:
            // Watch mode saves locally; the resource message doubles as the
            // "recording finished" signal.
            await pushWatchState(event: .recordingstopped)
            await transition(to: .watchCamera)

        case let timeout as UICmd.StateTimeout:
            guard timeout.stateName == .watchRemoteCameraRecordingVideo,
                  let stopGeneration, timeout.generation == stopGeneration else { break }
            await pushWatchState(event: .recordingfailed)
            await transition(to: .watchCamera)

        case is RemoteCmd.TakePic, is RemoteCmd.StartRecordingVideo, is UICmd.SetWatchCameraMode:
            await pushWatchState(event: .busyrecording)

        case let zoom as RemoteCmd.SetZoom:
            if (try? await ctrl.setZoom(zoomFactor: zoom.zoomFactor)) != nil {
                await pushWatchState()
            }

        case let lens as RemoteCmd.SwitchLens:
            _ = try? await ctrl.switchLens(to: lens.lensType)
            await pushWatchState()

        case is RemoteCmd.ToggleTorch:
            _ = try? await ctrl.toggleTorch()
            await pushWatchState()

        case is RemoteCmd.RequestCameraCapabilities:
            await ctrl.gatherAllCameraCapabilities()
            await pushWatchState()

        case is UICmd.UnbecomeWatchCamera, is UICmd.UnbecomeCamera:
            ctrl.stopRecordingVideo(false)
            watchStatePusher.pushDisconnectedState()
            await transition(to: .waitingForLobby)

        default:
            await handleRoot(msg)
        }
    }

    // MARK: - Watch state snapshot

    /// True while the machine is in any Watch Remote camera state.
    private var isInWatchState: Bool {
        switch state {
        case .watchCamera, .watchCameraTakingPic, .watchCameraStartingVideo, .watchCameraRecordingVideo:
            return true
        default:
            return false
        }
    }

    /// Answers a Watch `.requeststate` command authoritatively. In a watch state the
    /// reply carries `Ok` plus the full camera snapshot (freshly epoch-stamped, like
    /// `pushCameraState`); otherwise it truthfully reports `.notinwatchmode`. This is
    /// the one place the "phone is ready" verdict and the snapshot travel together, so
    /// the Watch never receives an Ok that isn't backed by state.
    private func replyWithWatchState(_ request: UICmd.RequestWatchStateReply) async {
        guard isInWatchState, let ctrl else {
            request.reply(WatchStateReplyEncoder.encode(status: .notinwatchmode, snapshot: nil))
            return
        }
        var snapshot = await Self.watchStateSnapshot(
            ctrl: ctrl,
            isBackgrounded: isPhoneBackgrounded(),
            countdownRemaining: watchCountdownRemaining)
        snapshot.stateEpochMs = UInt64(Date().timeIntervalSince1970 * 1000)
        request.reply(WatchStateReplyEncoder.encode(status: .ok, snapshot: snapshot))
    }

    func pushWatchState(event: RemoteShutter_WatchEventType = .unknown) async {
        guard let ctrl else { return }
        let snapshot = await Self.watchStateSnapshot(
            ctrl: ctrl,
            event: event,
            isBackgrounded: isPhoneBackgrounded(),
            countdownRemaining: watchCountdownRemaining)
        watchStatePusher.pushCameraState(snapshot)
    }

    static func watchStateSnapshot(ctrl: CameraControlling,
                                   event: RemoteShutter_WatchEventType = .unknown,
                                   isBackgrounded: Bool = false,
                                   countdownRemaining: Int32 = 0) async -> WatchCameraStateSnapshot {
        var snapshot = WatchCameraStateSnapshot()
        // Readiness is decided here and nowhere else: the phone can only capture while
        // foregrounded. A backgrounded/locked phone reports not-ready (routed to the
        // Watch's "app closed" screen), suppressing any transient capture event or
        // countdown that was in flight — the timer is suspended with the app anyway.
        snapshot.readiness = isBackgrounded ? .phonebackgrounded : .ready
        snapshot.event = isBackgrounded ? .unknown : event
        snapshot.countdownRemainingSecs = isBackgrounded ? 0 : countdownRemaining
        snapshot.currentZoomFactor = Double(await ctrl.getCurrentZoomFactor())
        snapshot.minZoomFactor = Double(await ctrl.getMinZoomFactor())
        snapshot.maxZoomFactor = Double(await ctrl.getMaxZoomFactor())
        snapshot.isRecording = ctrl.isRecording
        snapshot.currentMode = ctrl.currentCameraMode == .Video ? .video : .photo
        snapshot.currentLensType = RemoteShutter_CameraLensType(rawValue: Int8(await ctrl.getCurrentLensType().rawValue)) ?? .wideangle
        snapshot.availableLensTypes = await ctrl.getAvailableLensTypes().compactMap {
            RemoteShutter_CameraLensType(rawValue: Int8($0.rawValue))
        }
        snapshot.flashMode = RemoteShutter_FlashMode(rawValue: Int8(await ctrl.currentFlashMode().rawValue)) ?? .off
        snapshot.isTorchEnabled = await ctrl.isTorchActive()
        snapshot.zoomStops = await ctrl.getZoomStops().map { Double($0) }
        snapshot.wideAngleZoomFactor = Double(await ctrl.getWideAngleZoomFactor())
        return snapshot
    }

    // MARK: - Incompatibility

    /// Ends the session and prompts for an update. The exit is a deliberate
    /// one — a peer we refuse must be told, or it reconnects into the same
    /// refusal a second later. The wording follows the verdict so the user
    /// learns *which* device is behind; callers that only know "something is
    /// too old" take the default.
    private func showIncompatibilityMessage(
        _ verdict: PeerAppCompatibility.Verdict = .unknownPeerVersion
    ) async {
        await leaveSession()
        let (title, body) = Self.incompatibilityCopy(for: verdict)
        OperationQueue.main.addOperation {
            let alert = UIAlertController(title: title, message: body)
            alert.addAction(UIAlertAction(
                title: NSLocalizedString("IncompatibleUpdateButton",
                                         comment: "Button opening the App Store listing"),
                style: .default
            ) { _ in
                UIApplication.shared.open(AppStoreURL, options: [:], completionHandler: nil)
            })
            alert.show(true)
        }
    }

    private static func incompatibilityCopy(
        for verdict: PeerAppCompatibility.Verdict
    ) -> (title: String, body: String) {
        switch verdict {
        case .peerNeedsUpdate:
            return (NSLocalizedString("IncompatiblePeerTitle",
                                      comment: "Alert title: the other device is out of date"),
                    NSLocalizedString("IncompatiblePeerBody",
                                      comment: "Alert body: ask the other device to update"))
        case .selfNeedsUpdate:
            return (NSLocalizedString("IncompatibleSelfTitle",
                                      comment: "Alert title: this device is out of date"),
                    NSLocalizedString("IncompatibleSelfBody",
                                      comment: "Alert body: update this device"))
        case .compatible, .unknownPeerVersion:
            return (NSLocalizedString("IncompatibleBothTitle",
                                      comment: "Alert title: version mismatch, side unknown"),
                    NSLocalizedString("IncompatibleBothBody",
                                      comment: "Alert body: update both devices"))
        }
    }

    // MARK: - Photo/video library

    private nonisolated func savePictureToLibrary(_ data: Data) {
        PHPhotoLibrary.requestAuthorization { status in
            guard status == .authorized else {
                DispatchQueue.main.async {
                    showPhotosAccessDeniedModal(for: .photo)
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let creationRequest = PHAssetCreationRequest.forAsset()
                creationRequest.addResource(with: .photo, data: data, options: nil)
                RemoteShutterAlbum.add(creationRequest)
            }) { (success: Bool, _: Error?) in
                if success {
                    logDebug("Saved photo!")
                } else {
                    logWarning("Failed to save photo!")
                }
            }
        }
    }

    /// Save a synced multicam still: the image is stamped with the shot's sync
    /// fields (EXIF) and lands under the file name the director sent,
    /// so any editor can group and align the angles. Full-res stays on this
    /// camera — the director does not collect stills in v1.
    private nonisolated func saveSyncedPictureToLibrary(_ data: Data,
                                                        metadata: CaptureSyncMetadata) {
        let stamped = metadata.stamped(data)
        // HEIC magic: bytes 4..12 are "ftyp" then a heic/heix/mif1 brand.
        let isHEIC = stamped.count > 12
            && stamped[4] == 0x66 && stamped[5] == 0x74
            && stamped[6] == 0x79 && stamped[7] == 0x70
        PHPhotoLibrary.requestAuthorization { status in
            guard status == .authorized else {
                DispatchQueue.main.async {
                    showPhotosAccessDeniedModal(for: .photo)
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = metadata.photoFilename(isHEIC: isHEIC)
                let creationRequest = PHAssetCreationRequest.forAsset()
                creationRequest.addResource(with: .photo, data: stamped, options: options)
                RemoteShutterAlbum.add(creationRequest)
            }) { (success: Bool, _: Error?) in
                print(success ? "Saved synced photo \(metadata.fileName)"
                              : "Failed to save synced photo!")
            }
        }
    }

}

// MARK: - MultipeerServiceDelegate

extension SessionCoordinator: MultipeerServiceDelegate {

    public nonisolated func didReceiveMessage(_ message: Message, from peer: MCPeerID) {
        if let ping = message as? RemoteCmd.ClockSyncPing {
            // Answered here, off the actor inbox: the sample's quality is the
            // camera clock *at receipt*, and queuing behind state-machine work
            // would smear it (same pacing argument as didReceiveFrameRequest).
            // Stateless, so no isolation is needed.
            _ = transportShared.value?.send(
                RemoteCmd.ClockSyncPong(echoT0Millis: ping.t0Millis,
                                        cameraClockMillis: SyncClock.nowMillis()),
                to: [peer], mode: .reliable)
            tell(UICmd.PeerTrafficObserved())
            return
        }
        // `peer` is otherwise deliberately unused: this coordinator links
        // exactly one peer, so every message's source is unambiguous. The
        // multicam director's controller is the consumer that routes by it.
        tell(UICmd.PeerTrafficObserved())
        tell(message)
    }

    public nonisolated func didReceiveFrameRequest(_ request: RemoteCmd.RequestFrame) {
        // Straight to the frame streamer — pacing must not queue behind
        // state-machine work.
        frameSenderShared.value?.receiveAck(request)
        tell(UICmd.PeerTrafficObserved())
    }

    public nonisolated func didReceiveFrame(_ frame: RemoteCmd.SendFrame, from peer: MCPeerID) {
        tell(UICmd.PeerTrafficObserved())
        tell(RemoteCmd.OnFrame(forwarding: frame, from: peer))
    }

    public nonisolated func peerDidConnect(_ peer: MCPeerID) {
        // Warm the transport's unreliable datagram channel: it
        // negotiates lazily on first use (~10s) and silently drops sends
        // until ready ("giving up for participant" in the MC logs). One
        // no-op ping here starts that clock at connect, so negotiation
        // finishes while the user is still picking roles and the live
        // preview flows from its very first frame. RequestFrame is the safe
        // no-op: a stray one is treated as a frame-credit ack, and the
        // credit window clamps at zero.
        _ = transportShared.value?.send(
            RemoteCmd.RequestFrame(sender: nil), to: [peer], mode: .unreliable)
        tell(OnConnectToDevice(peer: peer, sender: nil))
    }

    public nonisolated func peerDidDisconnect(_ peer: MCPeerID) {
        tell(DisconnectPeer(peer: peer, sender: nil))
    }

    public nonisolated func didDetectIncompatibility() {
        // Routed through the inbox — the old code mutated the state stack
        // directly on the delegate thread (a pre-existing race, now gone).
        tell(IncompatibilityDetected())
    }

    public nonisolated func browserDidFindPeer(_ peer: MCPeerID) {
        tell(UICmd.BrowserFoundPeer(peer: peer))
    }

    public nonisolated func browserDidLosePeer(_ peer: MCPeerID) {
        tell(UICmd.BrowserLostPeer(peer: peer))
    }

    public nonisolated func browserDidFail(_ error: Error) {
        logWarning("Browser failed to start browsing: \(error.localizedDescription)")
        tell(UICmd.BrowserFailed(error: error))
    }

    public nonisolated func advertiserDidFail(_ error: Error) {
        // Same user-facing failure as a dead browser: discovery isn't running.
        tell(UICmd.BrowserFailed(error: error))
    }

    public nonisolated func didStartReceivingResource(name resourceName: String, from peer: MCPeerID, progress: Progress) {
        // `peer` unused: this 1:1 coordinator has one source. The multicam
        // director routes by it.
        debugLog("📥 DEBUG: Started receiving resource: \(resourceName)")
        guard resourceName.hasPrefix("video_") else { return }

        tell(UICmd.VideoResourceTransferStarted(
            totalBytes: progress.totalUnitCount, resourceName: resourceName, sender: nil))

        guard let service = transportShared.value else { return }
        trackReceiveProgress(progress, resourceName: resourceName, into: service)
    }

    private nonisolated func trackReceiveProgress(_ progress: Progress,
                                                  resourceName: String,
                                                  into service: any MultipeerServiceProtocol) {
        final class SpeedTracker {
            var lastUpdateTime = Date()
            var lastCompletedBytes: Int64 = 0
            var lastCalculatedSpeed: Double = 0.0
        }
        let speedTracker = SpeedTracker()

        let service = service
        progress.publisher(for: \.fractionCompleted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] fractionCompleted in
                let completedBytes = Int64(Double(progress.totalUnitCount) * fractionCompleted)
                let currentTime = Date()
                let timeElapsed = currentTime.timeIntervalSince(speedTracker.lastUpdateTime)
                let bytesTransferred = completedBytes - speedTracker.lastCompletedBytes

                let transferSpeed: Double
                if timeElapsed > 0.5 && bytesTransferred > 0 {
                    transferSpeed = Double(bytesTransferred) / timeElapsed
                    speedTracker.lastUpdateTime = currentTime
                    speedTracker.lastCompletedBytes = completedBytes
                    speedTracker.lastCalculatedSpeed = transferSpeed
                } else {
                    transferSpeed = speedTracker.lastCalculatedSpeed
                }

                self?.tell(UICmd.VideoResourceTransferProgress(
                    completedBytes: completedBytes,
                    totalBytes: progress.totalUnitCount,
                    progress: fractionCompleted,
                    resourceName: resourceName,
                    transferSpeed: transferSpeed,
                    sender: nil))
            }
            .store(in: &service.progressCancellables)
    }

    public nonisolated func didFinishReceivingResource(name resourceName: String, from peer: MCPeerID, at localURL: URL?, error: Error?) {
        debugLog("📥 DEBUG: Finished receiving resource: \(resourceName)")

        if let error {
            tell(UICmd.VideoResourceTransferFailed(error: error, resourceName: resourceName, sender: nil))
            return
        }

        guard resourceName.hasPrefix("video_") else { return }
        tell(UICmd.VideoResourceTransferCompleted(resourceName: resourceName, success: true, sender: nil))
    }
}
