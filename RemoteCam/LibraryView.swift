//
//  LibraryView.swift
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

// MARK: - The grid of shots

/// What the list is filtered to. The navigation bar's menu sets it and the grid reads it.
final class LibraryFilterModel: ObservableObject {
    @Published var filter = ShotFilter.all
}

/// Every shot in the "Remote Shutter" album, newest first, as a grid of
/// squares the way Photos shows an album.
struct LibraryView: View {
    @ObservedObject var filtering: LibraryFilterModel
    let onOpen: (Shot) -> Void
    /// Opens the system's picker for which photos the app may see, then
    /// calls back when it closes.
    let onManageAccess: (@escaping () -> Void) -> Void

    /// Nil until the library has been read.
    @State private var shots: [Shot]?
    @State private var canReadPhotos = true
    /// The app may see only the photos the user selected.
    @State private var seesSelectedOnly = false

    /// The gap between two squares, as in Photos.
    private static let gap: CGFloat = 2
    /// Three squares across the narrowest iPhone, more where there is room.
    private static let columns = [GridItem(.adaptive(minimum: 104), spacing: gap)]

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

    /// Says why shots may be missing and offers the system's picker to add more.
    private var selectedOnlyNotice: some View {
        HStack(spacing: 12) {
            Text(NSLocalizedString("Remote Shutter can only see the photos and videos you selected.", comment: ""))
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(NSLocalizedString("Manage", comment: "")) {
                onManageAccess { Task { await reload() } }
            }
            .font(.footnote.weight(.semibold))
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    @ViewBuilder private var content: some View {
        if !canReadPhotos {
            message(icon: "photo.on.rectangle.angled",
                    title: NSLocalizedString("Your shots live in Photos", comment: ""),
                    detail: NSLocalizedString("Allow access to Photos to watch them here.", comment: ""),
                    action: (NSLocalizedString("Open Settings", comment: ""), PermissionManager.shared.openAppSettings))
        } else if let shots {
            let shown = shots.filter(filtering.filter.keeps)
            if shots.isEmpty {
                message(icon: "square.grid.2x2",
                        title: NSLocalizedString("No shots yet", comment: ""),
                        detail: NSLocalizedString("Shoot with a director and its cameras. Every angle shows up here.", comment: ""),
                        action: nil)
            } else if shown.isEmpty {
                // There are shots, and the filter leaves none of them.
                message(icon: filtering.filter == .photos ? "photo" : "video",
                        title: NSLocalizedString(filtering.filter == .photos ? "No Photos" : "No Videos", comment: ""),
                        detail: nil, action: nil)
            } else {
                ScrollView {
                    LazyVGrid(columns: Self.columns, spacing: Self.gap) {
                        ForEach(shown) { shot in
                            Button(action: { onOpen(shot) }, label: { ShotCell(shot: shot) })
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
        } else {
            ProgressView()
        }
    }

    private func reload() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        canReadPhotos = status == .authorized || status == .limited
        seesSelectedOnly = status == .limited
        guard canReadPhotos else { return }
        shots = await Task.detached { ShotLibrary.shots() }.value
    }

    private func message(icon: String, title: String, detail: String?,
                         action: (title: String, run: () -> Void)?) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 44, weight: .light))
                .foregroundColor(AppTheme.accent)
            Text(title).font(.headline).multilineTextAlignment(.center)
            if let detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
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

/// One shot as a square: its first angle, cropped to fill. A video carries
/// the video mark, and a shot with more than one angle says how many.
private struct ShotCell: View {
    let shot: Shot
    @State private var thumbnail: UIImage?

    /// Enough points for the widest square the grid makes.
    private static let side: CGFloat = 208

    var body: some View {
        Color.black
            .aspectRatio(1, contentMode: .fit)
            .overlay(thumbnail.map { Image(uiImage: $0).resizable().scaledToFill() })
            .clipped()
            .overlay(marks, alignment: .bottom)
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .task {
                guard let first = shot.clips.first else { return }
                thumbnail = await ShotLibrary.image(
                    assetIdentifier: first.assetIdentifier, side: Self.side, fills: true)
            }
    }

    private var marks: some View {
        HStack(spacing: 3) {
            if shot.media == .video { Image(systemName: "video.fill") }
            Spacer()
            if shot.clips.count > 1 {
                Image(systemName: "square.on.square")
                Text("\(shot.clips.count)")
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundColor(.white)
        .shadow(color: .black.opacity(0.6), radius: 2)
        .padding(6)
    }

    /// What VoiceOver reads: what it is, when it was shot and how many angles.
    private var label: String {
        let kind = NSLocalizedString(shot.media == .photo ? "Photo" : "Video", comment: "")
        let date = shot.date.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .medium) }
        let angles = shot.clips.count == 1
            ? NSLocalizedString("1 angle", comment: "")
            : String(format: NSLocalizedString("%d angles", comment: ""), shot.clips.count)
        return [kind, date ?? shot.stamp, angles].joined(separator: ", ")
    }
}

// MARK: - What Shots is, shown once

/// The sheet a first visit to Shots opens with: what the feature is, in
/// three lines and one button. The "?" on the list brings it back.
struct LibraryWelcomeView: View {
    let onContinue: () -> Void

    var body: some View {
        WelcomeSheet(
            title: NSLocalizedString("Library", comment: ""),
            points: [
                .init(icon: "square.grid.2x2.fill",
                      title: NSLocalizedString("Every angle, in sync", comment: ""),
                      detail: NSLocalizedString("One press fires every camera. Each shot shows up here with all its angles.", comment: "")),
                .init(icon: "play.rectangle.fill",
                      title: NSLocalizedString("Watch them together", comment: ""),
                      detail: NSLocalizedString("Tap an angle to swap it, hear it or make it the hero.", comment: "")),
                .init(icon: "square.and.arrow.up.fill",
                      title: NSLocalizedString("Share one video", comment: ""),
                      detail: NSLocalizedString("All the angles in one video.", comment: "")),
                .init(icon: "photo.on.rectangle.angled",
                      title: NSLocalizedString("Kept in Photos", comment: ""),
                      detail: NSLocalizedString("Everything you shoot and every video you share is saved to the Remote Shutter album.", comment: "")),
            ],
            buttonTitle: NSLocalizedString("Continue", comment: ""),
            onContinue: onContinue)
    }
}

// MARK: - The tip on the player

/// The system's tips, where the phone has them (iOS 17).
enum LibraryTips {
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

// MARK: - One shot, every angle in step

struct ShotPlayerView: View {
    let shot: Shot
    @ObservedObject var model: ShotPlayerModel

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
        .task { await model.load(shot) }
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
            AngleLabel(cameraName: tile.cameraName, isAudible: model.audibleIndex == index, isSynced: tile.isSynced)
        }
        .clipped()
        .overlay(tileMenu(index))
        // The tip points at the first angle, where there is more than one to arrange.
        .modifier(AngleTipModifier(shows: model.tiles.count > 1 && model.order.first == index))
    }

    /// Tapping an angle opens the system menu for its place in the frame.
    private func tileMenu(_ index: Int) -> some View {
        AngleMenuButton(label: model.tiles[index].cameraName) { [model] in
            let place = model.order.firstIndex(of: index) ?? 0
            var items: [UIMenuElement] = []
            if model.tiles.count > 1 {
                let angles = model.tiles.indices.map { other in
                    UIAction(title: model.tiles[other].cameraName, state: other == index ? .on : .off) { _ in
                        LibraryTips.angleMenuUsed()
                        model.show(other, inPlace: place)
                    }
                }
                items.append(UIMenu(title: NSLocalizedString("Show here", comment: ""),
                                    options: .displayInline, children: angles))
            }
            items.append(UIAction(title: NSLocalizedString("Use this sound", comment: ""),
                                  image: UIImage(systemName: "speaker.wave.2")) { _ in
                LibraryTips.angleMenuUsed()
                model.audibleIndex = index
            })
            if model.tiles.count > 1 {
                items.append(UIAction(title: NSLocalizedString("Make hero", comment: ""),
                                      image: UIImage(systemName: "star")) { _ in
                    LibraryTips.angleMenuUsed()
                    model.makeHero(place: place)
                })
            }
            return items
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

/// A clear button the size of its angle that opens the system menu on a
/// tap. It is UIKit's button because a SwiftUI `Menu` on a Mac ignores its
/// label and draws itself as a small pull-down in the middle of the picture.
/// With the iPad's behavior the button stays the whole angle on every device.
private struct AngleMenuButton: UIViewRepresentable {
    let label: String
    /// The menu's items, asked for each time it opens.
    let items: @MainActor () -> [UIMenuElement]

    final class Coordinator {
        var items: @MainActor () -> [UIMenuElement] = { [] }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .custom)
        button.showsMenuAsPrimaryAction = true
        button.preferredBehavioralStyle = .pad
        let coordinator = context.coordinator
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { done in
            done(MainActor.assumeIsolated { coordinator.items() })
        }])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.items = items
        button.accessibilityLabel = label
    }
}

/// The camera's name on its angle, for a clip and for a still.
struct AngleLabel: View {
    let cameraName: String
    var isAudible = false
    var isSynced = true

    var body: some View {
        // The note sits under the name, so a long one never squeezes it.
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if isAudible {
                    Image(systemName: "speaker.wave.2.fill")
                }
                Text(cameraName)
            }
            if !isSynced {
                Text(NSLocalizedString("Not synced", comment: ""))
                    .foregroundColor(AppTheme.accent)
            }
        }
        .lineLimit(1)
        .font(.caption.weight(.semibold))
        .minimumScaleFactor(0.7)
        .foregroundColor(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.55)))
        .padding(6)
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

/// Hosts the grid of shots and pushes the screen for the shot that is
/// picked: the player for clips, the stills side by side for photos.
/// A first visit opens with what Shots is; the "?" brings that back.
final class LibraryViewController: UIViewController {
    private static let welcomedKey = "library.welcomed"
    private let filtering = LibraryFilterModel()
    private var watching: AnyCancellable?

    override func viewDidLoad() {
        super.viewDidLoad()
        LibraryTips.configure()
        navigationItem.title = NSLocalizedString("Library", comment: "")
        watching = filtering.$filter.sink { [weak self] in self?.showBar(filter: $0) }
        embedSwiftUIView(LibraryView(
            filtering: filtering,
            onOpen: { [weak self] shot in self?.open(shot) },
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
        let welcome = UIHostingController(rootView: LibraryWelcomeView(onContinue: { [weak self] in
            self?.dismiss(animated: true)
        }))
        welcome.modalPresentationStyle = .pageSheet
        present(welcome, animated: true)
    }

    /// The navigation bar's two buttons: the filter menu, as Photos has it
    /// on an album, and the "?". The filter's mark fills in while it hides anything.
    private func showBar(filter: ShotFilter) {
        let choices = ShotFilter.allCases.map { choice in
            UIAction(title: choice.title, state: choice == filter ? .on : .off) { [weak self] _ in
                logInfo("library: filter → \(choice)")
                self?.filtering.filter = choice
            }
        }
        let mark = filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
        let filterButton = UIBarButtonItem(
            title: NSLocalizedString("Filter", comment: ""), image: UIImage(systemName: mark),
            primaryAction: nil, menu: UIMenu(options: .singleSelection, children: choices))
        let help = UIBarButtonItem(
            image: UIImage(systemName: "questionmark.circle"), style: .plain,
            target: self, action: #selector(showWelcome))
        // The first is the outermost: the "?" keeps its place at the edge.
        navigationItem.rightBarButtonItems = [help, filterButton]
    }

    private func open(_ shot: Shot) {
        let screen: UIViewController = shot.media == .photo
            ? ShotPhotosViewController(shot: shot) : ShotPlayerViewController(shot: shot)
        navigationController?.pushViewController(screen, animated: true)
    }
}

/// Hosts one shot's player. Everything around the picture is the system's
/// own: the navigation bar's share button, the menu next to it for the
/// layout and the shape, the sheet that makes the video and the share sheet.
final class ShotPlayerViewController: UIViewController {
    private let shot: Shot
    private let model = ShotPlayerModel()
    private var watching: AnyCancellable?
    /// The videos made on this screen, by what went into them, so sharing
    /// the same thing twice renders it once.
    private var made: [ShotPlayerModel.Stitch: URL] = [:]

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
        embedSwiftUIView(ShotPlayerView(shot: shot, model: model))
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
        let sheet = ShotShareController(
            model: model, stamp: shot.stamp,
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
final class ShotShareController: UIViewController {
    private let model: ShotPlayerModel
    private let stamp: String
    private let made: (ShotPlayerModel.Stitch) -> URL?
    private let onReady: (ShotPlayerModel.Stitch, URL) -> Void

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

    init(model: ShotPlayerModel, stamp: String,
         made: @escaping (ShotPlayerModel.Stitch) -> URL?,
         onReady: @escaping (ShotPlayerModel.Stitch, URL) -> Void) {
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
        quality.apportionsSegmentWidthsByContent = true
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
        start.configuration?.titleLineBreakMode = .byWordWrapping
        start.configuration?.titleAlignment = .center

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
        // Its own folder: the file keeps the shot's name whatever the quality.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(CaptureFileName.stitched(stamp: stamp) + ".mov")

        began = Date()
        show(progress: 0)
        showMaking(true)
        // The screen stays on, and a render the user walks away from gets
        // the time the system allows before it is stopped.
        UIApplication.shared.isIdleTimerDisabled = true
        background = UIApplication.shared.beginBackgroundTask(withName: "Stitch a shot") { [weak self] in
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
                    try await ShotLibrary.save(stitched: url)
                } catch {
                    logWarning("library: the stitched video was not saved to Photos: \(error)")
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
