//
//  TakesView.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import Photos
import Combine
import SwiftUI
import UIKit

// MARK: - The list of takes

/// Every take in the "Remote Shutter" album, newest first.
struct TakesView: View {
    let onOpen: (Take) -> Void

    /// Nil until the library has been read.
    @State private var takes: [Take]?
    @State private var canReadPhotos = true

    var body: some View {
        ZStack {
            AppTheme.backgroundGradient.ignoresSafeArea()
            if !canReadPhotos {
                message(icon: "photo.on.rectangle.angled",
                        title: NSLocalizedString("Takes live in Photos", comment: ""),
                        detail: NSLocalizedString("Allow access to Photos to watch them here.", comment: ""),
                        action: (NSLocalizedString("Open Settings", comment: ""), PermissionManager.shared.openAppSettings))
            } else if let takes {
                if takes.isEmpty {
                    message(icon: "square.grid.2x2",
                            title: NSLocalizedString("No takes yet", comment: ""),
                            detail: NSLocalizedString("Record with a director and its cameras. Every angle shows up here, in sync.", comment: ""),
                            action: nil)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(takes) { take in
                                Button(action: { onOpen(take) }, label: { TakeRow(take: take) })
                                    .buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                    }
                }
            } else {
                ProgressView()
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        canReadPhotos = status == .authorized || status == .limited
        guard canReadPhotos else { return }
        takes = await Task.detached { TakeLibrary.takes() }.value
    }

    private func message(icon: String, title: String, detail: String,
                         action: (title: String, run: () -> Void)?) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 44, weight: .light))
                .foregroundColor(AppTheme.accent)
            Text(title).font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            if let action {
                Button(action.title, action: action.run)
                    .font(.headline)
                    .foregroundColor(AppTheme.accent)
                    .padding(.top, 8)
            }
        }
        .padding(32)
    }
}

private struct TakeRow: View {
    let take: Take
    @State private var thumbnail: UIImage?

    private static let side: CGFloat = 72

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Color.black
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                }
            }
            .frame(width: Self.side, height: Self.side)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundColor(.primary)
                Text(angles).font(.subheadline).foregroundColor(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.body.weight(.semibold))
                .foregroundColor(AppTheme.accent.opacity(0.6))
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(AppTheme.glassBorder, lineWidth: 0.5))
        )
        .task {
            guard let first = take.clips.first else { return }
            thumbnail = await TakeLibrary.thumbnail(assetIdentifier: first.assetIdentifier, side: Self.side)
        }
    }

    private var title: String {
        take.date.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .medium) } ?? take.stamp
    }

    private var angles: String {
        take.clips.count == 1
            ? NSLocalizedString("1 angle", comment: "")
            : String(format: NSLocalizedString("%d angles", comment: ""), take.clips.count)
    }
}

// MARK: - One take, every angle in step

struct TakePlayerView: View {
    let take: Take
    @ObservedObject var model: TakePlayerModel

    @State private var resumeAfterScrub = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if model.isLoading {
                    ProgressView().tint(.white)
                } else if model.tiles.isEmpty {
                    Text(NSLocalizedString("These clips are no longer in Photos.", comment: ""))
                        .foregroundColor(.white.opacity(0.7))
                } else {
                    GeometryReader { geometry in canvas(in: geometry.size) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            controls
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task { await model.load(take) }
        .onDisappear { model.pause() }
    }

    /// The stitched video's frame, as large as fits, with every angle where
    /// the video will have it.
    private func canvas(in size: CGSize) -> some View {
        let video = model.video
        let canvas = AVMakeRect(aspectRatio: video.size, insideRect: CGRect(origin: .zero, size: size)).size
        let scale = canvas.width / max(video.size.width, 1)
        return ZStack(alignment: .topLeading) {
            ForEach(model.tiles.indices, id: \.self) { index in
                let frame = (video.frames[index] ?? .zero).applying(CGAffineTransform(scaleX: scale, y: scale))
                tileView(index)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
            }
        }
        .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
        .background(Color(white: 0.06))
        .position(x: size.width / 2, y: size.height / 2)
    }

    private func tileView(_ index: Int) -> some View {
        let tile = model.tiles[index]
        return ZStack(alignment: .bottomLeading) {
            Color.black
            PlayerLayerView(player: tile.player)
                .opacity(model.hasPicture(index) ? 1 : 0)
            HStack(spacing: 6) {
                if model.audibleIndex == index {
                    Image(systemName: "speaker.wave.2.fill")
                }
                Text(tile.cameraName).lineLimit(1)
                if !tile.isSynced {
                    Text(NSLocalizedString("Not synced", comment: "")).lineLimit(1)
                        .foregroundColor(AppTheme.accent)
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.black.opacity(0.55)))
            .padding(6)
        }
        .clipped()
        .overlay(tileMenu(index))
    }

    /// Tapping an angle opens the system menu for its place in the frame.
    private func tileMenu(_ index: Int) -> some View {
        let place = model.order.firstIndex(of: index) ?? 0
        return Menu {
            if model.tiles.count > 1 {
                Section(NSLocalizedString("Show here", comment: "")) {
                    ForEach(model.tiles.indices, id: \.self) { other in
                        Button(action: { model.show(other, inPlace: place) }, label: {
                            if other == index {
                                Label(model.tiles[other].cameraName, systemImage: "checkmark")
                            } else {
                                Text(model.tiles[other].cameraName)
                            }
                        })
                    }
                }
            }
            Button(action: { model.audibleIndex = index }, label: {
                Label(NSLocalizedString("Use this sound", comment: ""), systemImage: "speaker.wave.2")
            })
            if model.tiles.count > 1 {
                Button(action: { model.makeHero(place: place) }, label: {
                    Label(NSLocalizedString("Make hero", comment: ""), systemImage: "star")
                })
            }
        } label: {
            Color.clear.contentShape(Rectangle())
        }
        .accessibilityLabel(model.tiles[index].cameraName)
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button(action: { model.isPlaying ? model.pause() : model.play() }, label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title2)
                    .frame(width: 44, height: 44)
            })
            .accessibilityLabel(NSLocalizedString(model.isPlaying ? "Pause" : "Play", comment: ""))
            Text(Self.clock(model.position))
            Slider(value: Binding(get: { model.position }, set: { model.scrub(to: $0) }),
                   in: 0...max(model.duration, 0.01),
                   onEditingChanged: { editing in
                       if editing {
                           resumeAfterScrub = model.isPlaying
                       } else if resumeAfterScrub {
                           model.play()
                       }
                   })
                .tint(AppTheme.accent)
            Text(Self.clock(model.duration))
        }
        .font(.caption.monospacedDigit())
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .disabled(model.isLoading || model.tiles.isEmpty)
    }

    private static func clock(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

private struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        // swiftlint:disable:next force_cast
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}

// MARK: - UIKit shell

/// Hosts the takes list and pushes the player for the take that is picked.
final class TakesViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.title = NSLocalizedString("Takes", comment: "")
        embedSwiftUIView(TakesView(onOpen: { [weak self] take in self?.open(take) }))
    }

    private func open(_ take: Take) {
        navigationController?.pushViewController(TakePlayerViewController(take: take), animated: true)
    }
}

/// Hosts one take's player. Everything around the picture is the system's
/// own: the navigation bar's share button, the menu next to it for the
/// layout and the shape, and the share sheet.
final class TakePlayerViewController: UIViewController {
    private let take: Take
    private let model = TakePlayerModel()
    private var watching: AnyCancellable?
    private var stitching: Task<Void, Never>?

    init(take: Take) {
        self.take = take
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.title = take.date.map {
            DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short)
        }
        embedSwiftUIView(TakePlayerView(take: take, model: model))
        watching = Publishers.CombineLatest3(model.$layout, model.$shape, model.$tiles)
            .sink { [weak self] layout, shape, tiles in
                self?.showBars(layout: layout, shape: shape, canShare: !tiles.isEmpty)
            }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stitching?.cancel()
    }

    /// The navigation bar's two buttons: one menu holding the layout and the
    /// shape, and share, which is a spinner while the video is being made.
    private func showBars(layout: StitchLayout, shape: StitchShape, canShare: Bool) {
        let layouts = StitchLayout.allCases.map { choice in
            UIAction(title: choice.title, state: choice == layout ? .on : .off) { [weak self] _ in
                self?.model.setLayout(choice)
            }
        }
        let shapes = StitchShape.allCases.map { choice in
            UIAction(title: choice.title, state: choice == shape ? .on : .off) { [weak self] _ in
                self?.model.setShape(choice)
            }
        }
        let arrange = UIBarButtonItem(
            title: NSLocalizedString("Layout", comment: ""), image: UIImage(systemName: "square.grid.2x2"),
            primaryAction: nil,
            menu: UIMenu(children: [
                UIMenu(title: NSLocalizedString("Layout", comment: ""), options: .displayInline, children: layouts),
                UIMenu(title: NSLocalizedString("Shape", comment: ""), options: .displayInline, children: shapes),
            ]))
        arrange.isEnabled = canShare && stitching == nil

        let share: UIBarButtonItem
        if stitching != nil {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            share = UIBarButtonItem(customView: spinner)
        } else {
            share = UIBarButtonItem(barButtonSystemItem: .action, target: self, action: #selector(shareTapped))
            share.isEnabled = canShare
        }
        // The first is the outermost: share sits at the edge.
        navigationItem.rightBarButtonItems = [share, arrange]
    }

    private func showBars() {
        showBars(layout: model.layout, shape: model.shape, canShare: !model.tiles.isEmpty)
    }

    /// Stitches the take as arranged, keeps the video in Photos and hands it
    /// to the system share sheet.
    @objc private func shareTapped() {
        guard stitching == nil else { return }
        model.pause()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(CaptureFileName.stitched(stamp: take.stamp) + ".mov")
        stitching = Task { [weak self, model] in
            var failed = false
            do {
                try await model.export(to: url)
                try await TakeLibrary.save(stitched: url)
            } catch {
                failed = !(error is CancellationError)
            }
            guard let self, !Task.isCancelled else { return }
            self.stitching = nil
            self.showBars()
            if failed {
                let alert = UIAlertController(
                    title: NSLocalizedString("The video could not be made.", comment: ""), message: nil,
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .default))
                self.present(alert, animated: true)
            } else {
                let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                sheet.popoverPresentationController?.barButtonItem = self.navigationItem.rightBarButtonItems?.first
                self.present(sheet, animated: true)
            }
        }
        showBars()
    }
}
