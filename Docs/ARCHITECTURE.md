# Remote Shutter — Architecture

Two Apple devices, one photo shoot: one phone is the **camera**, the other is the
**remote** (the director, which drives one camera or a whole rig). They find each other over peer-to-peer Wi-Fi/Bluetooth
(MultipeerConnectivity), the remote sees a live preview, and every camera control —
shutter, video, zoom, lens, flash, torch, quality — works from across the room.
An Apple Watch can also drive the camera directly (no second phone needed).

## The big picture

```mermaid
flowchart TB
    classDef actor fill:#7c3aed,color:#fff,stroke:#4c1d95,stroke-width:3px
    classDef swiftui fill:#0ea5e9,color:#fff,stroke:#075985
    classDef viewmodel fill:#a5f3fc,color:#0e7490,stroke:#0e7490
    classDef worker fill:#fbbf24,color:#78350f,stroke:#b45309
    classDef plain fill:#e5e7eb,color:#111827,stroke:#6b7280
    classDef transport fill:#4ade80,color:#14532d,stroke:#166534

    subgraph Remote["📱 REMOTE (director)"]
        MView["MulticamView"]:::swiftui
        MVM["MulticamViewModel"]:::viewmodel
        MC{{"MulticamController"}}:::actor
        MPS1["MultipeerService"]:::transport

        MView -. "taps → controller API (tell)" .-> MC
        MC -- "lane / shutter / rig snapshots (main)" --> MVM
        MVM -- "@Published" --> MView
        MC --- MPS1
    end

    subgraph Camera["📱 CAMERA"]
        SC2{{"SessionCoordinator"}}:::actor
        RIG["CameraRig"]:::plain
        ENG["CaptureEngine<br/><i>sessionQueue</i>"]:::worker
        PIPE["RecordingPipeline<br/><i>dataOutputQueue</i>"]:::worker
        STR["FrameStreamingCoordinator<br/><i>dataOutputQueue → previewQueue</i>"]:::worker
        FSND["FrameSender<br/><i>own queue</i>"]:::worker
        CVM["CameraViewModel"]:::viewmodel
        CSV["CameraScreenView"]:::swiftui
        MPS2["MultipeerService"]:::transport

        SC2 -- "await ctrl.toggleFlash()…" --> RIG
        RIG -- "config / stills" --> ENG
        RIG -- "start/stop recording" --> PIPE
        ENG -- "sample buffers" --> STR
        STR -- "frames while recording" --> PIPE
        STR -- "preview frames" --> FSND
        PIPE -. "acks/responses (tell)" .-> SC2
        RIG -- "@Published state" --> CVM
        CVM -- "renders" --> CSV
        SC2 --- MPS2
        FSND -- "paced frames" --> MPS2
    end

    MPS1 <== "commands + responses · FlatBuffers, reliable" ==> MPS2
    MPS2 == "preview frames · HEIC/JPEG, unreliable" ==> MPS1

    linkStyle 16,17 stroke:#16a34a,stroke-width:3px
    linkStyle 0,11 stroke:#7c3aed,stroke-dasharray:5
```

| Legend | Meaning |
|:---:|---|
| 🟪 **purple hexagon** | Swift `actor` — serialized by the compiler |
| 🟨 **amber box** | Queue-confined worker (owns the serial queue named in the box) |
| 🟦 **blue box** | SwiftUI view |
| 🩵 **cyan box** | View model (`ObservableObject`, main thread) |
| 🟩 **green box** | Transport |
| ⬜ **gray box** | Plain class |
| ━━ **thick green line** | MultipeerConnectivity radio (FlatBuffers) |
| ┄┄ **dashed purple line** | Message into an actor's FIFO inbox (`tell`) |
| ── **thin line** | Direct method call |

UIKit shells (thin view controllers hosting each SwiftUI view) are omitted for
clarity. Every box owns its state and is driven from exactly one place; the
whole suite runs clean under Thread Sanitizer.

## What happens when you tap the shutter

```mermaid
sequenceDiagram
    actor U as You
    participant MV as MulticamView<br/>(SwiftUI)
    participant MC as MulticamController<br/>(remote · actor)
    participant W as MultipeerConnectivity<br/>(FlatBuffers)
    participant SCC as SessionCoordinator<br/>(camera · actor)
    participant RIG as CameraRig
    participant ENG as CaptureEngine<br/>(AVFoundation)

    U->>MV: tap shutter
    MV->>MC: capturePhoto() (tell)
    Note over MC: state → capturingPhoto<br/>ack timeout armed
    MC->>W: RemoteCmd.ScheduledCapture (reliable)<br/>fire time in the camera's clock
    W->>SCC: didReceiveMessage → tell
    SCC->>W: ScheduledCaptureAck (reliable)
    W->>MC: tell — lane acked
    Note over SCC: sleeps until the fire time
    SCC->>RIG: takePicture()
    Note over SCC: state → cameraTakingPic<br/>alert "Taking picture"<br/>10s timeout armed
    RIG->>ENG: capturePhoto (sessionQueue → main)
    ENG-->>RIG: onPicture(bytes) — cropped to aspect
    RIG->>SCC: UICmd.OnPicture (tell)
    Note over SCC: stamp sync metadata<br/>save to camera roll (Photos)<br/>dismiss alert
    SCC->>W: TakePicAck (reliable)
    SCC->>W: TakePicResp + photo bytes (reliable)
    Note over SCC: state → camera<br/>re-binds FrameSender
    W->>MC: tell
    Note over MC: save to camera roll (Photos)<br/>lane → collected · state → monitoring
    MC->>MV: lane snapshot (main thread)
```

Every capture command follows this shape: a tap becomes a controller message, a
`RemoteCmd` crosses the wire, both sides transition, and a response (or a
timeout) pops the transient state. With several cameras the director fans the
same message out to every lane and settles when the last one answers. Control
commands (zoom, torch, quality, …) never transition anything: the camera answers
each one with its full state (`CameraCapabilitiesResp`, `inReplyTo` = the
command), and the director's lane counts the send as in flight until that reply
or a deadline — `Docs/control-plane.md`.

## The three load-bearing pieces

**`SessionCoordinator`** — a Swift `actor` holding the session state machine as an
enum (scanning/connected, the camera family, the watch family). Messages enter a
FIFO inbox and are processed one at a time; adding an event the compiler can't
match against every state is a build error. It runs discovery on both devices and
the whole camera role; on the remote it hands the connected transport to
**`MulticamController`**, a sibling actor with the same inbox shape that keeps one
`CameraLink` lane per camera, runs the capability handshake and clock sync, fans
captures out as synced `ScheduledCapture`s, and publishes lane/shutter/rig
snapshots to the director screen.

**The capture stack** — `CameraRig` bundles three non-UI workers around
`AVCaptureSession`: `CaptureEngine` (configuration + stills, confined to its
`sessionQueue`), `RecordingPipeline` (asset writer + recording state, confined to
the single `dataOutputQueue` that delivers both video and audio frames), and
`FrameStreamingCoordinator` (the capture delegate: while recording it appends the
original frame to the pipeline on the data queue, then hands the same frame by
reference to its `PreviewLane`, a separate queue where every preview encoder
runs and which skips a frame rather than queue one, so the preview can never
make the capture queue late). The `HEVCFrameEncoder` is pipelined for the same
reason: it shares the hardware encoder with the movie writer and never waits on
it. Queue confinement + a one-way hop rule; the only shared values are a handful
of `Locked<T>` boxes on the per-frame hot path. The session's
configuration follows the rig's `currentCameraMode`: photo mode runs the
full-sensor `.photo` preset (stills at the active format's `maxPhotoDimensions`,
`.quality` prioritization, preview-sized buffers to the streamer), video mode runs
the selected video format; an aspect ratio other than the sensor's own is a
metadata-preserving ImageIO crop of the full capture.

**The wire** — `MultipeerService` wraps MultipeerConnectivity; every message is a
FlatBuffers table (`FlatBufferSchemas.fbs`). Control messages ship reliable,
preview frames unreliable with credit-window back-pressure (the camera only sends
when the remote has acked), and finished videos transfer as resources with
progress reporting — disk-to-disk, in chunks; the receiver moves the landed
temp file into Photos (`VideoLibraryImport`), so a clip never passes through
memory on either device. `StopRecordingVideoResp` is the stop protocol's
terminal "the take is over" message and carries only success/error.

One connection can carry more than one camera. A phone shooting with its back
and front cameras at once is two lanes on its connection, and `LaneMux`
(LaneTransport.swift), wrapped around the transport on both roles, gives each
lane a peer id of its own. Everything above the transport sees two cameras.
See "Both cameras of one phone" in `Docs/multicam.md`.

## The screens

Every screen is SwiftUI hosted by a thin `UIViewController` shell (navigation,
permissions, lifecycle only): Welcome → Role picker → Device scanner → then
`MulticamView` or `CameraScreenView`. View models are `@MainActor`-fed
`ObservableObject`s; the camera preview is an `AVCaptureVideoPreviewLayer` backing
a `UIViewRepresentable`.

## Watch mode

The same `SessionCoordinator` runs the watch states with **no transport at all**:
the Watch sends commands over `WCSession`, and instead of responses the phone
pushes a full **state snapshot** after every change (readiness, mode, zoom, lenses,
countdown, events). Snapshots-not-events means a Watch that misses a message is
corrected by the next push.

## macOS (Mac Catalyst)

The same app target builds for Mac Catalyst (`platform=macOS,variant=Mac
Catalyst`); a Mac is a first-class peer in either role. What differs from iOS:

- **Camera identity is a device list, not front/back.** Macs expose N cameras
  (built-in, Continuity, USB) identified by `uniqueID`
  (`CameraDeviceDescriptor`); external cameras report `.unspecified` position.
  Capabilities advertise the list (`camera_devices` on the wire) and
  `SelectCameraDevice` switches by ID — a monitor may only send it to peers
  that advertised the list, because old decoders read unknown command actions
  as TakePicture. The flip button on a Mac camera cycles through devices.
- **Pickers.** The camera screen shows a local device-picker menu
  (`FeatureFlags.ENABLE_LOCAL_CAMERA_PICKER`, Catalyst-only); the monitor's
  flip button grows a long-press device menu when the peer advertised devices.
- **No WatchConnectivity.** `WatchSessionManager` compiles as a stub on
  Catalyst (`watchPaired` stays false), so the Watch role never surfaces and
  the coordinator's watch states never fire.
- **Fixed orientation.** Macs don't rotate: `getOrientation()` reports
  `.landscapeRight`, window resizes are not treated as rotations, and streamed
  frames stay landscape-native.
- **Shims.** Display sleep is held off via a `ProcessInfo` activity, and
  settings deep links open System Settings privacy panes.

### Capture invariants (hard-won on real Mac hardware)

- **Frames are always sent `.unreliable`** — a live viewfinder drops stale
  frames, it never queues them. MC's datagram channel negotiates for ~10s
  after "Connected" and drops sends until ready, so `peerDidConnect` warms it
  with one unreliable no-op `RequestFrame` (a stray one is a harmless credit
  ack) — negotiation overlaps role selection.
- **Frame durations come from the chosen `AVFrameRateRange`'s own CMTimes,**
  never `CMTimeMake(1, fps)`: a UVC camera's "60 fps" is really 60.00024,
  and integer durations throw on DAL hardware and silently wedge software
  cameras (`CaptureEngine.resolveFrameRate` + duration clamp).
- **A session that starts on a never-delivering source wedges** (running,
  valid graph, zero buffers) and an input swap alone does not revive it —
  the rig's first-frame watchdog falls back to a healthy device and bounces
  the session (`CaptureEngine.restartSession`). Runtime errors and ended
  interruptions resume via the same AVCam-style restart path.
- The rig-level hardware integration suite is a local/manual gate (CI
  runners have no cameras; the tests skip themselves):
  `xcodebuild test -workspace RemoteShutter.xcworkspace -scheme RemoteCam
  -destination 'platform=macOS,variant=Mac Catalyst'
  -only-testing:RemoteShutterTests/CaptureIntegrationTests`

## Testing in one line each

- **`LoopbackSessionTests`** — two real coordinators wired through an in-process
  transport with real FlatBuffers encode/decode: full two-device flows in CI.
- **Snapshot tests** — both screens rendered to PNGs and pixel-checked.
- **`RecordingPipelineTests`** — synthetic sample buffers through the real frame
  path (including the exactly-one-start-ack guarantee).
- **Thread Sanitizer** — the full suite runs under TSan with zero warnings.

---

*History: how the app got here from a 2015 Objective-C/Theater-actor codebase is
recorded in [MODERNIZATION.md](MODERNIZATION.md) (concurrency) and
[UI_MODERNIZATION.md](UI_MODERNIZATION.md) (UI), kept as worklogs.*
