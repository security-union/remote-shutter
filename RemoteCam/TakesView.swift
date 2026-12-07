//
//  TakesView.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import Photos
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

    @StateObject private var model = TakePlayerModel()
    /// The angle shown full size, if any.
    @State private var enlarged: String?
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
                    GeometryReader { geometry in grid(in: geometry.size) }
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

    private func grid(in size: CGSize) -> some View {
        let shown = model.tiles.indices.filter { enlarged == nil || model.tiles[$0].id == enlarged }
        // Laid out for the shape the clips have: phones held upright sit side by side.
        let aspect = shown.map { model.tiles[$0].aspect }.reduce(0, +) / CGFloat(max(shown.count, 1))
        let columns = TakeGrid.columns(for: shown.count, in: size, tileAspect: aspect)
        let rows = Int((Double(shown.count) / Double(columns)).rounded(.up))
        let spacing: CGFloat = 2
        let tile = CGSize(width: (size.width - spacing * CGFloat(columns - 1)) / CGFloat(columns),
                          height: (size.height - spacing * CGFloat(rows - 1)) / CGFloat(rows))
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(tile.width), spacing: spacing), count: columns),
                         spacing: spacing) {
            ForEach(shown, id: \.self) { index in
                tileView(index).frame(width: tile.width, height: tile.height)
            }
        }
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
                Text(tile.cameraName)
                if !tile.isSynced {
                    Text(NSLocalizedString("Not synced", comment: ""))
                        .foregroundColor(AppTheme.accent)
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.black.opacity(0.55)))
            .padding(8)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // The angle you look at is the one you hear.
            model.audibleIndex = index
            enlarged = enlarged == nil && model.tiles.count > 1 ? tile.id : nil
        }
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

/// How many columns show `count` angles largest in a given space.
enum TakeGrid {
    static func columns(for count: Int, in size: CGSize, tileAspect: CGFloat) -> Int {
        guard count > 1, size.width > 0, size.height > 0, tileAspect > 0 else { return 1 }
        func pictureWidth(_ columns: Int) -> CGFloat {
            let rows = (CGFloat(count) / CGFloat(columns)).rounded(.up)
            return min(size.width / CGFloat(columns), size.height / rows * tileAspect)
        }
        return (1...count).max { pictureWidth($0) < pictureWidth($1) } ?? 1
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
        let player = UIHostingController(rootView: TakePlayerView(take: take))
        player.navigationItem.largeTitleDisplayMode = .never
        player.navigationItem.title = take.date.map {
            DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short)
        }
        navigationController?.pushViewController(player, animated: true)
    }
}
