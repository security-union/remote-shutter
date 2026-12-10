//
//  ShotPhotos.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import SwiftUI
import UIKit

/// One camera's still of a photo shot, read out of Photos.
struct ShotPicture {
    let cameraName: String
    let assetIdentifier: String
    let image: UIImage

    /// Width over height, as the still is shown.
    var aspect: CGFloat { image.size.width / max(image.size.height, 1) }
}

// MARK: - One photo shot, every angle side by side

/// The stills of one press of the shutter, arranged the way the player
/// arranges clips. Tap one to see it alone; tap it again for all of them.
struct ShotPhotosView: View {
    let shot: Shot

    /// Nil until Photos has been read.
    @State private var pictures: [ShotPicture]?
    /// The angle shown alone, and its still at the screen's full size once that has loaded.
    @State private var alone: Int?
    @State private var sharp: UIImage?

    /// The long side of the screen, in points: what a still shown alone is loaded for.
    private static var screenSide: CGFloat { max(UIScreen.main.bounds.width, UIScreen.main.bounds.height) }

    var body: some View {
        ZStack {
            if let pictures {
                if pictures.isEmpty {
                    Text(NSLocalizedString("These photos are no longer in Photos.", comment: ""))
                        .foregroundColor(.white.opacity(0.7))
                } else {
                    GeometryReader { geometry in canvas(pictures, in: geometry.size) }
                }
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task { await load() }
        .task(id: alone) { await sharpen() }
    }

    /// Every still where the grid puts it, or the one that was tapped filling the screen.
    private func canvas(_ pictures: [ShotPicture], in size: CGSize) -> some View {
        let shown = alone.map { [$0] } ?? Array(pictures.indices)
        let frames = StitchFrames.frames(aspects: shown.map { pictures[$0].aspect }, layout: .grid, in: size)
        return ZStack(alignment: .topLeading) {
            ForEach(Array(zip(shown, frames)), id: \.0) { index, frame in
                tile(pictures[index], image: alone == index ? sharp ?? pictures[index].image : pictures[index].image)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .onTapGesture {
                        guard pictures.count > 1 else { return }
                        withAnimation(.easeInOut(duration: 0.25)) { alone = alone == nil ? index : nil }
                    }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func tile(_ picture: ShotPicture, image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(AngleLabel(cameraName: picture.cameraName), alignment: .bottomLeading)
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(picture.cameraName)
            .accessibilityAddTraits(.isImage)
    }

    /// Reads every angle at half the screen's size, which is more than a
    /// tile shows. One still alone is read at the full size.
    private func load() async {
        let side = Self.screenSide / (shot.clips.count > 1 ? 2 : 1)
        var loaded: [ShotPicture] = []
        for clip in shot.clips {
            guard let image = await ShotLibrary.image(assetIdentifier: clip.assetIdentifier, side: side, fills: false)
            else { continue }
            loaded.append(ShotPicture(cameraName: clip.cameraName, assetIdentifier: clip.assetIdentifier, image: image))
        }
        pictures = loaded
    }

    /// Loads the still that is shown alone at the screen's full size.
    private func sharpen() async {
        sharp = nil
        guard let alone, let picture = pictures?[alone] else { return }
        let image = await ShotLibrary.image(
            assetIdentifier: picture.assetIdentifier, side: Self.screenSide, fills: false)
        if !Task.isCancelled { sharp = image }
    }
}

// MARK: - UIKit shell

/// Hosts one photo shot's stills.
final class ShotPhotosViewController: UIViewController {
    private let shot: Shot

    init(shot: Shot) {
        self.shot = shot
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.title = shot.date.map {
            DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short)
        }
        embedSwiftUIView(ShotPhotosView(shot: shot))
    }
}
