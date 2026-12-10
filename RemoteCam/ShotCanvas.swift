//
//  ShotCanvas.swift
//  RemoteShutter
//
//  Created by Dario Lencina on 2026.
//  Copyright © 2026 Security Union. All rights reserved.
//

import AVFoundation
import SwiftUI
import UIKit

// MARK: - How the angles share the frame

/// How the angles of a shot are arranged in one frame: the layout, the
/// shape, and which angle sits in which place. Clips and stills are arranged
/// by this one type, on screen and in what is stitched from them.
struct ShotArrangement: Hashable {
    private(set) var layout = StitchLayout.grid
    private(set) var shape = StitchShape.wide
    /// Which angle sits in each place of the frame. The first is the hero.
    private(set) var order: [Int] = []
    /// Each angle's width over its height, by angle.
    private let aspects: [CGFloat]
    /// Until the user picks a shape, it follows the angles and the layout.
    private var shapeIsPicked = false

    init(aspects: [CGFloat] = []) {
        self.aspects = aspects
        order = Array(aspects.indices)
        shape = fittingShape()
    }

    mutating func setLayout(_ layout: StitchLayout) {
        self.layout = layout
        if !shapeIsPicked { shape = fittingShape() }
    }

    mutating func setShape(_ shape: StitchShape) {
        shapeIsPicked = true
        self.shape = shape
    }

    /// Puts angle `angle` in `place`. The angle that was there takes the
    /// place `angle` left, so every angle stays in the frame once.
    mutating func show(_ angle: Int, inPlace place: Int) {
        guard order.indices.contains(place), let current = order.firstIndex(of: angle) else { return }
        order.swapAt(current, place)
    }

    /// Makes the angle in `place` the large one.
    mutating func makeHero(place: Int) {
        guard order.indices.contains(place) else { return }
        order.swapAt(0, place)
        setLayout(.hero)
    }

    /// The frame as arranged: its size in pixels and each angle's rectangle
    /// in it, by angle. `longSides` are the angles' longer sides in pixels,
    /// by angle, which `original` goes by.
    func placed(quality: StitchQuality = .standard,
                longSides: [CGFloat] = []) -> (size: CGSize, frames: [Int: CGRect]) {
        let placed = StitchFrames.video(
            aspects: order.map { aspects[$0] }, layout: layout, shape: shape, quality: quality,
            longSides: longSides.count == aspects.count ? order.map { longSides[$0] } : [])
        return (placed.size, Dictionary(uniqueKeysWithValues: zip(order, placed.frames)))
    }

    private func fittingShape() -> StitchShape {
        StitchFrames.shape(for: order.map { aspects[$0] }, layout: layout)
    }
}

// MARK: - The frame on screen

/// The arranged frame, as large as fits, with every angle where the
/// stitched video or picture will have it. Tapping an angle opens the system
/// menu for its place: show another angle there, or make it the hero.
/// The caller draws each angle, so a clip and a still share everything else.
struct ShotCanvas<Picture: View>: View {
    @Binding var arrangement: ShotArrangement
    /// The camera names, by angle.
    let names: [String]
    /// Whether the first angle carries the tip that says it can be tapped.
    var showsTip = false
    /// What this kind of shot adds to an angle's menu.
    var extraItems: @MainActor (Int) -> [UIMenuElement] = { _ in [] }
    @ViewBuilder let picture: (Int) -> Picture

    var body: some View {
        GeometryReader { geometry in
            let placed = arrangement.placed()
            let canvas = AVMakeRect(aspectRatio: placed.size,
                                    insideRect: CGRect(origin: .zero, size: geometry.size)).size
            let scale = canvas.width / max(placed.size.width, 1)
            ZStack(alignment: .topLeading) {
                ForEach(names.indices, id: \.self) { index in
                    let frame = (placed.frames[index] ?? .zero).applying(CGAffineTransform(scaleX: scale, y: scale))
                    picture(index)
                        .clipped()
                        .overlay(menu(index))
                        // The tip points at the first angle, where there is more than one to arrange.
                        .modifier(AngleTipModifier(
                            shows: showsTip && names.count > 1 && arrangement.order.first == index))
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
            .frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
            .background(Color(white: 0.06))
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
    }

    /// The menu for the place angle `index` sits in.
    private func menu(_ index: Int) -> some View {
        let arrangement = $arrangement
        return AngleMenuButton(label: names[index]) {
            let place = arrangement.wrappedValue.order.firstIndex(of: index) ?? 0
            var items: [UIMenuElement] = []
            if names.count > 1 {
                let angles = names.indices.map { other in
                    UIAction(title: names[other], state: other == index ? .on : .off) { _ in
                        LibraryTips.angleMenuUsed()
                        arrangement.wrappedValue.show(other, inPlace: place)
                    }
                }
                items.append(UIMenu(title: NSLocalizedString("Show here", comment: ""),
                                    options: .displayInline, children: angles))
            }
            items += extraItems(index)
            if names.count > 1 {
                items.append(UIAction(title: NSLocalizedString("Make hero", comment: ""),
                                      image: UIImage(systemName: "star")) { _ in
                    LibraryTips.angleMenuUsed()
                    arrangement.wrappedValue.makeHero(place: place)
                })
            }
            return items
        }
    }
}

/// A clear button the size of its angle that opens the system menu on a
/// tap. It is UIKit's button because a SwiftUI `Menu` on a Mac ignores its
/// label and draws itself as a small pull-down in the middle of the picture.
/// With the iPad's behavior the button stays the whole angle on every device.
struct AngleMenuButton: UIViewRepresentable {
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

// MARK: - The navigation bar

/// The navigation bar's two buttons on a shot: one menu holding the layout
/// and the shape, and share. The same for a video and for a photo.
enum ArrangeBar {
    static func items(_ arrangement: ShotArrangement, isEnabled: Bool,
                      onLayout: @escaping (StitchLayout) -> Void,
                      onShape: @escaping (StitchShape) -> Void,
                      onShare: @escaping () -> Void) -> [UIBarButtonItem] {
        let layouts = StitchLayout.allCases.map { choice in
            UIAction(title: choice.title, state: choice == arrangement.layout ? .on : .off) { _ in onLayout(choice) }
        }
        let shapes = StitchShape.allCases.map { choice in
            UIAction(title: choice.title, state: choice == arrangement.shape ? .on : .off) { _ in onShape(choice) }
        }
        let arrange = UIBarButtonItem(
            title: NSLocalizedString("Layout", comment: ""), image: UIImage(systemName: "square.grid.2x2"),
            primaryAction: nil,
            menu: UIMenu(children: [
                UIMenu(title: NSLocalizedString("Layout", comment: ""), options: .displayInline, children: layouts),
                UIMenu(title: NSLocalizedString("Shape", comment: ""), options: .displayInline, children: shapes),
            ]))
        arrange.isEnabled = isEnabled
        let share = UIBarButtonItem(systemItem: .action, primaryAction: UIAction { _ in onShare() })
        share.isEnabled = isEnabled
        // The first is the outermost: share sits at the edge.
        return [share, arrange]
    }
}
