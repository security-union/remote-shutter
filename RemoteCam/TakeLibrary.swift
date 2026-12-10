//
//  TakeLibrary.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import Photos
import UIKit

/// What a take is made of: one still from every camera, or one clip.
enum TakeMedia: Equatable {
    case photo, video

    init?(_ type: PHAssetMediaType) {
        switch type {
        case .image: self = .photo
        case .video: self = .video
        default: return nil
        }
    }
}

/// One camera's clip or still of a take, as it sits in the Photos library.
struct TakeClip: Identifiable, Equatable {
    /// The file's name without its extension (`CaptureFileName`).
    let fileName: String
    let cameraName: String
    /// The Photos asset that holds it.
    let assetIdentifier: String

    var id: String { fileName }
}

/// Every angle of one press of the shutter: clips of a recording, or stills of a photo.
struct Take: Identifiable, Equatable {
    /// The date and time in the files' names: the part they all share.
    let stamp: String
    let media: TakeMedia
    let clips: [TakeClip]

    var id: String { "\(stamp)-\(media)" }
    var date: Date? { CaptureFileName.date(ofStamp: stamp) }
}

/// A file in the Photos library, as the grouping reads it.
struct TakeFile {
    /// The file's name without its extension.
    let fileName: String
    let assetIdentifier: String
    let media: TakeMedia
}

/// Sorts files into takes by name alone. The director names every angle of a
/// take with the same date and time, so nothing else has to be remembered.
/// Stills and clips go by the same rule; they are never mixed in one take.
enum TakeGrouping {
    /// Newest take first, angles in camera-name order. A name seen twice is
    /// one angle: a camera and a director on one iCloud account both keep it.
    static func takes(from files: [TakeFile]) -> [Take] {
        var seen = Set<String>()
        var photos: [String: [TakeClip]] = [:]
        var videos: [String: [TakeClip]] = [:]
        for file in files {
            guard let parts = CaptureFileName.parts(of: file.fileName),
                  seen.insert(file.fileName).inserted else { continue }
            let clip = TakeClip(fileName: file.fileName, cameraName: parts.cameraName,
                                assetIdentifier: file.assetIdentifier)
            switch file.media {
            case .photo: photos[parts.stamp, default: []].append(clip)
            case .video: videos[parts.stamp, default: []].append(clip)
            }
        }
        func takes(_ clipsByStamp: [String: [TakeClip]], _ media: TakeMedia) -> [Take] {
            clipsByStamp.map { Take(stamp: $0.key, media: media, clips: $0.value.sorted { $0.fileName < $1.fileName }) }
        }
        return (takes(videos, .video) + takes(photos, .photo)).sorted { $0.id > $1.id }
    }
}

/// Which takes the list shows. The words are the ones Photos uses.
enum TakeFilter: CaseIterable {
    case all, photos, videos

    var title: String {
        switch self {
        case .all: return NSLocalizedString("All Items", comment: "")
        case .photos: return NSLocalizedString("Photos", comment: "")
        case .videos: return NSLocalizedString("Videos", comment: "")
        }
    }

    func keeps(_ take: Take) -> Bool {
        switch self {
        case .all: return true
        case .photos: return take.media == .photo
        case .videos: return take.media == .video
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

/// Reads takes out of the Photos library. Nothing is copied: a clip or a
/// still is shown from where Photos keeps it.
enum TakeLibrary {
    /// The takes in the album. Walks the library, so call it off the main thread.
    static func takes() -> [Take] {
        var files: [TakeFile] = []
        func read(_ assets: PHFetchResult<PHAsset>) {
            assets.enumerateObjects { asset, _, _ in
                guard let media = TakeMedia(asset.mediaType),
                      let name = PHAssetResource.assetResources(for: asset).first?.originalFilename else { return }
                files.append(TakeFile(fileName: (name as NSString).deletingPathExtension,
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
        return TakeGrouping.takes(from: files)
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

    /// Keeps a stitched video: into Photos and the album, under the file's own name.
    static func save(stitched url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = url.lastPathComponent
            request.addResource(with: .video, fileURL: url, options: options)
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
