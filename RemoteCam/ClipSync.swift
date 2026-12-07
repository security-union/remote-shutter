//
//  ClipSync.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import CoreMedia

/// One moment of a clip pinned to the director's clock: "this far into the
/// clip, the director's clock read this".
struct ClipSyncPoint: Equatable {
    /// Seconds from the start of the clip.
    let clipSeconds: Double
    /// The director's `SyncClock` at that moment, in ms.
    let directorMillis: UInt64
}

/// Where a clip sits on the director's clock, from the sync points its camera
/// wrote into it. Every clip of a take shares that clock, so a player shows
/// one instant on all of them by asking each timeline for its clip time.
///
/// A camera pins the first frame when the take starts and the last frame when
/// it stops. Between the two the timeline is a straight line, which is what
/// absorbs the camera's clock running a little fast or slow against the
/// director's: phones drift about a millisecond a minute, far more than a
/// frame over a long take. A clip with one point (its stop never arrived)
/// assumes the two clocks tick alike.
struct ClipTimeline: Equatable {
    let first: ClipSyncPoint
    let last: ClipSyncPoint

    /// Nil when there are no points to go by.
    init?(points: [ClipSyncPoint]) {
        let sorted = points.sorted { $0.clipSeconds < $1.clipSeconds }
        guard let first = sorted.first, let last = sorted.last else { return nil }
        self.first = first
        self.last = last
    }

    /// The director's clock, in ms, at `clipSeconds` into the clip.
    func directorMillis(atClipSeconds clipSeconds: Double) -> Double {
        Double(first.directorMillis) + (clipSeconds - first.clipSeconds) * directorMillisPerClipSecond
    }

    /// How far into the clip the director's clock read `directorMillis`.
    func clipSeconds(atDirectorMillis directorMillis: Double) -> Double {
        first.clipSeconds + (directorMillis - Double(first.directorMillis)) / directorMillisPerClipSecond
    }

    /// 1000 for a camera whose clock ticks exactly like the director's.
    private var directorMillisPerClipSecond: Double {
        let seconds = last.clipSeconds - first.clipSeconds
        let millis = Double(last.directorMillis) - Double(first.directorMillis)
        guard seconds > 0, millis > 0 else { return 1000 }
        return millis / seconds
    }
}

/// The sync points of a clip, stored as a timed metadata track next to its
/// video: one sample per point, placed at the frame it pins, holding the
/// director's clock in ms. A track, not the file's header, because the
/// header is written before the first frame and the last point is only known
/// when the take stops.
enum ClipSyncTrack {
    /// The QuickTime metadata key each sample carries.
    static let key = "com.remoteshutter.syncPointDirectorMs"
    static let identifier = AVMetadataItem.identifier(forKey: key, keySpace: .quickTimeMetadata)

    /// The timeline a camera wrote into `asset`. Nil for a clip without sync
    /// points: one that was not shot by a synced rig.
    static func timeline(of asset: AVAsset) async throws -> ClipTimeline? {
        var points: [ClipSyncPoint] = []
        for track in try await asset.loadTracks(withMediaType: .metadata) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
            reader.add(output)
            guard reader.startReading() else { continue }
            while let group = adaptor.nextTimedMetadataGroup() {
                for item in group.items where item.identifier == identifier {
                    guard let millis = try await item.load(.numberValue) else { continue }
                    points.append(ClipSyncPoint(clipSeconds: group.timeRange.start.seconds,
                                                directorMillis: millis.uint64Value))
                }
            }
        }
        return ClipTimeline(points: points)
    }
}

/// Writes one take's sync points into its movie. Made when the writer is
/// armed, because a writer takes no new tracks once it has started.
final class ClipSyncWriter {
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputMetadataAdaptor

    /// The track's time unit: a tenth of a millisecond. The track takes its
    /// unit from its first sample, and a movie file counts the gap between
    /// two samples in 32 bits. Camera frames are stamped in nanoseconds, where
    /// that is 4.3 s: a take longer than that could not be closed.
    private static let timescale: CMTimeScale = 10_000
    /// How long the take's last sample lasts: 10 ms, a fraction of a frame.
    /// A sample lasts until the next one, and the last has no next. Left
    /// open it borrows the length of the one before it, a whole take, and
    /// the clip reports twice its length. Much shorter than this and it
    /// falls below what the movie's own clock can count, and is lost.
    private static let lastSampleDuration = CMTime(value: 100, timescale: timescale)

    /// Adds the sync track to `writer`. Nil if the writer will not take it.
    init?(writer: AVAssetWriter) {
        let specification: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                ClipSyncTrack.identifier?.rawValue ?? "",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                kCMMetadataBaseDataType_SInt64 as String,
        ]
        var format: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [specification] as CFArray, formatDescriptionOut: &format)
        guard let format else { return nil }
        input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format)
        // Two samples in a whole take: the writer must never wait on this track.
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
    }

    /// Pins the frame shown at `time` (on the writer's timeline) to
    /// `directorMillis`. `endsTheTake` marks the take's last point. Returns
    /// false if the point could not be written.
    @discardableResult
    func mark(at time: CMTime, directorMillis: UInt64, endsTheTake: Bool = false) -> Bool {
        guard input.isReadyForMoreMediaData else { return false }
        let item = AVMutableMetadataItem()
        item.identifier = ClipSyncTrack.identifier
        item.dataType = kCMMetadataBaseDataType_SInt64 as String
        item.value = NSNumber(value: Int64(clamping: directorMillis))
        let start = CMTimeConvertScale(time, timescale: Self.timescale, method: .default)
        return adaptor.append(AVTimedMetadataGroup(
            items: [item], timeRange: CMTimeRange(start: start, duration: endsTheTake ? Self.lastSampleDuration : .invalid)))
    }
}
