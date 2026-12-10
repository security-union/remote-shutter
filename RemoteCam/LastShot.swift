//
//  LastShot.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import Photos
import UIKit

/// Keeps up with the newest shot in the library, for the thumbnail beside
/// the director's shutter. Photos says when it changed; nothing is polled.
final class LastShotWatcher: NSObject, PHPhotoLibraryChangeObserver {
    /// The newest shot, once Photos has been read. Main thread only.
    private(set) var shot: Shot?
    /// Called on the main thread with the newest shot's picture, or nil when there is none.
    private let onChange: (UIImage?) -> Void
    private var reading: Task<Void, Never>?

    /// The thumbnail's side, in points.
    static let side: CGFloat = 44

    init(onChange: @escaping (UIImage?) -> Void) {
        self.onChange = onChange
        super.init()
    }

    deinit {
        reading?.cancel()
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    func start() {
        PHPhotoLibrary.shared().register(self)
        reload()
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in self?.reload() }
    }

    /// Reads the newest shot. A shot lands one file at a time, one per
    /// camera, so the read waits for the changes to settle. It never asks for
    /// access to Photos: saving the first shot does that.
    private func reload() {
        reading?.cancel()
        reading = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard !Task.isCancelled, status == .authorized || status == .limited else { return }
            let newest = await Task.detached { ShotLibrary.shots().first }.value
            guard let self, !Task.isCancelled, newest != self.shot else { return }
            let shown = self.shot?.clips.first?.assetIdentifier
            self.shot = newest
            guard let first = newest?.clips.first else { return self.onChange(nil) }
            // More angles of the same shot arriving do not change its picture.
            guard first.assetIdentifier != shown else { return }
            let image = await ShotLibrary.image(assetIdentifier: first.assetIdentifier, side: Self.side, fills: true)
            if !Task.isCancelled { self.onChange(image) }
        }
    }
}
