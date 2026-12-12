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

    Note over MC,B: every 2 s per lane<br/>ClockSyncPing(t0) → Pong(echo, camClock)<br/>→ offset, from the fastest of the last 20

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

Video start and stop use the same commands
(`ScheduledStartRecording` / `ScheduledStopRecording`), but a recording does
not wait for the instant: it starts and stops the moment the command arrives.
Photos come back inline in `TakePicResp`; video clips transfer as resources
afterward (see [Known debts](#known-debts)).

### Clip sync: the director is the base clock

Cameras do not start a recording together, and they do not need to. A phone
takes anywhere from a fifth of a second to most of a second to write its first
frame. What lines the clips up is knowing when each frame was taken, on one
clock, and that clock is the director's.

The example I give people is a race timed by one stopwatch. Nobody asks the
runners to cross the line together. One person holds the watch and writes down
when each of them crosses.

1. **The director measures every camera's clock.** `ClockSyncPing` carries the
   director's clock, the pong carries the camera's. Half the round trip is the
   most the answer can be wrong by, so `ClockOffsetEstimator` keeps the last
   20 exchanges and trusts the fastest one.
2. **Every scheduled command carries that measurement.** It names one instant
   twice, on the director's clock (`capture_anchor_ms`) and on the camera's
   (`capture_fire_at_camera_clock_ms`). The difference is the offset
   (`ClockedCommand.clockOffsetMillis`), fresh with each command, so a camera
   keeps no clock state.
3. **The recorder pins frames to the director's clock.** Each frame already
   has a timestamp on the phone's own clock. `RecordingPipeline` converts the
   first frame's with the start command's offset, and the last frame's with
   the stop command's, and writes both into the clip as sync points.
4. **A player reads the points back.** `ClipSyncTrack.timeline(of:)` returns a
   `ClipTimeline`, which answers "how far into this clip was the director's
   clock at T". Ask every clip of a take the same T and they show one instant.

The last frame is pinned as well as the first because phone clocks drift about
a millisecond a minute against each other. Over a three-hour take that is more
than ten frames. The timeline is a straight line between the two points, which
takes the drift out.[^sync-line]

The points live in a timed metadata track beside the video (`ClipSync.swift`),
one sample per point, keyed `com.remoteshutter.syncPointDirectorMs`. The
file's header cannot hold them: it is written before the first frame, and the
last point is only known when the take stops.

[^sync-line]: A straight line assumes the drift is steady for the whole take.
    A phone that heats up changes its rate a little as it goes, so the middle
    of a very long take can sit a few milliseconds off the line. More points
    during the take would fix that; the track already holds any number.

### File names

Every file from a rig shot is named by the director:

`RS_<Name>_<YYYYMMDD>-<HHMMSS>_<Nonce>`, for example
`RS_Guitar_20261125-214103_b4cf3ac2.mov`.

| Part | What it is |
|---|---|
| `RS_` | Marks the file as shot with Remote Shutter. |
| `Guitar` | The camera's name. |
| `20261125-214103` | When the shot fired, on the director's clock. |
| `b4cf3ac2` | A nonce, drawn fresh for every file. |

Sorting a folder by name groups each angle and puts its shots in shooting
order. The date and time is what the files of one shot share across cameras.
The nonce is what keeps two cameras with the same name from writing the same
file name.

`CaptureFileName.make` is the only place a name is built. The director keeps
nothing about names. It makes one per camera when the shot fires and sends it
with the command; the camera checks it is a plain file name and writes it. A
still comes back with its name (`media_file_name`) and a clip comes back as a
resource of that name, so the director's copy is saved under what the camera
sent.

The same instant also travels as a number (`capture_fired_at_unix_ms`) and is
stamped inside each file: the `com.remoteshutter.firedAtUnixMs` QuickTime key
for a clip, the EXIF `UserComment` JSON for a photo. It is identical on every
camera in a shot, so the angles can be matched after a file is renamed.

### Timecode: handing a take to an editor

A synced take also carries a standard timecode track (`ClipTimecodeWriter` in
ClipSync.swift): the time of day, on the director's wall clock, of the clip's
first frame, counted in frames. Every camera of the take counts from that one
clock, so "sync by timecode" in Final Cut, Premiere, Resolve or Avid lines
the angles up without listening to them. It is good to one frame and pins the
start only. The app's own player keeps going by the sync points, which are
good to a millisecond and cover drift.

## Library: watching the angles back

Photos is the only place footage lives. The app keeps no copy and no database.

Everything the app saves, on a camera or on the director, also goes into a
"Remote Shutter" album (`RemoteShutterAlbum`). An album is a list of pointers,
so nothing is stored twice. The album is the app's whole index: the Library
screen reads it and nothing else.

A shot is found by name. Every angle of a shot carries the same date and time
in its file name, so `ShotGrouping` sorts the album's files into shots with no
bookkeeping. Two files with the same full name are one angle: a camera and a
director signed into one iCloud account both keep it, and it is shown once.

Stills go by the same rule as clips. The stills of one press of the shutter
are a photo shot, and the clips of one recording are a video shot. The two are
never mixed, even when they share a second.

The screen is called Library in the app, and one item in it is a shot. It is a grid of squares, the way Photos shows an album
(`LibraryView`): one square per shot, showing its first angle, with a mark on a
video and a count where there is more than one angle. The filter menu in the
navigation bar is the one Photos has on an album: All Items, Photos, Videos
(`ShotFilter`).

A photo shot is arranged exactly like a video shot. The layout, the shape and
which angle sits where are one value, `ShotArrangement`, and one view draws
the arranged frame for both, `ShotCanvas` (ShotCanvas.swift). The caller only
supplies what an angle looks like: a player layer for a clip, an image for a
still. The navigation bar's layout and shape menu is shared too (`ArrangeBar`).

So a photo shot has the grid and the hero layout, the three shapes, and the
menu on each angle to swap it or make it the hero. An angle's menu has one
thing more for a still: Show alone, which shows it by itself at full size
until it is tapped. Share makes one picture of the stills as arranged
(`StitchFrames.picture`), laid out in a 4K frame and trimmed to the stills, keeps it in the album
as `RS_Shot_<stamp>.jpg` and opens the share sheet.

The director shows the newest shot as a small picture beside the shutter, the
way Camera does, with no label (`LastShotWatcher`). Photos says when the
library changed, so nothing is polled. Tapping it opens that shot with the
library behind it, so going back from the shot lands in the grid of every
other shot.

Nothing in the library is behind a purchase: opening it, the player, the
stitcher and sharing are for everyone.

The grid is in days, newest first, under a heading that says "Today",
"Yesterday" or the date and stays at the top while its day scrolls
(`ShotDays.days`). There is no search field: a text field would promise the
search Photos has, and the app only knows names and dates.

The filter menu has two groups: the kind of shot (All Items, Photos, Videos)
and how far back to go (All Time, Today, Last 7 Days, Last 30 Days,
`ShotPeriod`). On iOS 26 and later the navigation bar's subtitle says which
dates are on the page, "Dec 1 – 9, 2026" (`ShotDays.span`).

Playing a shot is the clip sync section above, run backwards. `ShotSchedule`
puts every angle on one timeline that starts at the first frame any camera
shot. Each angle has its own `AVPlayer`. On play, `ShotPlayerModel` gives them
all the same tick of the host clock to start on, each at the clip time its
sync points give for that instant, and at a rate a few millionths off 1 to
follow that camera's clock. An angle whose camera started late stays blank
until the shot reaches its first frame.

A clip without sync points still plays. It starts with the shot and runs at
its own pace, marked "Not synced".

The library opens from the role picker, from the director's tray and from the
thumbnail beside the director's shutter.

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


A first visit to the Library opens with one sheet saying what it is (`LibraryWelcomeView`);
the "?" on the grid brings it back. On the player a system tip (TipKit, iOS 17
and later) points at an angle once. With access to selected photos only, the
grid says so and offers the system's picker; albums need full access, so the
grid then reads every photo and video the app can see and saves skip the album.

## Stitching: one video from every angle

The player screen is also where a shot becomes one video to share. One system
menu in the navigation bar picks the layout (grid, or a hero with the other angles in
a strip) and the shape (wide, tall, square); tapping an angle opens a menu to
swap cameras, pick whose sound plays, or make it the hero. `StitchFrames`
(ShotStitch.swift) decides where each angle goes, and both the screen and
`ShotExporter` ask it, so the video matches what the screen shows. Angles keep
their own shape: nothing is cropped. The video is trimmed to the angles, so
it has no empty band along an edge. The shape starts on the one that leaves
the least of the frame empty.

The exporter lines the clips up from their sync points, at the shot's pace,
and writes the stretch every camera was rolling for. The video is saved to
Photos and the album as `RS_Take_<stamp>`, a name with no camera in it, so the
library does not read it as an angle.

Share opens a system sheet (`ShotShareController`) and renders nothing until
asked. It offers 720p, 1080p, 4K (when a clip is sharper than 1080p) and
Original, where the biggest angle in the frame keeps every pixel it was shot
with and none is enlarged. While the video is made the sheet shows the
exporter's own progress and a time left worked out from the render's pace so
far, the screen stays on, and the render can be cancelled, which leaves
nothing behind. A video already made with the same arrangement, sound and
quality is shared as it is. When the video is ready the system share sheet
opens.

## Both cameras of one phone

A phone can shoot with its back and front cameras at once. The director
turns it on with the DUAL tile in the rig tray, and the phone shows up as two
cameras in the grid: two previews, two stills per photo, two clips per take.

The example I give people is a two-line office phone. There is one cable in
the wall and two numbers on it. Whoever calls either number gets a person,
and nobody on the outside has to know the two people share a desk. The cable
is the connection, the numbers are lanes, and the switchboard is `LaneMux`.

Lane 0 is the phone itself. Lane 1 is its front camera. A lane gets a peer id
of its own, derived from the phone's, so everything that is keyed by peer
works on it with no changes: the director's `CameraLink`, the handshake, the
clock probe, the preview credits, the file names. `MulticamController` has no
idea two of its cameras are the same phone, and I want to keep it that way.

```swift
static func peer(_ device: MCPeerID, lane: UInt8) -> MCPeerID {
    guard lane != 0 else { return device }
    return MCPeerID(keyHash: device.keyHash + marker + [lane],
                    displayName: name(device.displayName, lane: lane))
}
```

`LaneMux` wraps the transport on both roles (it is composed where the
transport is made, in `SessionCoordinator.startScanning`). Going out, a
message for a lane's peer is sent to the phone with the lane written on the
envelope (`P2PMessage.lane`). Coming in, the lane is read back and the
message is handed over as if it came from the lane's peer. A file has no
envelope, so its lane rides in front of its name (`lane1~RS_...mov`) and is
stripped before anyone sees it. The rest is in `LaneTransport.swift`.

On the phone, the front camera is a second `SessionCoordinator` in the camera
role, talking through a `LaneEndpoint`. It announces itself with
`PeerBecameCamera` like any camera, and that announcement is what adds the
lane on the director. Turning the mode off, it says `EndSession` and the lane
is gone. If the connection drops, both lanes drop and both come back with it.

Capture is a separate small stack, `DualCameraSession`, beside the ordinary
`CaptureEngine`, which is suspended while both cameras run. Each camera is a
`DualCameraSource` with its own recorder and preview encoder (the same
`RecordingPipeline` and `FrameStreamingCoordinator` the single camera uses,
through the `CaptureSource` protocol). They share one microphone, so both
clips carry the same sound.

Yes, the mode has edges, and they are deliberate. Both cameras run at 1080p30
on the wide lens. There is no exposure, Portrait, lens switch or flip while
it is on, and each camera says so by not reporting those blocks, so the
director never offers them. A phone in this mode counts as two cameras
against the tier cap, and the DUAL tile checks that before it asks.

The file names follow from the lane's name. The front camera of "Kitchen" is
"Kitchen Front", so a take leaves `RS_Kitchen_...` and `RS_Kitchen-Front_...`
in the library, and the library groups them into one shot like any two
cameras.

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
