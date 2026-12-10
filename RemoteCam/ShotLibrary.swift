//
//  ShotLibrary.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import Photos
import UIKit

/// What a shot is made of: one still from every camera, or one clip.
enum ShotMedia: Equatable {
    case photo, video

    init?(_ type: PHAssetMediaType) {
        switch type {
        case .image: self = .photo
        case .video: self = .video
        default: return nil
        }
    }
}

/// One camera's clip or still of a shot, as it sits in the Photos library.
struct ShotClip: Identifiable, Equatable {
    /// The file's name without its extension (`CaptureFileName`).
    let fileName: String
    let cameraName: String
    /// The Photos asset that holds it.
    let assetIdentifier: String

    var id: String { fileName }
}

/// Every angle of one press of the shutter: clips of a recording, or stills of a photo.
struct Shot: Identifiable, Equatable {
    /// The date and time in the files' names: the part they all share.
    let stamp: String
    let media: ShotMedia
    let clips: [ShotClip]

    var id: String { "\(stamp)-\(media)" }
    var date: Date? { CaptureFileName.date(ofStamp: stamp) }
}

/// A file in the Photos library, as the grouping reads it.
struct ShotFile {
    /// The file's name without its extension.
    let fileName: String
    let assetIdentifier: String
    let media: ShotMedia
}

/// Sorts files into shots by name alone. The director names every angle of a
/// shot with the same date and time, so nothing else has to be remembered.
/// Stills and clips go by the same rule; they are never mixed in one shot.
enum ShotGrouping {
    /// Newest shot first, angles in camera-name order. A name seen twice is
    /// one angle: a camera and a director on one iCloud account both keep it.
    static func shots(from files: [ShotFile]) -> [Shot] {
        var seen = Set<String>()
        var photos: [String: [ShotClip]] = [:]
        var videos: [String: [ShotClip]] = [:]
        for file in files {
            guard let parts = CaptureFileName.parts(of: file.fileName),
                  seen.insert(file.fileName).inserted else { continue }
            let clip = ShotClip(fileName: file.fileName, cameraName: parts.cameraName,
                                assetIdentifier: file.assetIdentifier)
            switch file.media {
            case .photo: photos[parts.stamp, default: []].append(clip)
            case .video: videos[parts.stamp, default: []].append(clip)
            }
        }
        func shots(_ clipsByStamp: [String: [ShotClip]], _ media: ShotMedia) -> [Shot] {
            clipsByStamp.map { Shot(stamp: $0.key, media: media, clips: $0.value.sorted { $0.fileName < $1.fileName }) }
        }
        return (shots(videos, .video) + shots(photos, .photo)).sorted { $0.id > $1.id }
    }
}

/// The shots of one calendar day, for the library's sections.
struct ShotDay: Identifiable, Equatable {
    /// Midnight at the start of the day.
    let day: Date
    let shots: [Shot]

    var id: Date { day }

    /// "Today", "Yesterday", or the date, in the system's words.
    var title: String { Self.titles.string(from: day) }
    /// The date spelled out, month by name, so a search for "December" finds it.
    var spelledOut: String { Self.spelled.string(from: day) }

    private static let titles: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private static let spelled: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .none
        return formatter
    }()
}

/// How far back the library goes.
enum ShotPeriod: CaseIterable {
    case all, today, week, month

    var title: String {
        switch self {
        case .all: return NSLocalizedString("All Time", comment: "")
        case .today: return NSLocalizedString("Today", comment: "")
        case .week: return NSLocalizedString("Last 7 Days", comment: "")
        case .month: return NSLocalizedString("Last 30 Days", comment: "")
        }
    }

    /// Days counted back from today, today included. Nil for no limit.
    private var days: Int? {
        switch self {
        case .all: return nil
        case .today: return 1
        case .week: return 7
        case .month: return 30
        }
    }

    /// Whether the shot was fired within the period. Whole days count: the
    /// last 7 days are today and the six before it. A shot with no readable
    /// date is only kept by `all`.
    func keeps(_ shot: Shot, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard let days else { return true }
        guard let date = shot.date,
              let first = calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: now))
        else { return false }
        return date >= first
    }
}

/// Finding shots in the library: by day, and by what is typed in the search field.
enum ShotSearch {
    /// The first and the last day among `days`, in the system's words:
    /// "Dec 1 – 9, 2026", or one date when they are all of one day.
    static func span(of days: [ShotDay]) -> String? {
        guard let first = days.map(\.day).min(), let last = days.map(\.day).max() else { return nil }
        let formatter = DateIntervalFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: first, to: last)
    }

    /// The shots in days, in the order given, so newest first stays newest
    /// first. A shot whose name holds no readable date goes under 1970's first day.
    static func days(of shots: [Shot], calendar: Calendar = .current) -> [ShotDay] {
        var days: [(day: Date, shots: [Shot])] = []
        for shot in shots {
            let day = calendar.startOfDay(for: shot.date ?? Date(timeIntervalSince1970: 0))
            if days.last?.day == day {
                days[days.count - 1].shots.append(shot)
            } else {
                days.append((day, [shot]))
            }
        }
        return days.map { ShotDay(day: $0.day, shots: $0.shots) }
    }

    /// Whether every word of `query` is somewhere in `texts`, the way the
    /// system compares for search: case and accents do not matter. An empty
    /// query matches everything.
    static func matches(_ query: String, in texts: [String]) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            texts.contains { $0.localizedStandardContains(word) }
        }
    }

    /// The days left when only the shots matching `query` are kept. A shot
    /// is found by a camera's name or by its day ("today", "December", "9").
    static func days(_ days: [ShotDay], matching query: String) -> [ShotDay] {
        days.compactMap { day in
            let texts = [day.title, day.spelledOut]
            let kept = day.shots.filter { matches(query, in: texts + $0.clips.map(\.cameraName)) }
            return kept.isEmpty ? nil : ShotDay(day: day.day, shots: kept)
        }
    }
}

/// Which shots the list shows. The words are the ones Photos uses.
enum ShotFilter: CaseIterable {
    case all, photos, videos

    var title: String {
        switch self {
        case .all: return NSLocalizedString("All Items", comment: "")
        case .photos: return NSLocalizedString("Photos", comment: "")
        case .videos: return NSLocalizedString("Videos", comment: "")
        }
    }

    func keeps(_ shot: Shot) -> Bool {
        switch self {
        case .all: return true
        case .photos: return shot.media == .photo
        case .videos: return shot.media == .video
        }
    }
}

/// The "Remote Shutter" album in Photos: the list of everything the app has
/// shot or collected. Photos stays the only place the files live; the album
/// only points at them.
enum RemoteShutterAlbum {
    static let title = "Remote Shutter"

    /// Every album with our title. iCloud Photos can bring a second one from
    /// another device, so readers take them all.
    static func albums() -> [PHAssetCollection] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title = %@", title)
        var found: [PHAssetCollection] = []
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options)
            .enumerateObjects { album, _, _ in found.append(album) }
        return found
    }

    /// Puts the asset `request` is creating into the album, making the album
    /// on first use. Call it inside the same `performChanges` block.
    static func add(_ request: PHAssetCreationRequest) {
        // Albums take full access. With access to selected photos only, the
        // asset is still saved; an album change in the same block could
        // take the save down with it.
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
              let placeholder = request.placeholderForCreatedAsset else { return }
        let album = albums().first.flatMap { PHAssetCollectionChangeRequest(for: $0) }
            ?? PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
        album.addAssets([placeholder] as NSArray)
    }
}

/// Reads shots out of the Photos library. Nothing is copied: a clip or a
/// still is shown from where Photos keeps it.
enum ShotLibrary {
    /// The shots in the album. Walks the library, so call it off the main thread.
    static func shots() -> [Shot] {
        var files: [ShotFile] = []
        func read(_ assets: PHFetchResult<PHAsset>) {
            assets.enumerateObjects { asset, _, _ in
                guard let media = ShotMedia(asset.mediaType),
                      let name = PHAssetResource.assetResources(for: asset).first?.originalFilename else { return }
                files.append(ShotFile(fileName: (name as NSString).deletingPathExtension,
                                      assetIdentifier: asset.localIdentifier, media: media))
            }
        }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited {
            // No albums with access to selected photos only. What the app
            // can see is what it saved and what the user picked: read it all.
            read(PHAsset.fetchAssets(with: nil))
        } else {
            for album in RemoteShutterAlbum.albums() { read(PHAsset.fetchAssets(in: album, options: nil)) }
        }
        return ShotGrouping.shots(from: files)
    }

    /// The clip as shot, sync track included. Downloads it from iCloud when
    /// the phone only holds a stand-in. Nil if Photos no longer has it.
    static func movie(assetIdentifier: String) async -> AVAsset? {
        guard let asset = asset(assetIdentifier) else { return nil }
        let options = PHVideoRequestOptions()
        options.version = .original
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { movie, _, _ in
                continuation.resume(returning: movie)
            }
        }
    }

    /// Keeps a stitched video or picture: into Photos and the album, under the file's own name.
    static func save(stitched url: URL, as type: PHAssetResourceType) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = url.lastPathComponent
            request.addResource(with: type, fileURL: url, options: options)
            RemoteShutterAlbum.add(request)
        }
    }

    /// A picture of the clip or still, sized for a square of `side` points.
    /// `fills` gives one that covers the square, for a cell that crops it;
    /// otherwise one that fits inside it, for a screen that shows all of it.
    static func image(assetIdentifier: String, side: CGFloat, fills: Bool) async -> UIImage? {
        guard let asset = asset(assetIdentifier) else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let pixels = side * UIScreen.main.scale
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: pixels, height: pixels),
                contentMode: fills ? .aspectFill : .aspectFit, options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    private static func asset(_ identifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
    }
}
