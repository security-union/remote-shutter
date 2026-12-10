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

/// What the grid is narrowed to. The navigation bar's menu and search field
/// set it and the grid reads it.
final class LibraryFilterModel: ObservableObject {
    @Published var filter = ShotFilter.all
    @Published var period = ShotPeriod.all
    /// What is typed in the search field.
    @Published var query = ""
}

/// Every shot in the "Remote Shutter" album, newest first, as a grid of
/// squares under a heading for each day, the way Photos shows its days.
struct LibraryView: View {
    @ObservedObject var filtering: LibraryFilterModel
    let onOpen: (Shot) -> Void
    /// Hears which dates are on the page, for the navigation bar's subtitle. Nil when there are none.
    let onSpan: (String?) -> Void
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
        .onChange(of: ShotSearch.span(of: shownDays)) { onSpan($0) }
    }

    /// The shots of the kind and the period picked.
    private var picked: [Shot] {
        (shots ?? []).filter { filtering.filter.keeps($0) && filtering.period.keeps($0) }
    }

    /// What is on the page: the picked shots the search keeps, in days.
    private var shownDays: [ShotDay] {
        ShotSearch.days(ShotSearch.days(of: picked), matching: filtering.query)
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
            let shown = shownDays
            if shots.isEmpty {
                message(icon: "square.grid.2x2",
                        title: NSLocalizedString("No shots yet", comment: ""),
                        detail: NSLocalizedString("Shoot with a director and its cameras. Every angle shows up here.", comment: ""),
                        action: nil)
            } else if shown.isEmpty {
                // There are shots, and what was picked or typed leaves none of them.
                let nothing = Self.nothingFound(filter: filtering.filter, isNarrowedFurther:
                    filtering.period != .all || !filtering.query.trimmingCharacters(in: .whitespaces).isEmpty)
                message(icon: nothing.icon, title: nothing.title, detail: nil, action: nil)
            } else {
                ScrollView {
                    LazyVGrid(columns: Self.columns, spacing: Self.gap, pinnedViews: [.sectionHeaders]) {
                        ForEach(shown) { day in
                            Section(header: dayHeading(day.title)) {
                                ForEach(day.shots) { shot in
                                    Button(action: { onOpen(shot) }, label: { ShotCell(shot: shot) })
                                        .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
        } else {
            ProgressView()
        }
    }

    /// What an empty page says. Only the kind filter in the way: there are
    /// none of that kind. Anything more: nothing was found.
    private static func nothingFound(filter: ShotFilter, isNarrowedFurther: Bool) -> (icon: String, title: String) {
        switch (filter, isNarrowedFurther) {
        case (.photos, false): return ("photo", NSLocalizedString("No Photos", comment: ""))
        case (.videos, false): return ("video", NSLocalizedString("No Videos", comment: ""))
        default: return ("magnifyingglass", NSLocalizedString("No Results", comment: "a search found nothing"))
        }
    }

    /// "Today", "Yesterday" or the date, over that day's shots. It stays at
    /// the top while its day scrolls under it.
    private func dayHeading(_ title: String) -> some View {
        Text(title)
            .font(.title3.weight(.bold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.regularMaterial)
            .accessibilityAddTraits(.isHeader)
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

// MARK: - What the library is, shown once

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

struct AngleTipModifier: ViewModifier {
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
                    ShotCanvas(arrangement: $model.arrangement, names: model.tiles.map(\.cameraName), showsTip: true,
                               extraItems: { index in [useThisSound(index)] },
                               picture: tileView)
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

    private func tileView(_ index: Int) -> some View {
        let tile = model.tiles[index]
        return ZStack(alignment: .bottomLeading) {
            Color.black
            PlayerLayerView(player: tile.player)
                .opacity(model.hasPicture(index) ? 1 : 0)
            AngleLabel(cameraName: tile.cameraName, isAudible: model.audibleIndex == index, isSynced: tile.isSynced)
        }
    }

    /// The one thing an angle's menu has for a clip that it does not have for a still.
    private func useThisSound(_ index: Int) -> UIMenuElement {
        UIAction(title: NSLocalizedString("Use this sound", comment: ""),
                 image: UIImage(systemName: "speaker.wave.2")) { [model] _ in
            LibraryTips.angleMenuUsed()
            model.audibleIndex = index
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
final class LibraryViewController: UIViewController, UISearchResultsUpdating {
    private static let welcomedKey = "library.welcomed"
    private let filtering = LibraryFilterModel()
    private var watching: AnyCancellable?
    /// The system's search field. It finds a shot by a camera's name or by its day.
    private let search = UISearchController(searchResultsController: nil)

    func updateSearchResults(for searchController: UISearchController) {
        filtering.query = searchController.searchBar.text ?? ""
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        LibraryTips.configure()
        navigationItem.title = NSLocalizedString("Library", comment: "")
        watching = Publishers.CombineLatest(filtering.$filter, filtering.$period)
            .sink { [weak self] filter, period in self?.showBar(filter: filter, period: period) }
        search.searchResultsUpdater = self
        // The grid itself shows what was found.
        search.obscuresBackgroundDuringPresentation = false
        navigationItem.searchController = search
        embedSwiftUIView(LibraryView(
            filtering: filtering,
            onOpen: { [weak self] shot in self?.open(shot) },
            onSpan: { [weak self] span in
                // The dates on the page, under the title, where the system puts a subtitle.
                if #available(iOS 26.0, *) { self?.navigationItem.subtitle = span }
            },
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
    /// on an album, and the "?". The menu picks the kind of shot and how far
    /// back to go. Its mark fills in while it hides anything.
    private func showBar(filter: ShotFilter, period: ShotPeriod) {
        let kinds = ShotFilter.allCases.map { choice in
            UIAction(title: choice.title, state: choice == filter ? .on : .off) { [weak self] _ in
                logInfo("library: filter → \(choice)")
                self?.filtering.filter = choice
            }
        }
        let periods = ShotPeriod.allCases.map { choice in
            UIAction(title: choice.title, state: choice == period ? .on : .off) { [weak self] _ in
                logInfo("library: period → \(choice)")
                self?.filtering.period = choice
            }
        }
        let hidesNothing = filter == .all && period == .all
        let mark = hidesNothing ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
        let filterButton = UIBarButtonItem(
            title: NSLocalizedString("Filter", comment: ""), image: UIImage(systemName: mark),
            primaryAction: nil,
            menu: UIMenu(children: [
                UIMenu(options: [.displayInline, .singleSelection], children: kinds),
                UIMenu(options: [.displayInline, .singleSelection], children: periods),
            ]))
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

/// Hosts one video shot's player. Everything around the picture is the
/// system's own: the navigation bar's share button, the menu next to it for
/// the layout and the shape (`ArrangeBar`), the sheet that makes the video
/// and the share sheet.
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
        watching = Publishers.CombineLatest(model.$arrangement, model.$tiles)
            .sink { [weak self] arrangement, tiles in
                guard let self else { return }
                self.navigationItem.rightBarButtonItems = ArrangeBar.items(
                    arrangement, isEnabled: !tiles.isEmpty,
                    onLayout: { [weak self] in self?.model.arrangement.setLayout($0) },
                    onShape: { [weak self] in self?.model.arrangement.setShape($0) },
                    onShare: { [weak self] in self?.shareTapped() })
            }
    }

    /// Opens the sheet that makes the video. When it has one, the system
    /// share sheet takes over.
    private func shareTapped() {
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
                    try await ShotLibrary.save(stitched: url, as: .video)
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
