//
//  ShotStitch.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import CoreGraphics
import UIKit

/// The shape of the one video a shot is stitched into.
enum StitchShape: CaseIterable {
    case wide, tall, square

    /// The frame the angles are arranged in, in pixels. The stitched video
    /// is this trimmed to the angles (`StitchFrames.video`).
    var renderSize: CGSize {
        switch self {
        case .wide: return CGSize(width: 1920, height: 1080)
        case .tall: return CGSize(width: 1080, height: 1920)
        case .square: return CGSize(width: 1080, height: 1080)
        }
    }

    var title: String {
        switch self {
        case .wide: return NSLocalizedString("Wide", comment: "")
        case .tall: return NSLocalizedString("Tall", comment: "")
        case .square: return NSLocalizedString("Square", comment: "")
        }
    }
}

/// How sharp the stitched video is.
enum StitchQuality: CaseIterable {
    case small, standard, high
    /// As large as it takes for the biggest angle in the frame to keep every
    /// pixel it was shot with. No angle is enlarged.
    case original

    /// The length, in pixels, of the short side of the frame the angles are
    /// arranged in. Nil for `original`, which goes by the clips.
    var shortSide: CGFloat? {
        switch self {
        case .small: return 720
        case .standard: return 1080
        case .high: return 2160
        case .original: return nil
        }
    }

    var title: String {
        switch self {
        case .small: return "720p"
        case .standard: return "1080p"
        case .high: return "4K"
        case .original: return NSLocalizedString("Original", comment: "a video at the size it was shot")
        }
    }
}

/// How the angles share the frame.
enum StitchLayout: CaseIterable {
    /// Every angle as large as the others allow.
    case grid
    /// The first angle large, the rest in a strip beside or under it.
    case hero

    var title: String {
        switch self {
        case .grid: return NSLocalizedString("Grid", comment: "")
        case .hero: return NSLocalizedString("Hero", comment: "")
        }
    }
}

/// Where each angle goes in the frame. The player screen and the exported
/// video both ask here, which is what makes the export match the screen.
/// Every angle keeps its own shape: nothing is cropped or stretched.
enum StitchFrames {
    /// The longest side a video encoder takes: 8K.
    private static let largestSide: CGFloat = 7680
    /// The share of the frame's short side left between two angles.
    private static let gapShare: CGFloat = 0.0075
    /// The share of the frame the strip of small angles takes in `hero`.
    private static let stripShare: CGFloat = 0.22

    /// One rectangle per angle, in the order given. `aspects` are width over
    /// height; in `hero` the first one is the hero.
    static func frames(aspects: [CGFloat], layout: StitchLayout, in size: CGSize) -> [CGRect] {
        guard !aspects.isEmpty, size.width > 0, size.height > 0 else { return [] }
        let frame = CGRect(origin: .zero, size: size)
        let gap = min(size.width, size.height) * gapShare
        guard aspects.count > 1 else { return [fit(aspects[0], in: frame)] }
        switch layout {
        case .grid: return grid(aspects, in: frame, gap: gap)
        case .hero: return hero(aspects, in: frame, gap: gap)
        }
    }

    /// The stitched video: its size in pixels and each angle's frame in it.
    /// The angles are arranged for `shape`, then the video is trimmed to
    /// them, so it has no empty band along any edge.
    /// `longSides` are the angles' longer sides in pixels, which `original` goes by.
    static func video(aspects: [CGFloat], layout: StitchLayout, shape: StitchShape,
                      quality: StitchQuality = .standard,
                      longSides: [CGFloat] = []) -> (size: CGSize, frames: [CGRect]) {
        let frames = frames(aspects: aspects, layout: layout, in: shape.renderSize)
        guard let first = frames.first else { return (shape.renderSize, []) }
        let all = frames.reduce(first) { $0.union($1) }
        var scale = (quality.shortSide ?? 1080) / min(shape.renderSize.width, shape.renderSize.height)
        if quality == .original, longSides.count == frames.count {
            // The scale at which an angle is shown pixel for pixel; the
            // smallest of them enlarges none. Held to what an encoder takes.
            let native = zip(frames, longSides).map { frame, longSide in longSide / max(frame.width, frame.height) }
            scale = min(native.min() ?? scale, largestSide / max(all.width, all.height))
        }
        let sized = CGAffineTransform(translationX: -all.minX, y: -all.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
        // Encoders want even sizes: up to the next one, so no row of picture is cut.
        func even(_ length: CGFloat) -> CGFloat { ((length - 0.01) / 2).rounded(.up) * 2 }
        let size = CGSize(width: even(all.width * scale), height: even(all.height * scale))
        return (size, frames.map { $0.applying(sized) })
    }

    /// One picture of `size` pixels with every still drawn in its frame: what
    /// a photo shot is stitched into. Black shows where no still reaches.
    static func picture(of stills: [(image: UIImage, frame: CGRect)], size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for still in stills { still.image.draw(in: still.frame) }
        }
    }

    /// Roughly how many bytes a stitched video of `size` and `seconds` takes.
    /// From what the exporter wrote for two 1080p shots on an iPhone, which
    /// came to 3.3 and 6.4 bits for each pixel of the frame, each second.
    static func estimatedBytes(size: CGSize, seconds: Double) -> Int64 {
        Int64(size.width * size.height * CGFloat(seconds) * 4.8 / 8)
    }

    /// Seconds a render has left, from how far it got in the time it has
    /// run. Nil until it has run long enough for its pace to mean something.
    static func secondsLeft(elapsed: Double, progress: Double) -> Double? {
        guard elapsed >= 2, progress >= 0.05, progress < 1 else { return nil }
        return elapsed * (1 - progress) / progress
    }

    /// The shape that leaves the least of the frame empty for these angles.
    static func shape(for aspects: [CGFloat], layout: StitchLayout) -> StitchShape {
        func covered(_ shape: StitchShape) -> CGFloat {
            let size = shape.renderSize
            return area(frames(aspects: aspects, layout: layout, in: size)) / (size.width * size.height)
        }
        // On a tie the first wins: wide, the shape most screens have.
        return StitchShape.allCases.reduce(.wide) { covered($1) > covered($0) + 0.001 ? $1 : $0 }
    }

    // MARK: - Grid

    /// Rows of angles, each row one height. Tries every number of rows and
    /// keeps the one that shows the most picture.
    private static func grid(_ aspects: [CGFloat], in frame: CGRect, gap: CGFloat) -> [CGRect] {
        var best: [CGRect] = []
        for rowCount in 1...aspects.count {
            let frames = rows(aspects, rowCount: rowCount, in: frame, gap: gap)
            if area(frames) > area(best) * 1.001 { best = frames }
        }
        return best
    }

    private static func rows(_ aspects: [CGFloat], rowCount: Int, in frame: CGRect, gap: CGFloat) -> [CGRect] {
        // As even as the count allows, the longer rows first.
        var rows: [[CGFloat]] = []
        var next = 0
        for row in 0..<rowCount {
            let count = aspects.count / rowCount + (row < aspects.count % rowCount ? 1 : 0)
            rows.append(Array(aspects[next..<next + count]))
            next += count
        }
        // The height each row has when it spans the full width.
        let heights = rows.map { row in
            (frame.width - gap * CGFloat(row.count - 1)) / row.reduce(0, +)
        }
        let room = frame.height - gap * CGFloat(rowCount - 1)
        let scale = min(1, room / heights.reduce(0, +))
        let total = heights.reduce(0, +) * scale + gap * CGFloat(rowCount - 1)
        var top = frame.midY - total / 2
        var frames: [CGRect] = []
        for (row, height) in zip(rows, heights) {
            let band = CGRect(x: frame.minX, y: top, width: frame.width, height: height * scale)
            frames += line(row, in: band, sideBySide: true, gap: gap)
            top += band.height + gap
        }
        return frames
    }

    // MARK: - Hero

    /// The strip goes under the hero or beside it, whichever leaves the hero
    /// larger. The hero sits against its strip and the pair is centred, so
    /// what is left of the frame is an even margin and not a hole in the middle.
    private static func hero(_ aspects: [CGFloat], in frame: CGRect, gap: CGFloat) -> [CGRect] {
        let others = Array(aspects.dropFirst())
        func arranged(under: Bool) -> [CGRect] {
            let (strip, rest) = under
                ? frame.divided(atDistance: frame.height * stripShare, from: .maxYEdge)
                : frame.divided(atDistance: frame.width * stripShare, from: .maxXEdge)
            var hero = fit(aspects[0], in: under ? rest.insetBy(dx: 0, dy: gap / 2) : rest.insetBy(dx: gap / 2, dy: 0))
            var small = line(others, in: strip, sideBySide: under, gap: gap)
            // Hero and strip meet at one gap.
            if under {
                let stripTop = small.map(\.minY).min() ?? strip.minY
                hero.origin.y = stripTop - gap - hero.height
            } else {
                let stripLeft = small.map(\.minX).min() ?? strip.minX
                hero.origin.x = stripLeft - gap - hero.width
            }
            let all = small.reduce(hero) { $0.union($1) }
            let shift = CGPoint(x: frame.midX - all.midX, y: frame.midY - all.midY)
            hero = hero.offsetBy(dx: shift.x, dy: shift.y)
            small = small.map { $0.offsetBy(dx: shift.x, dy: shift.y) }
            return [hero] + small
        }
        let heroArea = { (frames: [CGRect]) in frames[0].width * frames[0].height }
        let stacked = arranged(under: true), sideBySide = arranged(under: false)
        return heroArea(sideBySide) > heroArea(stacked) * 1.001 ? sideBySide : stacked
    }

    // MARK: - Pieces

    /// Angles in one line, all one height (side by side) or one width
    /// (stacked), as large as `area` allows and centred in it.
    private static func line(_ aspects: [CGFloat], in area: CGRect, sideBySide: Bool, gap: CGFloat) -> [CGRect] {
        guard !aspects.isEmpty else { return [] }
        let gaps = gap * CGFloat(aspects.count - 1)
        if sideBySide {
            let height = min(area.height, (area.width - gaps) / aspects.reduce(0, +))
            var left = area.midX - (aspects.reduce(0, +) * height + gaps) / 2
            return aspects.map { aspect in
                defer { left += aspect * height + gap }
                return CGRect(x: left, y: area.midY - height / 2, width: aspect * height, height: height)
            }
        }
        let heightAtUnitWidth = aspects.reduce(0) { $0 + 1 / $1 }
        let width = min(area.width, (area.height - gaps) / heightAtUnitWidth)
        var top = area.midY - (heightAtUnitWidth * width + gaps) / 2
        return aspects.map { aspect in
            defer { top += width / aspect + gap }
            return CGRect(x: area.midX - width / 2, y: top, width: width, height: width / aspect)
        }
    }

    private static func fit(_ aspect: CGFloat, in slot: CGRect) -> CGRect {
        AVMakeRect(aspectRatio: CGSize(width: aspect, height: 1), insideRect: slot)
    }

    private static func area(_ frames: [CGRect]) -> CGFloat {
        frames.reduce(0) { $0 + $1.width * $1.height }
    }
}

/// Stitches the angles of a shot into one video: every angle in its frame,
/// in step, with the sound of one of them.
enum ShotExporter {
    /// One angle: its clip and where the clip sits in the shot.
    struct Angle {
        let asset: AVAsset
        let timing: ShotSchedule.Angle
    }

    enum Failure: Error {
        /// No moment of the shot has every angle rolling.
        case noCommonStretch
        case exportFailed
    }

    /// Writes the video to `url`. `angles` are in frame order (the hero
    /// first); `audible` is the place in that order of the angle to hear.
    /// The video covers the stretch of the shot every angle was rolling for.
    /// `progress` hears how far the render is, from 0 to 1, as it goes.
    static func export(angles: [Angle], layout: StitchLayout, shape: StitchShape,
                       quality: StitchQuality = .standard, audible: Int, to url: URL,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let (from, until) = stretch(of: angles.map(\.timing))
        guard until > from else { throw Failure.noCommonStretch }
        let length = time(until - from)

        let composition = AVMutableComposition()
        /// Lays `track`'s part of the stretch onto the shot's timeline, at the shot's pace.
        func add(_ track: AVAssetTrack, of angle: Angle) throws -> AVMutableCompositionTrack {
            guard let copy = composition.addMutableTrack(withMediaType: track.mediaType,
                                                         preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw Failure.exportFailed }
            let played = time((until - from) * angle.timing.rate)
            try copy.insertTimeRange(
                CMTimeRange(start: time((from - angle.timing.start) * angle.timing.rate), duration: played),
                of: track, at: .zero)
            // A camera whose clock runs a little off the director's is brought to the shot's pace.
            if played != length { copy.scaleTimeRange(CMTimeRange(start: .zero, duration: played), toDuration: length) }
            return copy
        }

        var pictures: [(track: AVMutableCompositionTrack, shown: CGRect, upright: CGAffineTransform)] = []
        for angle in angles {
            guard let video = try await angle.asset.loadTracks(withMediaType: .video).first else {
                throw Failure.exportFailed
            }
            let (size, transform) = try await video.load(.naturalSize, .preferredTransform)
            pictures.append((try add(video, of: angle), CGRect(origin: .zero, size: size).applying(transform), transform))
        }
        if angles.indices.contains(audible),
           let sound = try await angles[audible].asset.loadTracks(withMediaType: .audio).first {
            _ = try add(sound, of: angles[audible])
        }

        let (size, frames) = StitchFrames.video(
            aspects: pictures.map { $0.shown.width / $0.shown.height }, layout: layout, shape: shape,
            quality: quality, longSides: pictures.map { max($0.shown.width, $0.shown.height) })
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: length)
        instruction.layerInstructions = zip(pictures, frames).map { picture, frame in
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: picture.track)
            // Upright, its corner at zero, scaled to its frame, then moved there.
            layer.setTransform(picture.upright
                .concatenating(CGAffineTransform(translationX: -picture.shown.minX, y: -picture.shown.minY))
                .concatenating(CGAffineTransform(scaleX: frame.width / picture.shown.width,
                                                 y: frame.height / picture.shown.height))
                .concatenating(CGAffineTransform(translationX: frame.minX, y: frame.minY)), at: .zero)
            return layer
        }
        let video = AVMutableVideoComposition()
        video.instructions = [instruction]
        video.renderSize = size
        video.frameDuration = CMTime(value: 1, timescale: 30)

        // HEVC where the device can write it; older phones cannot.
        let presets = AVAssetExportSession.exportPresets(compatibleWith: composition)
        let preset = presets.contains(AVAssetExportPresetHEVCHighestQuality)
            ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw Failure.exportFailed
        }
        try? FileManager.default.removeItem(at: url)
        session.videoComposition = video
        session.outputURL = url
        session.outputFileType = .mov
        let watcher = Task {
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { done in session.exportAsynchronously { done.resume() } }
        } onCancel: {
            session.cancelExport()
        }
        watcher.cancel()
        try Task.checkCancellation()
        guard session.status == .completed else {
            logWarning("library: the stitched video was not written: \(String(describing: session.error))")
            throw Failure.exportFailed
        }
        progress(1)
    }

    /// The stretch of the shot, in shot seconds, every angle was rolling for.
    static func stretch(of angles: [ShotSchedule.Angle]) -> (from: Double, until: Double) {
        (angles.map(\.start).max() ?? 0, angles.map(\.end).min() ?? 0)
    }

    private static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 90_000)
    }
}
