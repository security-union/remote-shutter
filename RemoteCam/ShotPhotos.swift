//
//  ShotPhotos.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import Combine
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

/// The stills of one photo shot and how they are arranged. The arranging
/// itself is `ShotArrangement`, the same one a video shot uses.
@MainActor
final class ShotPhotosModel: ObservableObject {
    /// Nil until Photos has been read.
    @Published private(set) var pictures: [ShotPicture]?
    /// How the stills share the frame, on screen and in the stitched picture.
    @Published var arrangement = ShotArrangement()
    /// The angle shown alone, and its still at the screen's full size once that has loaded.
    @Published var alone: Int? { didSet { sharpen() } }
    @Published private(set) var sharp: UIImage?
    private var sharpening: Task<Void, Never>?

    /// The long side of the screen, in points: what a still shown alone is loaded for.
    private static var screenSide: CGFloat { max(UIScreen.main.bounds.width, UIScreen.main.bounds.height) }

    /// Reads every angle at half the screen's size, which is more than its
    /// place in the frame shows. One still alone is read at the full size.
    func load(_ shot: Shot) async {
        let side = Self.screenSide / (shot.clips.count > 1 ? 2 : 1)
        var loaded: [ShotPicture] = []
        for clip in shot.clips {
            guard let image = await ShotLibrary.image(assetIdentifier: clip.assetIdentifier, side: side, fills: false)
            else { continue }
            loaded.append(ShotPicture(cameraName: clip.cameraName, assetIdentifier: clip.assetIdentifier, image: image))
        }
        arrangement = ShotArrangement(aspects: loaded.map(\.aspect))
        pictures = loaded
    }

    private func sharpen() {
        sharpening?.cancel()
        sharp = nil
        guard let alone, let picture = pictures?[alone] else { return }
        sharpening = Task { [weak self] in
            let image = await ShotLibrary.image(
                assetIdentifier: picture.assetIdentifier, side: Self.screenSide, fills: false)
            if !Task.isCancelled { self?.sharp = image }
        }
    }

    /// The stills as arranged, in one picture: laid out in a 4K frame, then
    /// trimmed to the stills. Each still is read at the size of its place in it.
    func stitched() async -> UIImage? {
        guard let pictures, !pictures.isEmpty else { return nil }
        let placed = arrangement.placed(quality: .high)
        var stills: [(image: UIImage, frame: CGRect)] = []
        for index in arrangement.order {
            guard let frame = placed.frames[index],
                  let image = await ShotLibrary.image(
                    assetIdentifier: pictures[index].assetIdentifier,
                    side: max(frame.width, frame.height) / UIScreen.main.scale, fills: false)
            else { return nil }
            stills.append((image, frame))
        }
        return StitchFrames.picture(of: stills, size: placed.size)
    }
}

// MARK: - One photo shot, arranged like a video

/// The stills of one press of the shutter in the frame the player uses for
/// clips (`ShotCanvas`): the same layouts, shapes and angle menu. The menu
/// has one thing more for a still, which is to look at it alone.
struct ShotPhotosView: View {
    let shot: Shot
    @ObservedObject var model: ShotPhotosModel

    var body: some View {
        ZStack {
            if let pictures = model.pictures {
                if pictures.isEmpty {
                    Text(NSLocalizedString("These photos are no longer in Photos.", comment: ""))
                        .foregroundColor(.white.opacity(0.7))
                } else if let alone = model.alone {
                    // Tap it to get every angle back.
                    still(pictures[alone], image: model.sharp ?? pictures[alone].image)
                        .contentShape(Rectangle())
                        .onTapGesture { model.alone = nil }
                        .accessibilityAddTraits(.isButton)
                } else {
                    ShotCanvas(arrangement: $model.arrangement, names: pictures.map(\.cameraName),
                               extraItems: { index in pictures.count > 1 ? [showAlone(index)] : [] },
                               picture: { index in still(pictures[index], image: pictures[index].image) })
                }
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task { await model.load(shot) }
    }

    private func still(_ picture: ShotPicture, image: UIImage) -> some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            AngleLabel(cameraName: picture.cameraName)
        }
    }

    /// The one thing an angle's menu has for a still that it does not have for a clip.
    private func showAlone(_ index: Int) -> UIMenuElement {
        UIAction(title: NSLocalizedString("Show alone", comment: "see one still of a shot by itself"),
                 image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")) { [model] _ in
            model.alone = index
        }
    }
}

// MARK: - UIKit shell

/// Hosts one photo shot. The navigation bar is the player's (`ArrangeBar`):
/// the layout and shape menu, and share, which makes one picture of the
/// stills as arranged and hands it to the system share sheet.
final class ShotPhotosViewController: UIViewController {
    private let shot: Shot
    private let model = ShotPhotosModel()
    private var watching: AnyCancellable?
    /// The pictures made on this screen, by how they were arranged, so
    /// sharing the same thing twice makes and saves it once.
    private var made: [ShotArrangement: URL] = [:]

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
        embedSwiftUIView(ShotPhotosView(shot: shot, model: model))
        watching = Publishers.CombineLatest(model.$arrangement, model.$pictures)
            .sink { [weak self] arrangement, pictures in
                guard let self else { return }
                self.navigationItem.rightBarButtonItems = ArrangeBar.items(
                    arrangement, isEnabled: pictures?.isEmpty == false,
                    onLayout: { [weak self] in self?.model.arrangement.setLayout($0) },
                    onShape: { [weak self] in self?.model.arrangement.setShape($0) },
                    onShare: { [weak self] in self?.share() })
            }
    }

    /// Makes the one picture, keeps it in Photos and opens the share sheet.
    private func share() {
        let arrangement = model.arrangement
        Task {
            guard let url = await picture(arranged: arrangement) else { return showFailure() }
            let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            share.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItems?.first
            present(share, animated: true)
        }
    }

    private func picture(arranged arrangement: ShotArrangement) async -> URL? {
        if let url = made[arrangement] { return url }
        guard let picture = await model.stitched(),
              let data = picture.jpegData(compressionQuality: 0.9) else { return nil }
        // Its own folder: the file keeps the shot's name however it is arranged.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent(CaptureFileName.stitched(stamp: shot.stamp) + ".jpg")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url)
        } catch {
            return nil
        }
        // The picture exists either way: one Photos would not keep is still shared.
        do {
            try await ShotLibrary.save(stitched: url, as: .photo)
        } catch {
            logWarning("library: the stitched picture was not saved to Photos: \(error)")
        }
        made[arrangement] = url
        return url
    }

    private func showFailure() {
        let alert = UIAlertController(
            title: NSLocalizedString("The picture could not be made.", comment: ""), message: nil,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .default))
        present(alert, animated: true)
    }
}
