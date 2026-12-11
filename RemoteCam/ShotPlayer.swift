//
//  ShotPlayer.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import Combine

/// Where each angle of a shot sits on one shared timeline. Shot time runs at
/// the director's pace from the first frame any camera shot: zero is that
/// frame, and the shot ends with the last frame of the last camera.
struct ShotSchedule: Equatable {
    struct Angle: Equatable {
        /// Shot seconds at which the clip's first frame shows.
        let start: Double
        /// Clip seconds played per shot second: 1 for a camera whose clock
        /// ticks exactly like the director's.
        let rate: Double
        /// The clip's own length, in clip seconds.
        let duration: Double

        /// Shot seconds at which the clip runs out.
        var end: Double { start + duration / rate }
    }

    let angles: [Angle]
    /// The shot's length in seconds.
    let duration: Double

    /// A clip without a timeline was not shot by a synced rig. It plays from
    /// the start of the shot at its own pace.
    init(clips: [(timeline: ClipTimeline?, duration: Double)]) {
        let firstFrames = clips.compactMap { $0.timeline?.directorMillis(atClipSeconds: 0) }
        let origin = firstFrames.min() ?? 0
        angles = clips.map { clip in
            guard let timeline = clip.timeline else { return Angle(start: 0, rate: 1, duration: clip.duration) }
            return Angle(start: (timeline.directorMillis(atClipSeconds: 0) - origin) / 1000,
                         rate: 1000 / timeline.directorMillisPerClipSecond,
                         duration: clip.duration)
        }
        duration = angles.map(\.end).max() ?? 0
    }

    /// How far into its clip an angle is at `takeSeconds`. Nil while the
    /// angle has no picture: its camera had not started yet, or had stopped.
    func clipSeconds(ofAngle index: Int, atShotSeconds takeSeconds: Double) -> Double? {
        let angle = angles[index]
        let clipSeconds = (takeSeconds - angle.start) * angle.rate
        return clipSeconds >= 0 && clipSeconds < angle.duration ? clipSeconds : nil
    }
}

/// Plays every angle of a shot in step. Each angle has its own `AVPlayer`;
/// they all start on the same tick of the host clock, each at the clip time
/// its sync points give for that instant.
@MainActor
final class ShotPlayerModel: ObservableObject {
    struct Tile: Identifiable {
        let id: String
        let cameraName: String
        /// The clip, for stitching.
        let asset: AVAsset
        let player: AVPlayer
        /// False for a clip without sync points.
        let isSynced: Bool
        /// The picture's width over its height, as it is shown.
        let aspect: CGFloat
        /// The picture's longer side, in pixels.
        let longSide: CGFloat
        /// Clip time at which the first video frame shows.
        let firstFrame: CMTime
    }

    @Published private(set) var tiles: [Tile] = []
    @Published private(set) var isLoading = true
    @Published private(set) var isPlaying = false
    /// Shot seconds on screen.
    @Published private(set) var position: Double = 0
    /// The angle whose sound plays.
    @Published var audibleIndex = 0 { didSet { applyAudio() } }

    /// How the angles share the frame, on screen and in the stitched video.
    @Published var arrangement = ShotArrangement()

    private(set) var schedule = ShotSchedule(clips: [])
    var duration: Double { schedule.duration }

    /// The host time and shot time playback started from.
    private var anchor: (host: CMTime, takeSeconds: Double)?
    private var ticker: Timer?
    /// Bumped on every play, pause and scrub so a slow seek cannot start
    /// playback the user has already moved on from.
    private var generation = 0

    /// Lead time between asking the players to start and the tick they start
    /// on, so all of them hear about it before it arrives.
    private static let startLead = CMTime(value: 150, timescale: 1000)

    func load(_ shot: Shot) async {
        var clips: [(timeline: ClipTimeline?, duration: Double)] = []
        var loaded: [Tile] = []
        for clip in shot.clips {
            guard let movie = await ShotLibrary.movie(assetIdentifier: clip.assetIdentifier),
                  let duration = try? await movie.load(.duration).seconds else { continue }
            let timeline = (try? await ClipSyncTrack.timeline(of: movie)) ?? nil
            let item = AVPlayerItem(asset: movie)
            // Rates sit a few millionths off 1 to follow each camera's clock.
            item.audioTimePitchAlgorithm = .varispeed
            let player = AVPlayer(playerItem: item)
            // Start exactly when told; a local file has nothing to wait for.
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .pause
            clips.append((timeline, duration))
            let picture = await Self.picture(of: movie)
            loaded.append(Tile(id: clip.fileName, cameraName: clip.cameraName, asset: movie, player: player,
                               isSynced: timeline != nil, aspect: picture.aspect, longSide: picture.longSide,
                               firstFrame: picture.firstFrame))
        }
        schedule = ShotSchedule(clips: clips)
        tiles = loaded
        arrangement = ShotArrangement(aspects: loaded.map(\.aspect))
        applyAudio()
        // The tiles go up first: a player only draws a frame it is asked for
        // once it is ready and has a layer to draw into.
        isLoading = false
        while loaded.contains(where: { $0.player.currentItem?.status == .unknown }) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        // Open where the last camera to start has joined, so no tile is blank.
        position = min(schedule.angles.map(\.start).max() ?? 0, duration)
        await cue(at: position, still: true)
    }

    // MARK: - Stitching

    /// Everything that decides what a stitched video of this shot looks and
    /// sounds like. Two equal ones give the same video.
    struct Stitch: Hashable {
        let arrangement: ShotArrangement
        let audible: Int
        let quality: StitchQuality
    }

    func stitch(quality: StitchQuality) -> Stitch {
        Stitch(arrangement: arrangement, audible: audibleIndex, quality: quality)
    }

    /// The stitched video's size in pixels at `quality`.
    func videoSize(quality: StitchQuality) -> CGSize {
        arrangement.placed(quality: quality, longSides: tiles.map(\.longSide)).size
    }

    /// How long the stitched video is: the stretch every angle was rolling for.
    var stitchedSeconds: Double {
        let stretch = ShotExporter.stretch(of: schedule.angles)
        return max(stretch.until - stretch.from, 0)
    }

    /// Whether any angle is sharper than 1080p, so a 4K video has something to show.
    var hasDetailBeyond1080p: Bool { tiles.contains { $0.longSide > 1920 } }

    /// Stitches the shot as it is arranged on screen into one video at `url`.
    func export(to url: URL, quality: StitchQuality,
                progress: @escaping @Sendable (Double) -> Void) async throws {
        try await ShotExporter.export(
            angles: arrangement.order.map { ShotExporter.Angle(asset: tiles[$0].asset, timing: schedule.angles[$0]) },
            layout: arrangement.layout, shape: arrangement.shape, quality: quality,
            audible: arrangement.order.firstIndex(of: audibleIndex) ?? 0, to: url, progress: progress)
    }

    /// Whether angle `index` has picture at the position on screen.
    func hasPicture(_ index: Int) -> Bool {
        schedule.clipSeconds(ofAngle: index, atShotSeconds: position) != nil
    }

    func play() {
        guard !isPlaying, !tiles.isEmpty else { return }
        // A tap on play asks for sound, so the ring switch does not mute it.
        // The camera sets the session back for itself when it next starts.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        let from = position >= duration ? 0 : position
        position = from
        isPlaying = true
        generation += 1
        let started = generation
        Task {
            await cue(at: from)
            guard started == generation else { return }
            let host = CMClockGetTime(CMClockGetHostTimeClock()) + Self.startLead
            for (index, tile) in tiles.enumerated() {
                let angle = schedule.angles[index]
                if let clipSeconds = schedule.clipSeconds(ofAngle: index, atShotSeconds: from) {
                    tile.player.setRate(Float(angle.rate), time: Self.time(clipSeconds), atHostTime: host)
                } else if angle.start > from {
                    // Not rolling yet: its first frame goes up when the shot gets there.
                    tile.player.setRate(Float(angle.rate), time: .zero,
                                        atHostTime: host + Self.time(angle.start - from))
                }
            }
            anchor = (host, from)
            ticker = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        }
    }

    func pause() {
        guard isPlaying else { return }
        position = currentPosition()
        stop()
    }

    /// Shows `takeSeconds` on every angle, paused.
    func scrub(to takeSeconds: Double) {
        stop()
        position = min(max(takeSeconds, 0), duration)
        let target = position
        Task { await cue(at: target, still: true) }
    }

    private func stop() {
        generation += 1
        ticker?.invalidate()
        ticker = nil
        anchor = nil
        isPlaying = false
        tiles.forEach { $0.player.pause() }
    }

    private func tick() {
        guard isPlaying else { return }
        position = min(currentPosition(), duration)
        if position >= duration { stop() }
    }

    private func currentPosition() -> Double {
        guard let anchor else { return position }
        let elapsed = (CMClockGetTime(CMClockGetHostTimeClock()) - anchor.host).seconds
        return anchor.takeSeconds + max(elapsed, 0)
    }

    /// Parks every player on the frame it shows at `takeSeconds`. `still` is
    /// for a paused picture: a clip's first video frame sits a few hundredths
    /// of a second in, behind its first sound, and a player parked before it
    /// draws nothing. A still waits on that frame instead.
    private func cue(at takeSeconds: Double, still: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            for (index, tile) in tiles.enumerated() {
                let clipSeconds = schedule.clipSeconds(ofAngle: index, atShotSeconds: takeSeconds) ?? 0
                let exact = Self.time(clipSeconds)
                let target = still ? CMTimeMaximum(exact, tile.firstFrame) : exact
                let player = tile.player
                group.addTask {
                    _ = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
        }
    }

    private func applyAudio() {
        for (index, tile) in tiles.enumerated() { tile.player.isMuted = index != audibleIndex }
    }

    /// The shape of the clip's picture and when its first frame shows.
    /// 16:9 from the start when the clip will not say.
    private nonisolated static func picture(of movie: AVAsset) async -> (aspect: CGFloat, longSide: CGFloat, firstFrame: CMTime) {
        guard let track = try? await movie.loadTracks(withMediaType: .video).first,
              let (size, transform, segments) = try? await track.load(.naturalSize, .preferredTransform, .segments)
        else { return (16.0 / 9.0, 1920, .zero) }
        let shown = CGRect(origin: .zero, size: size).applying(transform)
        // A track whose first frame comes after its first sound opens with an
        // empty stretch; the picture starts where that ends.
        let start = segments.first { !$0.isEmpty }?.timeMapping.target.start ?? .zero
        return (shown.height > 0 ? abs(shown.width / shown.height) : 16.0 / 9.0,
                max(abs(shown.width), abs(shown.height)), start.isNumeric ? start : .zero)
    }

    private nonisolated static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 10_000)
    }
}
