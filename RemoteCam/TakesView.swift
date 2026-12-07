//
//  TakesView.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import Photos
import PhotosUI
import Combine
import SwiftUI
import TipKit
import UIKit

// MARK: - The list of takes

/// Every take in the "Remote Shutter" album, newest first.
struct TakesView: View {
    let onOpen: (Take) -> Void
    /// Opens the system's picker for which photos the app may see, then
    /// calls back when it closes.
    let onManageAccess: (@escaping () -> Void) -> Void

    /// Nil until the library has been read.
    @State private var takes: [Take]?
    @State private var canReadPhotos = true
    /// The app may see only the photos the user selected.
    @State private var seesSelectedOnly = false

    var body: some View {
        ZStack {
            AppTheme.backgroundGradient.ignoresSafeArea()
            VStack(spacing: 0) {
                if seesSelectedOnly { selectedOnlyNotice }
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await reload() }
    }

    /// Says why takes may be missing and offers the system's picker to add more.
    private var selectedOnlyNotice: some View {
        HStack(spacing: 12) {
            Text(NSLocalizedString("Remote Shutter can only see the videos you selected.", comment: ""))
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(NSLocalizedString("Manage", comment: "")) {
                onManageAccess { Task { await reload() } }
            }
            .font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    @ViewBuilder private var content: some View {
        Group {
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
    }

    private func reload() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        canReadPhotos = status == .authorized || status == .limited
        seesSelectedOnly = status == .limited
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

// MARK: - What Takes is, shown once

/// The sheet a first visit to Takes opens with: what the feature is, in
/// three lines and one button. The "?" on the list brings it back.
struct TakesWelcomeView: View {
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Text(NSLocalizedString("Takes", comment: ""))
                        .font(.largeTitle.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                        .padding(.bottom, 12)
                    point("square.grid.2x2.fill",
                          NSLocalizedString("Every angle, in sync", comment: ""),
                          NSLocalizedString("One press records on every camera. Each take shows up here with all its angles.", comment: ""))
                    point("play.rectangle.fill",
                          NSLocalizedString("Watch them together", comment: ""),
                          NSLocalizedString("Tap an angle to swap it, hear it or make it the hero.", comment: ""))
                    point("square.and.arrow.up.fill",
                          NSLocalizedString("Share one video", comment: ""),
                          NSLocalizedString("All the angles in one video.", comment: ""))
                    point("photo.on.rectangle.angled",
                          NSLocalizedString("Kept in Photos", comment: ""),
                          NSLocalizedString("Everything you shoot and every video you share is saved to the Remote Shutter album.", comment: ""))
                }
                .padding(.horizontal, 32)
            }
            Button(action: onContinue, label: {
                Text(NSLocalizedString("Continue", comment: "")).frame(maxWidth: .infinity)
            })
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.horizontal, 32)
            .padding(.vertical, 20)
        }
    }

    private func point(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: icon)
                .font(.title)
                .foregroundColor(.accentColor)
                .frame(width: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundColor(.secondary)
            }
        }
    }
}

// MARK: - The tip on the player

/// The system's tips, where the phone has them (iOS 17).
enum TakesTips {
    static func configure() {
        if #available(iOS 17.0, *) { try? Tips.configure() }
    }

    /// The angle menu has been used: its tip has done its job.
    static func angleMenuUsed() {
        if #available(iOS 17.0, *) { AngleTip().invalidate(reason: .actionPerformed) }
    }
}

/// Shown once, pointing at an angle: the one thing on the player that is not visible.
@available(iOS 17.0, *)
private struct AngleTip: Tip {
    var title: Text { Text(NSLocalizedString("Tap an angle", comment: "")) }
    var message: Text? {
        Text(NSLocalizedString("Swap it with another camera, use its sound or make it the hero.", comment: ""))
    }
    var image: Image? { Image(systemName: "hand.tap") }
    var options: [TipOption] { Tips.MaxDisplayCount(1) }
}

private struct AngleTipModifier: ViewModifier {
    let shows: Bool

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *), shows {
            content.popoverTip(AngleTip())
        } else {
            content
        }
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
        // The tip points at the first angle, where there is more than one to arrange.
        .modifier(AngleTipModifier(shows: model.tiles.count > 1 && model.order.first == index))
    }

    /// Tapping an angle opens the system menu for its place in the frame.
    private func tileMenu(_ index: Int) -> some View {
        let place = model.order.firstIndex(of: index) ?? 0
        return Menu {
            if model.tiles.count > 1 {
                Section(NSLocalizedString("Show here", comment: "")) {
                    ForEach(model.tiles.indices, id: \.self) { other in
                        Button(action: { TakesTips.angleMenuUsed(); model.show(other, inPlace: place) }, label: {
                            if other == index {
                                Label(model.tiles[other].cameraName, systemImage: "checkmark")
                            } else {
                                Text(model.tiles[other].cameraName)
                            }
                        })
                    }
                }
            }
            Button(action: { TakesTips.angleMenuUsed(); model.audibleIndex = index }, label: {
                Label(NSLocalizedString("Use this sound", comment: ""), systemImage: "speaker.wave.2")
            })
            if model.tiles.count > 1 {
                Button(action: { TakesTips.angleMenuUsed(); model.makeHero(place: place) }, label: {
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
/// A first visit opens with what Takes is; the "?" brings that back.
final class TakesViewController: UIViewController {
    private static let welcomedKey = "takes.welcomed"

    override func viewDidLoad() {
        super.viewDidLoad()
        TakesTips.configure()
        navigationItem.title = NSLocalizedString("Takes", comment: "")
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "questionmark.circle"), style: .plain,
            target: self, action: #selector(showWelcome))
        embedSwiftUIView(TakesView(
            onOpen: { [weak self] take in self?.open(take) },
            onManageAccess: { [weak self] done in
                guard let self else { return }
                PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: self) { _ in
                    DispatchQueue.main.async(execute: done)
                }
            }))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !UserDefaults.standard.bool(forKey: Self.welcomedKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.welcomedKey)
        showWelcome()
    }

    @objc private func showWelcome() {
        let welcome = UIHostingController(rootView: TakesWelcomeView(onContinue: { [weak self] in
            self?.dismiss(animated: true)
        }))
        welcome.modalPresentationStyle = .pageSheet
        present(welcome, animated: true)
    }

    private func open(_ take: Take) {
        navigationController?.pushViewController(TakePlayerViewController(take: take), animated: true)
    }
}

/// Hosts one take's player. Everything around the picture is the system's
/// own: the navigation bar's share button, the menu next to it for the
/// layout and the shape, the sheet that makes the video and the share sheet.
final class TakePlayerViewController: UIViewController {
    private let take: Take
    private let model = TakePlayerModel()
    private var watching: AnyCancellable?
    /// The videos made on this screen, by what went into them, so sharing
    /// the same thing twice renders it once.
    private var made: [TakePlayerModel.Stitch: URL] = [:]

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

    /// The navigation bar's two buttons: one menu holding the layout and the
    /// shape, and share.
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
        arrange.isEnabled = canShare
        let share = UIBarButtonItem(barButtonSystemItem: .action, target: self, action: #selector(shareTapped))
        share.isEnabled = canShare
        // The first is the outermost: share sits at the edge.
        navigationItem.rightBarButtonItems = [share, arrange]
    }

    /// Opens the sheet that makes the video. When it has one, the system
    /// share sheet takes over.
    @objc private func shareTapped() {
        model.pause()
        let sheet = TakeShareController(
            model: model, stamp: take.stamp,
            made: { [weak self] in self?.made[$0] },
            onReady: { [weak self] stitch, url in
                guard let self else { return }
                self.made[stitch] = url
                self.dismiss(animated: true) {
                    let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                    share.popoverPresentationController?.barButtonItem = self.navigationItem.rightBarButtonItems?.first
                    self.present(share, animated: true)
                }
            })
        let navigation = UINavigationController(rootViewController: sheet)
        navigation.sheetPresentationController?.detents = [.medium()]
        present(navigation, animated: true)
    }
}

/// The sheet between "share" and the share sheet: pick how sharp the video
/// is, start the render, watch it get there, or cancel it. All of it is the
/// system's own controls.
final class TakeShareController: UIViewController {
    private let model: TakePlayerModel
    private let stamp: String
    private let made: (TakePlayerModel.Stitch) -> URL?
    private let onReady: (TakePlayerModel.Stitch, URL) -> Void

    private let qualities = StitchQuality.allCases
    private lazy var quality = UISegmentedControl(items: qualities.map(\.title))
    private let details = UILabel()
    private lazy var start = UIButton(configuration: .filled(), primaryAction: UIAction { [weak self] _ in self?.make() })
    private let bar = UIProgressView(progressViewStyle: .default)
    private let percent = UILabel()
    private let timeLeft = UILabel()
    private let keepOpen = UILabel()

    private var rendering: Task<Void, Never>?
    private var began = Date()
    private var background = UIBackgroundTaskIdentifier.invalid

    init(model: TakePlayerModel, stamp: String,
         made: @escaping (TakePlayerModel.Stitch) -> URL?,
         onReady: @escaping (TakePlayerModel.Stitch, URL) -> Void) {
        self.model = model
        self.stamp = stamp
        self.made = made
        self.onReady = onReady
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.title = NSLocalizedString("Share video", comment: "")
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.cancel() })

        quality.selectedSegmentIndex = qualities.firstIndex(of: .standard) ?? 0
        // 4K has nothing to add to clips that are 1080p or less.
        if let high = qualities.firstIndex(of: .high) {
            quality.setEnabled(model.hasDetailBeyond1080p, forSegmentAt: high)
        }
        quality.addAction(UIAction { [weak self] _ in self?.showChoice() }, for: .valueChanged)
        for label in [details, percent, timeLeft, keepOpen] {
            label.numberOfLines = 0
            label.textAlignment = .center
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = .secondaryLabel
            label.adjustsFontForContentSizeCategory = true
        }
        percent.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .title2).pointSize, weight: .semibold)
        percent.textColor = .label
        keepOpen.text = NSLocalizedString("Keep Remote Shutter open.", comment: "")
        start.configuration?.buttonSize = .large

        let stack = UIStackView(arrangedSubviews: [quality, details, start, percent, bar, timeLeft, keepOpen])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let margins = view.layoutMarginsGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        ])
        showMaking(false)
        showChoice()
    }

    private var chosen: StitchQuality { qualities[max(quality.selectedSegmentIndex, 0)] }

    /// What the chosen quality gives: the picture's size, the video's
    /// length and roughly how big the file is.
    private func showChoice() {
        let size = model.videoSize(quality: chosen)
        let seconds = model.stitchedSeconds
        let length = String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
        let bytes = ByteCountFormatter.string(
            fromByteCount: StitchFrames.estimatedBytes(size: size, seconds: seconds), countStyle: .file)
        details.text = "\(Int(size.width)) × \(Int(size.height)) · \(length)\n"
            + String(format: NSLocalizedString("About %@", comment: "an approximate file size"), bytes)
        // A video already made this way is shared as it is.
        start.configuration?.title = made(model.stitch(quality: chosen)) != nil
            ? NSLocalizedString("Share", comment: "") : NSLocalizedString("Make video", comment: "")
    }

    private func showMaking(_ making: Bool) {
        for view in [quality, details, start] { view.isHidden = making }
        for view in [percent, bar, timeLeft, keepOpen] { view.isHidden = !making }
        navigationItem.title = NSLocalizedString(making ? "Making video…" : "Share video", comment: "")
        // A render is not dropped by a stray swipe.
        isModalInPresentation = making
    }

    private func make() {
        let stitch = model.stitch(quality: chosen)
        if let url = made(stitch) { return onReady(stitch, url) }
        guard rendering == nil else { return }
        // Its own folder: the file keeps the take's name whatever the quality.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(CaptureFileName.stitched(stamp: stamp) + ".mov")

        began = Date()
        show(progress: 0)
        showMaking(true)
        // The screen stays on, and a render the user walks away from gets
        // the time the system allows before it is stopped.
        UIApplication.shared.isIdleTimerDisabled = true
        background = UIApplication.shared.beginBackgroundTask(withName: "Stitch a take") { [weak self] in
            self?.rendering?.cancel()
        }
        rendering = Task { [weak self, model] in
            var failed = false
            do {
                try await model.export(to: url, quality: stitch.quality) { progress in
                    Task { @MainActor in self?.show(progress: progress) }
                }
                // The video exists either way: one Photos would not keep is still shared.
                do {
                    try await TakeLibrary.save(stitched: url)
                } catch {
                    logWarning("takes: the stitched video was not saved to Photos: \(error)")
                }
            } catch {
                failed = true
            }
            guard let self else { return }
            let cancelled = Task.isCancelled
            self.finish()
            if cancelled { return }
            if failed { self.showFailure() } else { self.onReady(stitch, url) }
        }
    }

    private func show(progress: Double) {
        guard rendering != nil || progress == 0 else { return }
        bar.setProgress(Float(progress), animated: progress > 0)
        percent.text = NumberFormatter.localizedString(from: NSNumber(value: progress), number: .percent)
        let left = StitchFrames.secondsLeft(elapsed: Date().timeIntervalSince(began), progress: progress)
        timeLeft.text = left.flatMap { Self.remaining.string(from: max($0.rounded(.up), 1)) } ?? " "
    }

    /// "About 20 seconds remaining", in the system's words.
    private static let remaining: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.minute, .second]
        formatter.maximumUnitCount = 1
        formatter.includesApproximationPhrase = true
        formatter.includesTimeRemainingPhrase = true
        return formatter
    }()

    private func finish() {
        rendering = nil
        UIApplication.shared.isIdleTimerDisabled = false
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
        showMaking(false)
        showChoice()
    }

    private func showFailure() {
        let alert = UIAlertController(
            title: NSLocalizedString("The video could not be made.", comment: ""), message: nil,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .default))
        present(alert, animated: true)
    }

    /// Stops a render in progress, which leaves nothing behind, and closes the sheet.
    private func cancel() {
        rendering?.cancel()
        presentingViewController?.dismiss(animated: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        rendering?.cancel()
    }
}
