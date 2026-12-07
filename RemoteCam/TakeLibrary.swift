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

/// One camera's clip of a take, as it sits in the Photos library.
struct TakeClip: Identifiable, Equatable {
    /// The file's name without its extension (`CaptureFileName`).
    let fileName: String
    let cameraName: String
    /// The Photos asset that holds the clip.
    let assetIdentifier: String

    var id: String { fileName }
}

/// Every angle of one press of the record button.
struct Take: Identifiable, Equatable {
    /// The date and time in the clips' names: the part they all share.
    let stamp: String
    let clips: [TakeClip]

    var id: String { stamp }
    var date: Date? { CaptureFileName.date(ofStamp: stamp) }
}

/// Sorts clips into takes by name alone. The director names every angle of a
/// take with the same date and time, so nothing else has to be remembered.
enum TakeGrouping {
    /// Newest take first, angles in camera-name order. A name seen twice is
    /// one clip: a camera and a director on one iCloud account both keep it.
    static func takes(from files: [(fileName: String, assetIdentifier: String)]) -> [Take] {
        var seen = Set<String>()
        var clipsByStamp: [String: [TakeClip]] = [:]
        for file in files {
            guard let parts = CaptureFileName.parts(of: file.fileName),
                  seen.insert(file.fileName).inserted else { continue }
            clipsByStamp[parts.stamp, default: []].append(
                TakeClip(fileName: file.fileName, cameraName: parts.cameraName,
                         assetIdentifier: file.assetIdentifier))
        }
        return clipsByStamp
            .map { Take(stamp: $0.key, clips: $0.value.sorted { $0.fileName < $1.fileName }) }
            .sorted { $0.stamp > $1.stamp }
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

/// Reads takes out of the Photos library. Nothing is copied: a clip is
/// played from where Photos keeps it.
enum TakeLibrary {
    /// The takes in the album. Walks the library, so call it off the main thread.
    static func takes() -> [Take] {
        var files: [(fileName: String, assetIdentifier: String)] = []
        func read(_ assets: PHFetchResult<PHAsset>) {
            assets.enumerateObjects { asset, _, _ in
                guard let name = PHAssetResource.assetResources(for: asset).first?.originalFilename else { return }
                files.append(((name as NSString).deletingPathExtension, asset.localIdentifier))
            }
        }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited {
            // No albums with access to selected photos only. What the app
            // can see is what it saved and what the user picked: read it all.
            read(PHAsset.fetchAssets(with: .video, options: nil))
        } else {
            let videos = PHFetchOptions()
            videos.predicate = NSPredicate(format: "mediaType = %d", PHAssetMediaType.video.rawValue)
            for album in RemoteShutterAlbum.albums() { read(PHAsset.fetchAssets(in: album, options: videos)) }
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

    /// A still of the clip for a list row.
    static func thumbnail(assetIdentifier: String, side: CGFloat) async -> UIImage? {
        guard let asset = asset(assetIdentifier) else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let pixels = side * UIScreen.main.scale
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: pixels, height: pixels),
                contentMode: .aspectFill, options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    private static func asset(_ identifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
    }
}
