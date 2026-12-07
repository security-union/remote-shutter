//
//  TakePlayer.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import Combine

/// Where each angle of a take sits on one shared timeline. Take time runs at
/// the director's pace from the first frame any camera shot: zero is that
/// frame, and the take ends with the last frame of the last camera.
struct TakeSchedule: Equatable {
    struct Angle: Equatable {
        /// Take seconds at which the clip's first frame shows.
        let start: Double
        /// Clip seconds played per take second: 1 for a camera whose clock
        /// ticks exactly like the director's.
        let rate: Double
        /// The clip's own length, in clip seconds.
        let duration: Double

        /// Take seconds at which the clip runs out.
        var end: Double { start + duration / rate }
    }

    let angles: [Angle]
    /// The take's length in seconds.
    let duration: Double

    /// A clip without a timeline was not shot by a synced rig. It plays from
    /// the start of the take at its own pace.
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
    func clipSeconds(ofAngle index: Int, atTakeSeconds takeSeconds: Double) -> Double? {
        let angle = angles[index]
        let clipSeconds = (takeSeconds - angle.start) * angle.rate
        return clipSeconds >= 0 && clipSeconds < angle.duration ? clipSeconds : nil
    }
}

/// Plays every angle of a take in step. Each angle has its own `AVPlayer`;
/// they all start on the same tick of the host clock, each at the clip time
/// its sync points give for that instant.
@MainActor
final class TakePlayerModel: ObservableObject {
    struct Tile: Identifiable {
        let id: String
        let cameraName: String
        let player: AVPlayer
        /// False for a clip without sync points.
        let isSynced: Bool
    }

    @Published private(set) var tiles: [Tile] = []
    @Published private(set) var isLoading = true
    @Published private(set) var isPlaying = false
    /// Take seconds on screen.
    @Published private(set) var position: Double = 0
    /// The angle whose sound plays.
    @Published var audibleIndex = 0 { didSet { applyAudio() } }

    private(set) var schedule = TakeSchedule(clips: [])
    var duration: Double { schedule.duration }

    /// The host time and take time playback started from.
    private var anchor: (host: CMTime, takeSeconds: Double)?
    private var ticker: Timer?
    /// Bumped on every play, pause and scrub so a slow seek cannot start
    /// playback the user has already moved on from.
    private var generation = 0

    /// Lead time between asking the players to start and the tick they start
    /// on, so all of them hear about it before it arrives.
    private static let startLead = CMTime(value: 150, timescale: 1000)

    func load(_ take: Take) async {
        var clips: [(timeline: ClipTimeline?, duration: Double)] = []
        var loaded: [Tile] = []
        for clip in take.clips {
            guard let movie = await TakeLibrary.movie(assetIdentifier: clip.assetIdentifier),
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
            loaded.append(Tile(id: clip.fileName, cameraName: clip.cameraName, player: player,
                               isSynced: timeline != nil))
        }
        schedule = TakeSchedule(clips: clips)
        tiles = loaded
        applyAudio()
        await cue(at: 0)
        isLoading = false
    }

    /// Whether angle `index` has picture at the position on screen.
    func hasPicture(_ index: Int) -> Bool {
        schedule.clipSeconds(ofAngle: index, atTakeSeconds: position) != nil
    }

    func play() {
        guard !isPlaying, !tiles.isEmpty else { return }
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
                if let clipSeconds = schedule.clipSeconds(ofAngle: index, atTakeSeconds: from) {
                    tile.player.setRate(Float(angle.rate), time: Self.time(clipSeconds), atHostTime: host)
                } else if angle.start > from {
                    // Not rolling yet: its first frame goes up when the take gets there.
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
        Task { await cue(at: target) }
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

    /// Parks every player on the frame it shows at `takeSeconds`.
    private func cue(at takeSeconds: Double) async {
        await withTaskGroup(of: Void.self) { group in
            for (index, tile) in tiles.enumerated() {
                let clipSeconds = schedule.clipSeconds(ofAngle: index, atTakeSeconds: takeSeconds) ?? 0
                let player = tile.player
                group.addTask {
                    _ = await player.seek(to: Self.time(clipSeconds), toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
        }
    }

    private func applyAudio() {
        for (index, tile) in tiles.enumerated() { tile.player.isMuted = index != audibleIndex }
    }

    private nonisolated static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 10_000)
    }
}
