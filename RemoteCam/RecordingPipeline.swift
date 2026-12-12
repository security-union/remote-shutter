//
//  RecordingPipeline.swift
//  RemoteShutter
//
//  Copyright © 2026 Security Union LLC. All rights reserved.
//

import Atomics
import Foundation
import AVFoundation
import Photos
import CoreImage

/// Single-point storage policy for recording video. Pure, pinned by unit
/// tests — the one place a free-space number becomes a go/no-go decision.
enum RecordingStoragePolicy {
    /// Minimum available capacity to start a video recording.
    static let minimumFreeBytesToStart: Int64 = 100_000_000

    /// `freeBytes` is `volumeAvailableCapacityForImportantUsage` — the space
    /// the system will actually grant a user-initiated write (raw free blocks
    /// plus purgeable space it reclaims on demand), which is also the number
    /// Settings shows the user. nil = the capacity could not be read; that
    /// never blocks the user (fail open — the writer-death funnel is the
    /// backstop if the disk really is full).
    static func canStart(freeBytes: Int64?) -> Bool {
        guard let freeBytes else { return true }
        return freeBytes >= minimumFreeBytesToStart
    }
}

/// What the recorder and the preview streamer need from the camera that feeds
/// them: its outputs, the queue they deliver on, and a few facts about the
/// frames. `CaptureEngine` is one; each camera of a phone shooting with both
/// is another (`DualCameraSession.swift`), which is what lets both cameras
/// record and stream through the same code as one.
protocol CaptureSource: AnyObject {
    /// Delivers the recording video and the audio, and does nothing else heavy.
    var dataOutputQueue: DispatchQueue { get }
    var videoDataOutput: AVCaptureVideoDataOutput { get }
    var audioDataOutput: AVCaptureAudioDataOutput { get }
    /// The small output the live preview reads when attached.
    var previewDataOutput: AVCaptureVideoDataOutput { get }
    var isPreviewOutputAttached: Bool { get }
    var currentPositionShared: ManagedAtomic<AVCaptureDevice.Position> { get }
    var liveDepth: LiveDepth { get }
    var portraitAperture: Float { get }
    /// The clock the capture session stamps its frames on.
    var frameClock: CMClock? { get }
    /// Adds the microphone for a take. Called on `dataOutputQueue`.
    func configureAudioForRecording(delegate: AVCaptureAudioDataOutputSampleBufferDelegate) -> Bool
    func currentAspectRatioValue() -> AspectRatio
}

extension CaptureEngine: CaptureSource {
    var frameClock: CMClock? {
        if #available(iOS 15.4, macCatalyst 15.4, *) { return captureSession.synchronizationClock }
        return captureSession.masterClock
    }
}

/**
 Owns the video-recording path: the asset writer, its inputs, the recording
 state machine, per-frame writing/cropping, and saving/sending the finished
 movie. Non-UI — the frame streaming coordinator feeds it sample buffers, and
 the rig/shell reach back in through the closure seams below.

 Threading: ALL recording state lives on the engine's `dataOutputQueue` — the
 same serial queue that delivers both video and audio sample buffers, so
 `processFrame` is naturally serialized. Record start syncs once into the
 engine's `sessionQueue` for the audio-input configuration (one-way; the
 session queue never syncs back). The only cross-queue reads are through
 `recordingStartedAt`/`isRecording`, one atomic bit pattern (0 = not recording).
 */
class RecordingPipeline {

    /// The capture session, outputs, queues and configuration live on the
    /// camera that feeds this pipeline: the engine, or one camera of a
    /// phone shooting with both.
    private let engine: CaptureSource
    /// Where the take is written. One file per pipeline, so two pipelines
    /// recording at once (both cameras) never share it.
    private let movieURL: URL

    private var dataQueue: DispatchQueue { engine.dataOutputQueue }

    // MARK: - UI/actor seams

    /// Relays actor messages (`StartRecordingVideoAck`, `StopRecordingVideoResp`,
    /// `SendVideoResource`) — the pipeline never touches the actor system directly.
    var sendMessage: ((Message) -> Void)?
    /// Recording actually began (first frames written). Main thread. The ack to the
    /// monitor is sent through `sendMessage` right after this fires.
    var onRecordingStarted: ((Date) -> Void)?
    /// Recording is stopping — clear the timer display. Main thread.
    var onRecordingStopped: (() -> Void)?
    /// Chrome update: `idle == true` → idle mode, else video-recording mode. Main thread.
    var onModeChanged: ((_ idle: Bool) -> Void)?
    /// Unrecoverable start failure ("Unable to start recording"). Fires on the
    /// data queue — hop to main before touching UIKit.
    var onError: ((String) -> Void)?
    /// Photos-library access denied while saving the finished movie. Main thread.
    var onPhotosAccessDenied: (() -> Void)?

    // MARK: - Recording state (dataQueue-confined)

    /// The recording's real start instant — non-nil exactly while the writer
    /// is accepting frames, and the ONLY stored recording truth. Everything
    /// else derives from it: `isRecording`, the wire's
    /// `recording_start_unix_ms` (nil ⇔ 0), the cross-queue readers
    /// (`shouldAutorotate` on main, `setVideoQuality`'s guard on the actor
    /// mailbox, watch snapshots), and both timers. Lock-backed so those
    /// readers never touch the data queue.
    private let recordingStartBits = ManagedAtomic<UInt64>(0)
    var isRecording: Bool { recordingStartBits.load(ordering: .acquiring) != 0 }
    var recordingStartedAt: Date? {
        let bits = recordingStartBits.load(ordering: .acquiring)
        return bits == 0 ? nil : Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits))
    }

    private(set) var recordingWillBeStarted: Bool = false
    private(set) var recordingWillBeStopped: Bool = false
    private var readyToRecordVideo: Bool = false
    private var readyToRecordAudio: Bool = false
    /// Ties each arming watchdog to its own start, so a stale timer can never
    /// fail a later take. dataQueue-confined.
    private var armingGeneration = 0
    private static let armingTimeout: TimeInterval = 5
    /// Fragmented writing keeps finalize cheap — a healthy one is sub-second;
    /// ten covers a struggling disk without stalling the user forever.
    /// Instance-var so tests can shrink the watchdog window.
    var finalizeTimeout: TimeInterval = 10

    /// Finalize seam: production calls the writer's own `finishWriting`;
    /// tests swap in a closure that never calls back to reproduce the
    /// suspended-finalize shape (the process slept mid-finalize and the
    /// completion was lost with it) deterministically.
    lazy var finalizeWriter: (AVAssetWriter, @escaping () -> Void) -> Void = { writer, done in
        writer.finishWriting(completionHandler: done)
    }

    private var assetWriter: AVAssetWriter?
    private(set) var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private(set) var cachedVideoCropRect: CGRect? // Computed once at recording start, reused per frame

    /// Aspect ratio snapshotted from the engine when recording starts — the
    /// writer geometry must not chase a mid-recording aspect change.
    var recordingAspectRatio: AspectRatio = .sixteenNine

    /// Set for a synced multicam recording only: embeds the shot's alignment
    /// fields as QuickTime metadata in the .mov and names the saved clip
    /// with the director's file name. Nil for ordinary single-camera recording,
    /// which writes and saves exactly as before. Consumed (cleared) when the
    /// clip is saved.
    var pendingSyncMetadata: CaptureSyncMetadata?

    /// Synced take only: where the take's sync points are written, and the
    /// last video frame that went into the file. Data queue only.
    private var syncWriter: ClipSyncWriter?
    private var timecodeWriter: ClipTimecodeWriter?
    private var lastVideoFrameTime: CMTime = .invalid

    private let videoCropContext = CIContext(options: [.useSoftwareRenderer: false])

    private var videoInput: AVAssetWriterInput!
    private var audioInput: AVAssetWriterInput!

    init(engine: CaptureSource, movieURL: URL = movieUrl()) {
        self.engine = engine
        self.movieURL = movieURL
    }

    /// Seam for the audio-configuration leg. Tests pin it (simulators differ
    /// on whether an audio capture device exists); production configures the
    /// engine's audio input on its session queue.
    lazy var configureAudio: (AVCaptureAudioDataOutputSampleBufferDelegate) -> Bool = { [weak self] delegate in
        self?.engine.configureAudioForRecording(delegate: delegate) ?? false
    }

    /// Seam for the storage gate (tests pin the refusal deterministically);
    /// production reads the recording volume's important-usage capacity.
    lazy var freeSpaceForRecording: () -> Int64? = { [movieURL = self.movieURL] in
        RecordingPipeline.availableCapacity(at: movieURL)
    }

    // MARK: - Start / stop

    /// Configures the audio leg (on the engine's session queue) and starts
    /// recording. The caller's coordinator remains the audio delegate.
    func startRecording(audioSampleBufferDelegate: AVCaptureAudioDataOutputSampleBufferDelegate) {
        // Timestamped BEFORE the enqueue, so the console separates "enqueued
        // late" from "enqueued promptly but the queue was blocked" — the
        // begin tap below closes the bracket.
        SessionDebug.pipelinePhase("start: enqueuing to data queue")
        dataQueue.async { [weak self] in
            guard let self = self else { return }
            SessionDebug.pipelinePhase("start: begin")
            if self.recordingWillBeStarted || self.isRecording {
                SessionDebug.pipelinePhase("start: ignored — already started/starting")
                return
            }

            // Refuse to start on a nearly full disk — the writer would die
            // mid-take instead of failing cleanly here. One upfront check, no
            // polling; the writer-death funnel below covers the disk filling
            // AFTER a legitimate start.
            guard RecordingStoragePolicy.canStart(freeBytes: self.freeSpaceForRecording()) else {
                self.failRecording(Self.localizedRecordingError("insufficient_storage_error"),
                                   hasClip: false)
                return
            }

            // One-way hop: data queue may sync into the session queue, never
            // the reverse. No usable microphone (hardware missing, or the
            // audio session is held — e.g. an active phone call): refuse to
            // record rather than silently produce soundless video the user
            // only discovers at playback. The session states route this to
            // error acks on the remote and an error alert on the camera.
            SessionDebug.pipelinePhase("start: storage ok, configuring audio")
            guard self.configureAudio(audioSampleBufferDelegate) else {
                let message = NSLocalizedString("Unable to record audio", comment: "")
                self.sendMessage?(UICmd.MicrophoneAccessDenied(error: NSError(
                    domain: "RemoteShutterError", code: 1002,
                    userInfo: [NSLocalizedDescriptionKey: message])))
                self.onError?(message)
                return
            }
            SessionDebug.pipelinePhase("start: audio configured")
            self.recordingAspectRatio = self.engine.currentAspectRatioValue()

            self.startVideoRecordingProcess()
        }
    }

    private func startVideoRecordingProcess() {
        dispatchPrecondition(condition: .onQueue(dataQueue))
        if self.recordingWillBeStarted || self.isRecording {
            return
        }

        // A previous take that was never reaped — its finalize completion
        // died with a suspension — leaves ALL its per-take state behind: the
        // stop latch (which would silently swallow THIS take's stop), the
        // ready-edge flags (which would keep this take's writer from ever
        // being configured), and the dead writer itself. Arming a new take
        // reclaims the whole carcass with the one shared reset; the finalize
        // completion is identity-guarded, so a zombie completion arriving
        // later can never corrupt this take.
        if self.recordingWillBeStopped {
            self.resetRecordingState()
        }
        self.recordingWillBeStarted = true

        // Arming watchdog: if the ready edge never comes (an interrupted
        // audio session after backgrounding can starve the audio leg), fail
        // loudly instead of arming forever — the failure funnel resets state,
        // tells the coordinator, and the camera settles back to idle able to
        // record again.
        armingGeneration += 1
        let generation = armingGeneration
        dataQueue.asyncAfter(deadline: .now() + Self.armingTimeout) { [weak self] in
            guard let self, self.armingGeneration == generation,
                  self.recordingWillBeStarted, !self.isRecording else { return }
            self.failRecording(Self.localizedRecordingError("Unable to start recording"),
                               hasClip: false)
        }

        // Remove the file if one with the same name already exists
        let outputFilePath = movieURL
        cleanupFileAt(outputFilePath)
        // Create an asset writer
        do {
            let writer = try AVAssetWriter(outputURL: outputFilePath, fileType: .mov)
            // Fragmented QuickTime: without this an interrupted take (disk
            // full, crash, kill) has no moov atom and is unplayable — with it
            // the file stays playable up to the last written fragment, so
            // footage that was written is never lost.
            writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
            // Synced multicam: embed the shot's alignment fields in the file so
            // an editor can group and time-align the angles. The anchor rides
            // as an opaque numeric key, not a wall-clock date.
            if let metadata = pendingSyncMetadata {
                writer.metadata = metadata.quickTimeMetadataItems()
                syncWriter = ClipSyncWriter(writer: writer)
            }
            self.assetWriter = writer
        } catch {
            failRecording(Self.localizedRecordingError("Unable to start recording"), hasClip: false)
            return
        }
        SessionDebug.pipelinePhase("start: writer armed, awaiting first frames")
        OperationQueue.main.addOperation { [weak self] in
            self?.onModeChanged?(false)
        }
    }

    /// `clockOffsetMillis` (camera clock − director clock, from a synced
    /// stop) pins the take's last frame to the director's clock.
    func stopRecording(_ shouldSendVideo: Bool, clockOffsetMillis: Int64? = nil) {
        dataQueue.async { [weak self] in
            guard let self = self else { return }
            SessionDebug.pipelinePhase("stop: begin")
            if self.recordingWillBeStopped {
                SessionDebug.pipelinePhase("stop: ignored — finalize already in flight")
                return
            }
            // The stop raced the ARMING phase: a writer exists but no frame
            // was ever written, so there is no footage and nothing to
            // finalize. A silent return here would leave
            // `recordingWillBeStarted` latched — and every future start a
            // silent no-op ("the camera never records again"). Cancel the
            // arming and answer the stop as an empty take.
            if self.recordingWillBeStarted && !self.isRecording {
                SessionDebug.pipelinePhase("stop: cancelled arming (empty take)")
                self.resetRecordingState()
                cleanupFileAt(movieURL)
                DispatchQueue.main.async { [weak self] in
                    self?.onRecordingStopped?()
                    self?.onModeChanged?(true)
                }
                self.sendMessage?(RemoteCmd.StopRecordingVideoResp())
                return
            }
            if !self.isRecording {
                SessionDebug.pipelinePhase("stop: ignored — not recording")
                return
            }
            // A writer that already died (disk full) cannot be finalized —
            // `finishWriting` traps on a failed writer. The funnel salvages
            // the fragmented file instead.
            if let writer = self.assetWriter, writer.status == .failed {
                self.failRecording(Self.writerFailureError(writer), hasClip: true)
                return
            }
            // The stop raced the ready edge: no frame was ever written, so the
            // writer never started (`finishWriting` traps on .unknown) and
            // there is no footage. Reset and answer the stop as an empty take.
            if let writer = self.assetWriter, writer.status == .unknown {
                self.resetRecordingState()
                cleanupFileAt(movieURL)
                DispatchQueue.main.async { [weak self] in
                    self?.onRecordingStopped?()
                    self?.onModeChanged?(true)
                }
                self.sendMessage?(RemoteCmd.StopRecordingVideoResp())
                return
            }
            guard let writer = self.assetWriter else {
                // isRecording without a writer is unreachable by construction;
                // if it ever happens, answer rather than wedge.
                self.resetRecordingState()
                self.sendMessage?(RemoteCmd.StopRecordingVideoResp())
                return
            }
            self.recordingStartBits.store(0, ordering: .releasing)
            self.recordingWillBeStopped = true

            // Stop recording timer
            DispatchQueue.main.async { [weak self] in
                self?.onRecordingStopped?()
            }
            // Finalize watchdog, symmetric to the arming watchdog: a finalize
            // whose completion never comes back (the process suspended
            // mid-finalize; media services die and the callback is lost) must
            // not leave the machine unanswered — salvage the fragmented file
            // and report the truth. Identity-keyed to THIS writer so a slow
            // but successful finalize (or a later take) can never be failed
            // by a stale timer.
            self.dataQueue.asyncAfter(deadline: .now() + self.finalizeTimeout) { [weak self] in
                guard let self, self.assetWriter === writer else { return }
                SessionDebug.pipelinePhase("stop: finalize WATCHDOG fired")
                self.failRecording(Self.localizedRecordingError("Unable to save video"),
                                   hasClip: true)
            }
            if let clockOffsetMillis, self.lastVideoFrameTime.isValid {
                self.markSyncPoint(at: self.lastVideoFrameTime, clockOffsetMillis: clockOffsetMillis, endsTheTake: true)
                self.markTimecode(at: self.lastVideoFrameTime, clockOffsetMillis: clockOffsetMillis, endsTheTake: true)
            }
            SessionDebug.pipelinePhase("stop: finalizing")
            self.finalizeWriter(writer) { [weak self] in
                // The writer calls back on its own queue — hop home before
                // touching recording state.
                guard let self = self else { return }
                self.dataQueue.async { [weak self] in
                    guard let self = self else { return }
                    // Identity guard: this completion belongs to the take it
                    // finalized. If the state was already reset (watchdog
                    // fired, or a new take armed after a suspension), a late
                    // completion must not touch the current state.
                    guard self.assetWriter === writer else { return }
                    SessionDebug.pipelinePhase("stop: finalized")
                    let finalizeError: NSError? = (writer.status == .completed)
                        ? nil
                        : Self.writerFailureError(writer)
                    self.resetRecordingState()
                    if let finalizeError {
                        // Finalize failed under the stop — the fragmented
                        // file is still playable up to the last fragment:
                        // save what exists and report the truth instead of
                        // pretending the stop succeeded.
                        self.saveMovieToPhotosApp()
                        self.onError?(finalizeError.localizedDescription)
                        self.sendMessage?(UICmd.RecordingTerminated(error: finalizeError))
                    } else {
                        self.saveMovieToPhotosAppAndRemotePeer(shouldSendVideo)
                    }
                }
            }
            OperationQueue.main.addOperation { [weak self] in
                self?.onModeChanged?(true)
            }
        }
    }

    /// Tears down every piece of per-recording state — the phase flags, the
    /// writer references, and the shared truth — leaving the pipeline idle.
    /// The one reset used by the stop completion, the empty-take stop, and
    /// the failure funnel, so no path can forget a field. Data queue only.
    private func resetRecordingState() {
        dispatchPrecondition(condition: .onQueue(dataQueue))
        recordingWillBeStarted = false
        recordingWillBeStopped = false
        readyToRecordVideo = false
        readyToRecordAudio = false
        assetWriter = nil
        syncWriter = nil
        timecodeWriter = nil
        lastVideoFrameTime = .invalid
        pixelBufferAdaptor = nil
        cachedVideoCropRect = nil
        recordingStartBits.store(0, ordering: .releasing)
    }

    // MARK: - Failure funnel

    /// Every abnormal end of a recording lands here, on the data queue: the
    /// storage gate refusing a start, a writer that cannot start, and a
    /// writer that dies mid-take (disk full). One funnel so no path can leave
    /// the flags wedged or the peers believing a dead recording is rolling:
    /// state is reset, salvageable footage is saved to Photos (`hasClip`),
    /// the user sees the error, and the coordinator gets
    /// `UICmd.RecordingTerminated` to route the truth to the remote.
    private func failRecording(_ error: NSError, hasClip: Bool) {
        dispatchPrecondition(condition: .onQueue(dataQueue))
        // Dropping a failed writer is safe — it is not mid-finalize (a failed
        // writer cannot be finalized at all); the fragmented file on disk is
        // the recording.
        resetRecordingState()
        DispatchQueue.main.async { [weak self] in
            self?.onRecordingStopped?()
            self?.onModeChanged?(true)
        }
        if hasClip { saveMovieToPhotosApp() }
        onError?(error.localizedDescription)
        sendMessage?(UICmd.RecordingTerminated(error: error))
    }

    /// A user-facing error for a dead writer: names the storage cause when
    /// that is what killed it (the overwhelmingly common case), otherwise a
    /// generic recording failure carrying the system's description.
    private static func writerFailureError(_ writer: AVAssetWriter?) -> NSError {
        let underlying = writer?.error as NSError?
        logWarning("recording: the writer failed: \(String(describing: underlying))")
        let diskFull = underlying?.domain == AVFoundationErrorDomain
            && underlying?.code == AVError.diskFull.rawValue
        return localizedRecordingError(
            diskFull ? "recording_stopped_disk_full_error" : "recording_failed_error")
    }

    /// The message rides in BOTH the domain and the localized description:
    /// the monitor's two error-display conventions read one or the other.
    private static func localizedRecordingError(_ key: String) -> NSError {
        let message = NSLocalizedString(key, comment: "")
        return NSError(domain: message, code: 0,
                       userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// `volumeAvailableCapacityForImportantUsage` for the volume holding the
    /// recording's output file. nil when unreadable.
    private static func availableCapacity(at url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    // MARK: - Saving / sending the finished movie

    private func saveMovieToPhotosAppAndRemotePeer(_ sendVideoToPeer: Bool) {
        // Send video to the monitor using resource transfer if requested
        if sendVideoToPeer {
            sendVideoAsResource(movieURL)
        } else {
            // Send empty response when not sending video
            sendMessage?(RemoteCmd.StopRecordingVideoResp())
        }
        saveMovieToPhotosApp()
    }

    /// Saves the movie file to Photos. Also the salvage half of the failure
    /// funnel: with fragmented writing, a dead writer's file is playable up to
    /// its last fragment and is saved like any finished clip.
    private func saveMovieToPhotosApp() {
        let outputFileURL = movieURL

        // Check the authorization status.
        PHPhotoLibrary.requestAuthorization { [weak self] status in
            if status == .authorized {
                // Save the movie file to the photo library and cleanup.
                let syncMetadata = self?.pendingSyncMetadata
                PHPhotoLibrary.shared().performChanges({
                    let options = PHAssetResourceCreationOptions()
                    // A multicam clip is COPIED (not moved) so the temp file
                    // survives the staggered/retried auto-collect transfer to
                    // the director; the next recording cleans it up.
                    options.shouldMoveFile = (syncMetadata == nil)
                    // Synced clip: the name the director gave this shot.
                    if let syncMetadata { options.originalFilename = syncMetadata.videoFilename() }
                    let creationRequest = PHAssetCreationRequest.forAsset()
                    creationRequest.addResource(with: .video, fileURL: outputFileURL, options: options)
                    RemoteShutterAlbum.add(creationRequest)
                }, completionHandler: { [weak self] success, error in
                    if !success {
                        logWarning("AVCam couldn't save the movie to your photo library: \(String(describing: error))")
                        // A failed save is a lost clip — never just a log line.
                        self?.onError?(NSLocalizedString("Unable to save video", comment: ""))
                    }
                    if syncMetadata == nil { cleanupFileAt(outputFileURL) }
                }
                )
                self?.pendingSyncMetadata = nil
            } else {
                DispatchQueue.main.async {
                    self?.onPhotosAccessDenied?()
                }
                cleanupFileAt(outputFileURL)
            }
        }
    }

    private func sendVideoAsResource(_ videoURL: URL) {
        // Send message to RemoteCamSession actor to handle video resource transfer
        let sendVideoMsg = UICmd.SendVideoResource(
            videoURL: videoURL,
            peers: [], // Will be populated by the actor from its session
            shouldSendToPeer: true,
            sender: nil
        )

        sendMessage?(sendVideoMsg)
    }

    // MARK: - Asset writer inputs

    /// HEVC where the hardware encodes it, else H.264, else whatever the output
    /// recommends (nil). Pure: the crash this guards is in the AVFoundation call.
    static func recordingCodec(available: [AVVideoCodecType]) -> AVVideoCodecType? {
        [AVVideoCodecType.hevc, .h264].first(where: available.contains)
    }

    func setupAssetWriterVideoInput(_ formatDescription: CMVideoFormatDescription,
                                    assetWriter: AVAssetWriter) -> Bool {
        // Ask for settings that are COHERENT with the codec we want, rather than taking
        // the generic recommendation and overwriting AVVideoCodecKey. The recommendation
        // carries compression properties keyed to the codec it chose: on a Mac it returns
        // avc1 with H.264 profile levels, so patching HEVC over the top produced a
        // dictionary `canApply` refused — the video input was never added,
        // readyToRecordVideo never flipped, recording never started, and `stopRecording`
        // then early-returned in silence while the monitor waited forever.
        // The codec must come from the output's own list: asking for one it
        // cannot write raises an ObjC exception that Swift cannot catch (every
        // pre-A10 iPhone, no HEVC encoder, crashed on its first take).
        let output = self.engine.videoDataOutput
        let codec = Self.recordingCodec(available: output.availableVideoCodecTypesForAssetWriter(writingTo: .mov))
        var videoSettings = codec.flatMap { output.recommendedVideoSettings(forVideoCodecType: $0, assetWriterOutputFileType: .mov) }
            ?? output.recommendedVideoSettingsForAssetWriter(writingTo: .mov)

        let dims = CMVideoFormatDescriptionGetDimensions(formatDescription)
        let sourceWidth = CGFloat(dims.width)
        let sourceHeight = CGFloat(dims.height)

        // Compute and cache the crop rect once — reused for every frame
        let needsCrop = recordingAspectRatio != .sixteenNine
        if needsCrop, let rawRect = CaptureEngine.cropRect(sourceWidth: sourceWidth, sourceHeight: sourceHeight, aspectRatio: recordingAspectRatio) {
            // Round to even for codec compatibility
            let evenRect = CGRect(
                x: floor(rawRect.origin.x / 2) * 2,
                y: floor(rawRect.origin.y / 2) * 2,
                width: floor(rawRect.width / 2) * 2,
                height: floor(rawRect.height / 2) * 2
            )
            cachedVideoCropRect = evenRect

            if var settings = videoSettings {
                settings[AVVideoWidthKey] = Int(evenRect.width)
                settings[AVVideoHeightKey] = Int(evenRect.height)
                videoSettings = settings
            }
        } else {
            cachedVideoCropRect = nil
        }

        if assetWriter.canApply(outputSettings: videoSettings, forMediaType: .video) {
            videoInput = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: videoSettings)
            videoInput.expectsMediaDataInRealTime = true

            if let cropRect = cachedVideoCropRect {
                // Pool buffers match the crop size and the capture's own pixel
                // format: no per-frame allocation, and the crop render converts nothing.
                let poolAttrs: [String: Any] = [
                    kCVPixelBufferWidthKey as String: Int(cropRect.width),
                    kCVPixelBufferHeightKey as String: Int(cropRect.height),
                    kCVPixelBufferPixelFormatTypeKey as String: Int(CMFormatDescriptionGetMediaSubType(formatDescription))
                ]
                pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: videoInput,
                    sourcePixelBufferAttributes: poolAttrs)
            } else {
                pixelBufferAdaptor = nil
            }

            if assetWriter.canAdd(videoInput) {
                assetWriter.add(videoInput)
            } else {
                debugLog("❌ recording: asset writer refused the video input")
                return false
            }
        } else {
            debugLog("❌ recording: video settings rejected by canApply — \(String(describing: videoSettings))")
            return false
        }
        return true
    }

    func setupAssetWriterAudioInput(_ formatDescription: CMFormatDescription,
                                    assetWriter: AVAssetWriter) -> Bool {
        let audioSettings = [AVFormatIDKey: kAudioFormatMPEG4AAC]
        if assetWriter.canApply(outputSettings: audioSettings, forMediaType: .audio) {
            audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings, sourceFormatHint: formatDescription)
            audioInput.expectsMediaDataInRealTime = true

            if assetWriter.canAdd(audioInput) {
                assetWriter.add(audioInput)
            } else {
                logWarning("Cannot add audio input to asset writer")
                return false
            }
        } else {
            logWarning("Cannot apply audio settings to asset writer")
            return false
        }
        return true
    }

    // MARK: - Per-frame path (dataQueue: both delegates deliver here)

    func processFrame(_ captureOutput: AVCaptureOutput,
                      didOutput sampleBuffer: CMSampleBuffer) {
        dispatchPrecondition(condition: .onQueue(dataQueue))

        if let assetWriter = self.assetWriter {
            let wasReadyToRecord = (readyToRecordAudio && readyToRecordVideo)
            if captureOutput === self.engine.videoDataOutput {
                if let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer), !readyToRecordVideo {
                    readyToRecordVideo = self.setupAssetWriterVideoInput(formatDescription, assetWriter: assetWriter)
                    if readyToRecordVideo { SessionDebug.pipelinePhase("start: video leg ready (first video frame)") }
                    // A synced take also carries timecode, for editors.
                    if readyToRecordVideo, syncWriter != nil {
                        timecodeWriter = ClipTimecodeWriter(
                            writer: assetWriter, video: videoInput,
                            framesPerSecond: Self.framesPerSecond(of: sampleBuffer))
                    }
                }

                if readyToRecordVideo && readyToRecordAudio {
                    self.writeSampleBuffer(sampleBuffer: sampleBuffer, ofType: .video)
                }
            } else if captureOutput === self.engine.audioDataOutput {
                if let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer), !readyToRecordAudio {
                    readyToRecordAudio = self.setupAssetWriterAudioInput(formatDescription,
                                                                         assetWriter: assetWriter)
                    if readyToRecordAudio { SessionDebug.pipelinePhase("start: audio leg ready (first audio frame)") }
                }

                if readyToRecordAudio && readyToRecordVideo {
                    self.writeSampleBuffer(sampleBuffer: sampleBuffer, ofType: .audio)
                }
            }
            let isReadyToRecord = readyToRecordAudio && readyToRecordVideo
            if !wasReadyToRecord && isReadyToRecord {
                SessionDebug.pipelinePhase("start: RECORDING — both legs ready")
                recordingWillBeStarted = false
                // THE recording-started instant: everything downstream — both
                // timers, the monitor's ack, the wire's
                // `recording_start_unix_ms`, and `isRecording` itself —
                // derives from this one stamp.
                let startTime = Date()
                self.recordingStartBits.store(startTime.timeIntervalSinceReferenceDate.bitPattern, ordering: .releasing)

                // Start recording timer and notify monitor
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.onRecordingStarted?(startTime)

                    // Tell the remote the recording is rolling.
                    self.sendMessage?(RemoteCmd.StartRecordingVideoAck(sender: nil))
                }
            }
        }
    }

    private func writeSampleBuffer(sampleBuffer: CMSampleBuffer,
                                   ofType mediaType: AVMediaType) {
        dispatchPrecondition(condition: .onQueue(dataQueue))
        if !isRecording {
            return
        }
        guard let assetWriter = self.assetWriter else {
            return
        }
        if assetWriter.status == .unknown {
            if assetWriter.startWriting() {
                // The clip's time zero. A synced take pins it to the
                // director's clock: this, not the instant the start command
                // arrived, is what lines the angles up.
                let start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                assetWriter.startSession(atSourceTime: start)
                if let clockOffsetMillis = pendingSyncMetadata?.clockOffsetMillis {
                    markSyncPoint(at: start, clockOffsetMillis: clockOffsetMillis)
                }
            } else {
                failRecording(Self.writerFailureError(assetWriter), hasClip: false)
                return
            }
        }

        if mediaType == .video, let adaptor = self.pixelBufferAdaptor {
            // Crop video frame for non-16:9 aspect ratios
            if self.videoInput.isReadyForMoreMediaData,
               let croppedBuffer = self.cropSampleBuffer(sampleBuffer) {
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                if adaptor.append(croppedBuffer, withPresentationTime: pts) { lastVideoFrameTime = pts }
            }
        } else if let input = (mediaType == .video) ? self.videoInput : self.audioInput {
            if input.isReadyForMoreMediaData, input.append(sampleBuffer), mediaType == .video {
                lastVideoFrameTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            }
        }
        // Timecode labels the picture, so it starts with the first frame written.
        if mediaType == .video, lastVideoFrameTime.isValid, timecodeWriter?.hasStarted == false,
           let clockOffsetMillis = pendingSyncMetadata?.clockOffsetMillis {
            markTimecode(at: lastVideoFrameTime, clockOffsetMillis: clockOffsetMillis)
        }

        // Disk-full and other write failures surface HERE, not as thrown
        // errors: appends silently no-op once the writer is `.failed`, so
        // the status is the only signal.
        if assetWriter.status == .failed {
            failRecording(Self.writerFailureError(assetWriter), hasClip: true)
        }
    }

    /// Writes a sync point: the frame at `time` (on the capture session's
    /// clock) pinned to the director's clock, `clockOffsetMillis` away from
    /// this camera's.
    private func markSyncPoint(at time: CMTime, clockOffsetMillis: Int64, endsTheTake: Bool = false) {
        guard let syncWriter else { return }
        let cameraMillis = SyncClock.millis(of: time, on: frameClock)
        let directorMillis = SyncClock.directorMillis(atCamera: cameraMillis, offsetMillis: clockOffsetMillis)
        if !syncWriter.mark(at: time, directorMillis: directorMillis, endsTheTake: endsTheTake) {
            logWarning("recording: sync point at \(time.seconds)s was not written")
        }
    }

    /// Writes the timecode of the frame at `time`: its time of day on the
    /// director's wall clock.
    private func markTimecode(at time: CMTime, clockOffsetMillis: Int64, endsTheTake: Bool = false) {
        guard let timecodeWriter, let metadata = pendingSyncMetadata else { return }
        let directorMillis = SyncClock.directorMillis(
            atCamera: SyncClock.millis(of: time, on: frameClock), offsetMillis: clockOffsetMillis)
        let frame = ClipTimecode.frameNumber(
            fileName: metadata.fileName, firedAtUnixMillis: metadata.firedAtUnixMillis,
            anchorMillis: metadata.anchorMillis, directorMillis: directorMillis,
            framesPerSecond: timecodeWriter.framesPerSecond)
        if frame.map({ timecodeWriter.mark(at: time, frameNumber: $0, endsTheTake: endsTheTake) }) != true {
            logWarning("recording: timecode at \(time.seconds)s was not written")
        }
    }

    /// The rate the camera is shooting at, from one of its frames. 30 when
    /// the frame does not say how long it lasts.
    private static func framesPerSecond(of sampleBuffer: CMSampleBuffer) -> Int {
        let seconds = CMSampleBufferGetDuration(sampleBuffer).seconds
        return seconds.isFinite && seconds > 0 ? max(Int((1 / seconds).rounded()), 1) : 30
    }

    /// The clock the capture session stamps its frames on.
    private var frameClock: CMClock? { engine.frameClock }

    /// Crops a video frame using the cached crop rect and the adaptor's pixel buffer pool.
    /// Called on every video frame during recording — must be fast.
    private func cropSampleBuffer(_ sampleBuffer: CMSampleBuffer) -> CVPixelBuffer? {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }

        // No crop needed — pass through the original buffer
        guard let cropRect = cachedVideoCropRect,
              let pool = pixelBufferAdaptor?.pixelBufferPool else {
            return pixelBuffer
        }

        // Get a buffer from the pool (reuses memory, no per-frame allocation)
        var outputBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outputBuffer)
        guard status == kCVReturnSuccess, let output = outputBuffer else { return nil }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
        videoCropContext.render(ciImage, to: output)
        return output
    }
}
