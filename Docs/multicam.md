# Multicam Director mode — architecture

One phone (the **director**) drives up to four camera phones over the existing
Stormo/QUIC transport, showing a live preview of every angle and firing
**synchronized** photo capture and video recording across all of them. Each
camera saves full-resolution media locally; with **Send Media to Remote** on
(the Settings default) the footage then auto-collects to the director, stamped
with alignment metadata so any editor can line the angles up. Off keeps every
capture on its camera only — the director's setting rides each scheduled
capture/stop command, so the camera decides per shot.

The shape is deliberately lopsided: **one director actor, N unchanged 1:1
cameras.** A camera runs the same `SessionCoordinator` it always has — it never
learns it is one of several. Everything multicam lives on the director, in
`MulticamController`. A single-camera session never enters this code at all: the
scanner hands off to `MulticamController` only when two or more cameras connect,
and every wire message here is gated on a `supports_multicam` capability flag,
so a 9.0.x phone pairs as an ordinary single camera.

> Free tier = 2 cameras, Pro = 4.

## Components & connections

Four isolation domains. The director's UI is main-actor; `MulticamController` is
an actor with a single FIFO inbox; the transport is shared; each camera is its
own process on its own phone.

```mermaid
flowchart LR
    subgraph UI["Director UI · main actor"]
        VC["MulticamViewController"]
        VM["MulticamViewModel<br/>lanes: [CameraLane]"]
        LANE["CameraLane ×N<br/>FrameStreamReceiver + FrameDisplayModel"]
        VIEW["MulticamView · RigTray · Grid"]
    end

    subgraph CTRL["MulticamController · actor"]
        INBOX["tell → AsyncStream FIFO inbox → pump"]
        LINKS["links: [PeerID: CameraLink]<br/>the source of truth"]
        SINKS["frameSinks: [PeerID: FrameSink]"]
    end

    subgraph XPORT["Transport"]
        MP["MultipeerService<br/>one QUIC session, N peers"]
    end

    subgraph CAMS["Camera phones ×N"]
        CAM["SessionCoordinator (camera role)<br/>1:1, unchanged"]
    end

    VC -- "commands: capturePhoto, setFocusedPeer …<br/>(nonisolated → tell)" --> INBOX
    MP -- "transport events: frames, acks,<br/>connect/disconnect (nonisolated → tell)" --> INBOX
    INBOX --> LINKS
    LINKS -- "one coalesced main-hop:<br/>lane + rig snapshots" --> VM
    VM --> LANE --> VIEW
    LINKS -- "send(cmd, to: peer)" --> MP
    SINKS -- "per-lane preview frame" --> LANE
    MP <-- "QUIC" --> CAM
```

The load-bearing property: **both** UI commands and transport events enter the
actor the same way — a `nonisolated` method that calls `tell(_:)`, appending to
one `AsyncStream`. A single pump task (`for await msg in stream`) processes them
one at a time, in arrival order. There is no second door. See
[Design rules](#design-rules).

## The camera link — one source of truth per camera

`CameraLink` (a `final class`, actor-confined) is the only place a camera's
state is declared: status, capabilities, clock estimator, capture outcome,
recording flag, stream profile, collection progress. The UI is a projection of
it:

```
CameraLink (actor truth)
   │  snapshot  (one computed property)
   ▼
MulticamLaneInfo (Sendable value)
   │  one coalesced hop to main
   ▼
CameraLane (@Published)  →  SwiftUI tile
```

Mutations never publish by hand. After every pump message the controller
re-derives each UI snapshot (lanes, shutter state, rig settings, available
peers) from its state and publishes only the ones whose value changed — one
coalesced hop to main per message. A state change can never be "forgotten" on
the way to the screen, because publishing is a diff of derived state, not a
per-handler call. The rig-settings snapshot in particular is recomputed from
the live lane set every time, so the tray is always the intersection of the
cameras actually in the rig — a camera joining, dropping, or being refused
recomputes it on the same pump turn.

## Live preview — five hops, four domains

A preview frame crosses every isolation boundary exactly once, and lands on
exactly one tile:

```mermaid
flowchart LR
    A["didReceiveFrame<br/>nonisolated · transport thread"]
      -->|tell| B["inbox pump<br/>actor · FIFO"]
    B -->|"frameSinks[peerId]"| C["FrameStreamReceiver.receive<br/>decode queue · 4:2:0 out"]
    C -->|"onFrame → main"| D["FrameDisplayModel<br/>main · pushes to the lane's PreviewSurface layer"]
    D -->|"shown → ackFrame"| B
    B -->|"RequestFrame → source peer only"| F["credit-window ack (Seam B)"]
```

The credit goes back once the frame is on screen (or was dropped as
undecodable), so the camera's window paces it to the director's real decode +
display rate. The frame itself bypasses SwiftUI state: the decoder's 4:2:0
pixel buffer goes straight to an `AVSampleBufferDisplayLayer`, and SwiftUI
observes only the frame's pixel size.

Two things make this robust:

- **Rendering isolation.** Each lane owns its own `FrameStreamReceiver` and
  `FrameDisplayModel`, so a frame from camera B lands on camera B's surface
  and nowhere else — never camera A, never the chrome.
- **Sink routing, not display calls.** The actor routes frames through a
  per-lane `@Sendable` closure (`MulticamFrameSink`) registered when the lane is
  created. The actor never calls into a `UIViewController`; it calls a Sendable
  sink that hops to its own decode queue.

## Synced capture — the clock trick

The director never says "everyone shoot now" (that skews by 10–40 ms as the
command arrives at each camera at a different time). It measures each camera's
clock offset and schedules a shutter instant expressed in *that camera's* clock.

```mermaid
sequenceDiagram
    participant UI as Director UI
    participant MC as MulticamController (actor)
    participant A as Camera A
    participant B as Camera B

    Note over MC,B: every ~30s per lane<br/>ClockSyncPing(t0) → Pong(echo, camClock)<br/>→ offset ±2–5 ms (min-RTT of 5)

    UI->>MC: capturePhoto()  [tell → inbox]
    MC->>MC: fireAt = now + 150 ms · captureId
    MC->>A: ScheduledCapture(fireAt + offsetA, captureId)
    MC->>B: ScheduledCapture(fireAt + offsetB, captureId)
    A-->>MC: ScheduledCaptureAck(captureId)
    B-->>MC: ScheduledCaptureAck(captureId)
    Note over MC: state = capturingPhoto(acksRemaining)<br/>per-lane 3 s timeout → lane .failed, capture proceeds
    Note over A,B: each fires at that instant on its OWN clock<br/>→ sub-frame skew at 30 fps
    A-->>MC: TakePicResp(stamped photo)
    B-->>MC: TakePicResp(stamped photo)
    MC->>MC: save under the shot's file name to Photos · lane .collected
    MC-->>UI: lane snapshots (badges)
```

Video start and stop ride the same mechanism
(`ScheduledStartRecording` / `ScheduledStopRecording`), so every clip shares a
start and stop anchor and the lengths match. Photos come back inline in
`TakePicResp`; video clips transfer as resources afterward (see
[Known debts](#known-debts)).

### File names

Every file from a rig shot is named by the director:

`RS_<Name>-<Tag>_<YYYYMMDD>-<HHMMSS>_<Id>`, for example
`RS_Guitar-7f3a_20261125-214103_b4cf.mov`.

| Part | What it is |
|---|---|
| `RS_` | Marks the file as shot with Remote Shutter. |
| `Guitar-7f3a` | The camera: its name, then four characters from its key. |
| `20261125-214103` | When the shot fired, on the director's clock. |
| `b4cf` | The start of the shot's id. Tells apart two shots in one second. |

Sorting a folder by name groups each angle and puts its shots in shooting
order. The date and time is what the files of one shot share across cameras.

`CaptureFileName.make` is the only place a name is built, and it is a
function of its arguments: the camera (name and key) and the shot (instant
and id). The director keeps nothing about names. It works one out per camera
when the shot fires and sends it with the command; the camera checks it is a
plain file name and writes it. A still comes back with its name
(`media_file_name`) and a clip comes back as a resource of that name, so the
director's copy is saved under what the camera sent.

The tag is the end of the camera's key hash. It tells two cameras with the
same name apart, and since the key does not change from one rig to the next,
neither does the tag.

The same instant also travels as a number (`capture_fired_at_unix_ms`) and is
stamped inside each file: the `com.remoteshutter.firedAtUnixMs` QuickTime key
for a clip, the EXIF `UserComment` JSON for a photo. It is identical on every
camera in a shot, so the angles can be matched after a file is renamed.

### Broadcast is locked-target; recording is all-or-nothing

Two rules keep a rig shot deterministic:

- **The target set is locked when the shot is armed.** The shutter tap
  computes the ready lanes once; the countdown ticks and the scheduled
  command go to exactly that set — the cameras that count down are the
  cameras that shoot. Nothing arms on an empty set; a target dropping
  mid-countdown shrinks the set, and an emptied set cancels the countdown.
- **A recording take exists only if every target commits.** The director
  holds `.startingRecording` (shutter shows in-flight, not REC) while start
  acks collect; REC — and the classic recording timer, counting from the
  shared fire instant — appear only when the last target has acked. One
  refusal, silence past the 3 s deadline, or a target dropping voids the
  whole take.

```mermaid
sequenceDiagram
    participant UI as Director shutter
    participant MC as MulticamController
    participant A as Camera A
    participant B as Camera B

    UI->>MC: record tap
    Note over MC: lock targets = ready lanes
    MC->>A: ScheduledStartRecording fireAt+offsetA, id
    MC->>B: ScheduledStartRecording fireAt+offsetB, id
    Note over MC: .startingRecording, shutter in-flight<br/>3 s ack timeout

    alt every target acks success
        A-->>MC: Ack ok
        B-->>MC: Ack ok
        Note over MC: .recording, recordingStartTime = fireAt
        MC-->>UI: REC + RecordingTimer
        Note over A,B: both fire at the shared instant
    else B nacks, or silent, or disconnects
        A-->>MC: Ack ok
        B-->>MC: nack, or nothing
        MC->>A: ScheduledStopRecording id
        MC->>B: ScheduledStopRecording id
        Note over MC: stop to EVERY target, covers an<br/>ok-ack still in flight
        Note over MC: B badged failed, .monitoring<br/>shutter back to idle
        Note over A: short clip finalizes, auto-collects
    end
```

Photos keep per-lane settling (`.capturingPhoto` until every ack or the
timeout; a fired photo can't be untaken, so the badges name the failures
instead of voiding the shot). Stop with zero rolling lanes resets to
`.monitoring` rather than wedging. Stale acks are dropped by capture id.
A camera the director knows is gone is never waited on: a dead rolling
lane settles at stop time (the stop is still sent, so its clip ends on
reconnect), and a lane dying inside any ack window settles on the spot
instead of running out the timeout.

## Resilient camera — a drop mid-recording

The one behavior a camera changes in a director session: if the director drops
while recording, the camera keeps rolling instead of stopping. It is gated on an
explicit `CameraDriver` state (`.solo` vs `.director`), latched when the first
scheduled multicam command arrives and cleared only when the session truly ends
— so a single-camera session is byte-identical.

```mermaid
sequenceDiagram
    participant MC as MulticamController
    participant A as Camera A (recording)
    participant B as Camera B (recording)

    Note over A,B: cameraDriver = .director (latched at scheduled start)
    Note over MC: director drops B's link
    MC->>MC: link[B].status = .reconnecting<br/>armReconnect(B) · other lanes untouched
    Note over B: DisconnectPeer while .director →<br/>KEEP recording, enter reconnect (do NOT stop)
    MC->>B: browser re-finds B → re-invite (only reconnecting lanes)
    B-->>MC: reconnected · lane .linked
    Note over B: clip saved when the scheduled stop fires,<br/>or when the user stops on-device
```

## Design rules

These are the invariants worth preserving through future changes.

- **Single-entry inbox = arrival-order invariant.** Every input — UI command or
  transport event — becomes a message through `tell`. Because there is one
  queue, the actor always sees the world in the order things happened: a shutter
  tap that arrives after a disconnect is processed after it, so it can never fan
  a capture out to a camera the actor already knows is gone. (Contrast: direct
  `await` command methods would interleave with queued events at every `await`.)
- **Commands are requests; results are state.** A command returns nothing and
  cannot fail loudly — it enqueues. Outcomes (captured / failed / reconnecting /
  transferring) arrive later as published `CameraLink` state and render as tile
  badges. The UI is a pure function of that state, not of any command's return.
- **Every control command is answered, and nothing is guessed from a tap.**
  Zoom, lens, flash, torch, flip, device select, quality, aspect and standby
  all leave through one gate (`sendControl`) and are answered by one message,
  the camera's full state tagged with the command it answers. The lane counts
  each send as in flight until that reply, a failed send, or the 10 s deadline
  (`MCControlTimeout`), and the focused chrome disables the control meanwhile.
  Torch, flash and zoom glyphs read the camera's report. A refusal is shown as
  a transient error naming the camera. Rig settings (standby, aspect) are
  re-applied from what a camera *reports*, so a confirming reply never
  re-triggers the command. While the rig is in standby the director imposes
  it; with standby off each camera's own preview toggle is its own business.
  The rig's standby is remembered across sessions (`RigStandbyPreference`,
  like the timer), so a rig left in standby opens in standby and puts every
  joining camera there. See `Docs/control-plane.md`.
- **Exposure is per camera and off by default.** The EXPOSURE tray tile
  (remembered) shows a readout strip and rulers for the focused camera only,
  and only when that camera reports an exposure block. See
  `Docs/pro-controls.md`.
- **Framing belongs to a camera; the shot belongs to the rig.** Per-camera
  controls (zoom, focus, flash, torch, lens, camera flip) address the *focused*
  camera only. Rig controls (shutter, record, timer, quality/HDR) fan out to
  all. Nothing per-camera ever broadcasts. The viewfinder gestures (tap to
  focus, double-tap flip, pinch zoom) live in the shared
  `ViewfinderGestureLayer` — the same component the camera screen uses — with the
  director supplying focused-camera routing through its callbacks.
- **Rendering isolation per lane.** One decoder and one published image per
  camera; a frame from one camera can only touch its own tile.
- **Additive, gated wire.** Every multicam action (`ClockSyncPing`,
  `ScheduledCapture`, `ScheduledStartRecording`, `ScheduledStopRecording`,
  `SetStreamProfile`, `RequestVideoResend`) is an appended FlatBuffers action
  gated on the `supports_multicam` capability, so old peers pair normally and
  never receive a message they would misread.

## Known debts

Honest list of what is deliberately first-draft, for whoever picks this up next.

- **Fixed-delay transfer stagger.** Auto-collect delays each camera's clip send
  by `(cameraIndex − 1) × staggerSeconds` so N×4K clips don't hit the link at
  once (`SessionCoordinator.handleSendVideoResource`). It is open-loop: if one
  transfer runs long, the next can still overlap. The real fix is
  director-coordinated turn-taking (the director grants "your turn" per lane).
  Worth doing once real-world 4-camera 4K load is observed post-release.
- **`RequestVideoResend` shape.** Retry re-sends `lastMulticamClipURL`, which
  holds only the *last* clip; it reuses `capture_id` loosely and depends on the
  file still existing. Fine for one-clip-at-a-time retry; it would need a real
  per-capture store to retry an older clip.
## Shared pieces

The director is the only remote screen, so there is no parallel implementation to
keep in step with. What it composes from shared files:

- View atoms in `MonitorView.swift`: `GlassCircleButton`, `ControlCluster`,
  `ShutterButton`, `MonitorTrayTile`, `LiveFrameView` (with
  `AspectRatioCropOverlay`), `CameraSwitchControlView`, `CaptureModeSelector`,
  `TrayPanelShell`; plus `ZoomPill` and the layout enums in `MonitorChrome.swift`
  (`MonitorChromeLayout`, `MonitorLinkState`, `MonitorActivity`).
- **The rig tray is a real sheet on iOS 16 and later.** `RigTrayPresentation`
  decides: a system sheet where `presentationDetents` exists and a sheet is
  the right shape, so the grab handle, the rubber-banding and the drag that
  dismisses it are the system's; the in-screen overlay on Mac Catalyst, where
  a sheet would be a modal card and a pointer dismisses by clicking the
  viewfinder. `TrayPanelShell` draws its own glass only as an overlay, and
  draws no handle there: nothing in an overlay can be dragged, and a handle
  that does not drag is a promise the panel cannot keep. The sheet's detent is
  measured from the tray, so adding a tile cannot leave it the wrong height.
- `ZoomScaleSeed` — the zoom clamp (the single home of the 5×-wide
  `maxDisplayZoom`) and the capabilities→zoom derivation every `CameraLink`
  snapshot reads.
- `FocusedCameraControlState` — the flip/torch/flash enablement rules, consumed
  by `MulticamViewModel`.
- `PeerSessionCore` — the mechanics both actors share: `RemoteCmd.OnFrame(forwarding:from:)`,
  `PeerAppCompatibility.isCompatible` (the version gate), and
  `PeerReconnect.scheduleTick`. What stays local to each actor is role, not
  duplication: the camera answers clock pings and runs a frame sender; the
  director measures pongs and routes by peer.
