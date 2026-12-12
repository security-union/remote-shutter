import SwiftUI
import UIKit
import Combine

/// The next option after `current`, wrapping. Falls back to the first
/// option when the current value isn't among them (a capability list can
/// change under us when the peer swaps cameras).
func cycled<T: Equatable>(_ current: T, in options: [T]) -> T {
    guard let index = options.firstIndex(of: current) else { return options.first ?? current }
    return options[(index + 1) % options.count]
}

// MARK: - Link chip

/// The state of the picture, top-leading.
///
/// Quiet by design: a healthy link is one small dot, because a remote that
/// shouts about being connected is noise. It earns words only when the picture
/// on screen has stopped being trustworthy.
struct LinkChip: View, Equatable {
    let state: MonitorLinkState

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.state == rhs.state }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)

            if let label {
                Text(label)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.5)
                    .foregroundColor(.white)
            }
        }
        .padding(.horizontal, label == nil ? 7 : 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(.ultraThinMaterial))
        .allowsHitTesting(false)
    }

    private var dotColor: Color {
        switch state {
        case .live: return AppTheme.success
        case .stalled, .reconnecting: return AppTheme.accent
        }
    }

    private var label: String? {
        switch state {
        case .live: return nil
        case .stalled: return NSLocalizedString("NO SIGNAL", comment: "preview stream stalled")
        case .reconnecting: return NSLocalizedString("RECONNECTING", comment: "peer link dropped")
        }
    }
}

// MARK: - Glass circle button

/// A translucent round button — the monitor's standard auxiliary control.
struct GlassCircleButton: View {
    let systemImage: String
    let size: CGFloat
    let glyphSize: CGFloat
    var isActive: Bool = false
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundColor(tint)
                .frame(width: size, height: size)
                .background(Circle().fill(.ultraThinMaterial))
        }
        .disabled(!isEnabled)
    }

    private var tint: Color {
        if !isEnabled { return .white.opacity(0.35) }
        return isActive ? AppTheme.accent : .white
    }
}

// MARK: - Control cluster

/// The camera's controls, beside the shutter: flash (photo only), torch, the
/// camera switch and the tray button, two by two. The footprint never changes
/// and neither does any button's slot, so the shutter stays centered and
/// nothing shifts as controls come and go. `Equatable` over value inputs so
/// the ~20fps frame stream — and any unrelated view-model change — cannot
/// rebuild it.
struct ControlCluster: View, Equatable {
    static let slotSize: CGFloat = 44
    private static let padding: CGFloat = 4
    static let footprint = slotSize * 2 + padding * 2

    let showsFlash: Bool
    /// Shown only in focus mode and only when the focused camera's current
    /// device has a torch.
    let showsTorch: Bool
    let isFlashEnabled: Bool
    let isFlashButtonEnabled: Bool
    let isTorchEnabled: Bool
    let isTorchButtonEnabled: Bool
    let isTrayOpen: Bool
    let cameraSwitch: CameraSwitchControlView
    let onToggleFlash: () -> Void
    let onToggleTorch: () -> Void
    let onToggleTray: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.showsFlash == rhs.showsFlash
            && lhs.showsTorch == rhs.showsTorch
            && lhs.isFlashEnabled == rhs.isFlashEnabled
            && lhs.isFlashButtonEnabled == rhs.isFlashButtonEnabled
            && lhs.isTorchEnabled == rhs.isTorchEnabled
            && lhs.isTorchButtonEnabled == rhs.isTorchButtonEnabled
            && lhs.isTrayOpen == rhs.isTrayOpen
            && lhs.cameraSwitch == rhs.cameraSwitch
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if showsFlash {
                    glyph(isFlashEnabled ? "bolt.fill" : "bolt.slash.fill",
                          isActive: isFlashEnabled,
                          isEnabled: isFlashButtonEnabled,
                          action: onToggleFlash)
                } else {
                    emptySlot
                }
                if showsTorch {
                    glyph(isTorchEnabled ? "flashlight.on.fill" : "flashlight.off.fill",
                          isActive: isTorchEnabled,
                          isEnabled: isTorchButtonEnabled,
                          action: onToggleTorch)
                } else {
                    emptySlot
                }
            }
            HStack(spacing: 0) {
                cameraSwitch.frame(width: Self.slotSize, height: Self.slotSize)
                glyph("circle.grid.3x3.fill",
                      isActive: isTrayOpen,
                      isEnabled: true,
                      action: onToggleTray)
            }
        }
        .padding(Self.padding)
        .pillGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var emptySlot: some View {
        Color.clear.frame(width: Self.slotSize, height: Self.slotSize)
    }

    private func glyph(_ name: String, isActive: Bool, isEnabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(isEnabled ? (isActive ? AppTheme.accent : .white) : .white.opacity(0.35))
                .frame(width: Self.slotSize, height: Self.slotSize)
                .contentShape(Rectangle())
        }
        // Catalyst's default style pads a button past its slot.
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }
}

// MARK: - Shutter

/// The capture button, including what the camera is currently doing about it.
/// In-flight feedback belongs on the control you pressed, not over the picture
/// you are framing.
struct ShutterButton: View, Equatable {
    let uiState: MonitorUIState
    let isRecording: Bool
    let activity: MonitorActivity?
    let isEnabled: Bool
    let action: () -> Void

    private static let diameter: CGFloat = 74

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.uiState == rhs.uiState
            && lhs.isRecording == rhs.isRecording
            && lhs.activity == rhs.activity
            && lhs.isEnabled == rhs.isEnabled
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color.white)
                    .frame(width: Self.diameter, height: Self.diameter)

                if isRecording {
                    Circle()
                        .fill(AppTheme.record)
                        .frame(width: 64, height: 64)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white)
                        .frame(width: 22, height: 22)
                } else if uiState == .videoMode || uiState == .shortsMode {
                    Circle()
                        .fill(AppTheme.record)
                        .frame(width: 64, height: 64)
                } else {
                    Circle()
                        .stroke(Color.black.opacity(0.85), lineWidth: 3)
                        .frame(width: 60, height: 60)
                }

                if isCaptureInFlight {
                    ShutterActivityRing()
                }
            }
            .frame(width: Self.diameter, height: Self.diameter)
            .contentShape(Circle())
        }
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.5)
    }

    /// Only capture states dim the shutter — a flash or lens change in flight
    /// shows on its own control, not here.
    private var isCaptureInFlight: Bool {
        activity == .capturing || activity == .receivingCapture
    }
}

/// A rotating arc drawn around the shutter while a capture is in flight.
struct ShutterActivityRing: View {
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(AppTheme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            .frame(width: 86, height: 86)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .onAppear {
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                    spinning = true
                }
            }
    }
}

// MARK: - Tray tile

/// One tray tile: a circular glyph carrying its current value, over a caption.
struct MonitorTrayTile: View {
    let item: MonitorTrayItem
    let value: String?
    let isActive: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.12))
                        .frame(width: 56, height: 56)

                    if let value {
                        Text(value)
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 22, weight: .semibold))
                    }
                }
                .foregroundColor(tint)

                Text(caption)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.5)
                    .foregroundColor(isEnabled ? .white.opacity(0.6) : .white.opacity(0.3))
            }
            .contentShape(Rectangle())
        }
        .disabled(!isEnabled)
    }

    private var tint: Color {
        if !isEnabled { return .white.opacity(0.3) }
        return isActive ? AppTheme.accent : .white
    }

    private var symbol: String {
        switch item {
        case .timer: return "timer"
        case .aspect: return "aspectratio"
        case .resolution: return "rectangle.on.rectangle"
        case .frameRate: return "speedometer"
        case .format: return "doc"
        case .hdr: return "camera.filters"
        case .cameraStandby: return isActive ? "moon.zzz.fill" : "moon.zzz"
        case .exposure: return isActive ? "plusminus.circle.fill" : "plusminus.circle"
        case .dualCamera: return isActive ? "camera.on.rectangle.fill" : "camera.on.rectangle"
        case .library: return "square.grid.2x2.fill"
        case .settings: return "gearshape.fill"
        case .help: return "questionmark"
        }
    }

    private var caption: String {
        switch item {
        case .timer: return NSLocalizedString("TIMER", comment: "tray tile")
        case .aspect: return NSLocalizedString("ASPECT", comment: "tray tile")
        case .resolution: return NSLocalizedString("QUALITY", comment: "tray tile")
        case .frameRate: return NSLocalizedString("FPS", comment: "tray tile")
        case .format: return NSLocalizedString("FORMAT", comment: "tray tile")
        case .hdr: return NSLocalizedString("HDR", comment: "tray tile")
        case .cameraStandby: return NSLocalizedString("STANDBY", comment: "tray tile")
        case .exposure: return NSLocalizedString("EXPOSURE", comment: "tray tile")
        case .dualCamera: return NSLocalizedString("DUAL", comment: "tray tile: shoot with the back and front cameras at once")
        case .library: return NSLocalizedString("LIBRARY", comment: "tray tile")
        case .settings: return NSLocalizedString("SETTINGS", comment: "tray tile")
        case .help: return NSLocalizedString("HELP", comment: "tray tile")
        }
    }
}

// MARK: - Live Frame View

/// Renders the streamed preview frames. Its own view, observing only the
/// `FrameDisplayModel`'s frame size: the frames go to the `PreviewSurface`'s
/// layer, so SwiftUI lays out the fitted frame and crop bars per size change.
struct LiveFrameView: View {
    @ObservedObject var frames: FrameDisplayModel
    let aspectRatio: AspectRatio

    var body: some View {
        if let size = frames.frameSize {
            PreviewSurface(frames: frames)
                .aspectRatio(size.width / size.height, contentMode: .fit)
                .clipped()
                .overlay(
                    AspectRatioCropOverlay(
                        selectedRatio: aspectRatio,
                        imageSize: size
                    )
                )
        } else {
            // Placeholder until the first frame arrives.
            Rectangle()
                .fill(Color.gray.opacity(0.3))
                .overlay(
                    Image(systemName: "camera")
                        .font(.system(size: 50))
                        .foregroundColor(.white.opacity(0.5))
                )
        }
    }
}

// MARK: - Camera Switch Control

/// The flip button / device menu, sized to the peer's cameras (one: hidden;
/// two usable: flip; more: menu). Equatable so SwiftUI provably skips it on
/// unrelated monitor updates — rebuilding a Menu dismisses it while open.
/// Callbacks are deliberately excluded from equality (they are stable
/// controller closures).
struct CameraSwitchControlView: View, Equatable {
    let control: CameraSwitchControl
    let devices: [RemoteCmd.CameraDeviceEntry]
    let activeDeviceID: String?
    let isEnabled: Bool
    /// A switch is in flight; the glyph says so.
    var isSwitching: Bool = false
    let onToggleCamera: () -> Void
    let onSelectCameraDevice: (String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.control == rhs.control
            && lhs.devices == rhs.devices
            && lhs.activeDeviceID == rhs.activeDeviceID
            && lhs.isEnabled == rhs.isEnabled
            && lhs.isSwitching == rhs.isSwitching
    }

    var body: some View {
        switch control {
        case .hidden:
            Color.clear.frame(width: ControlCluster.slotSize, height: ControlCluster.slotSize)
        case .flipButton:
            Button(action: onToggleCamera) { switchIcon }
                .buttonStyle(.plain)
            .disabled(!isEnabled)
        case .deviceMenu:
            Menu {
                ForEach(devices, id: \.uniqueID) { device in
                    CameraDeviceMenuItem(
                        name: device.localizedName,
                        isActive: device.uniqueID == activeDeviceID,
                        isSuspended: device.isSuspended,
                        select: { onSelectCameraDevice(device.uniqueID) })
                }
            } label: {
                switchIcon
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .disabled(!isEnabled)
        }
    }

    private var switchIcon: some View {
        Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
            .font(.system(size: 19, weight: .semibold))
            .foregroundColor(isEnabled ? .white : .white.opacity(0.35))
            .rotationEffect(.degrees(isSwitching ? 180 : 0))
            .animation(.easeInOut(duration: 0.35), value: isSwitching)
            .frame(width: ControlCluster.slotSize, height: ControlCluster.slotSize)
            .contentShape(Rectangle())
    }
}

// MARK: - Camera Device Menu Item

/// One camera in a device-picker menu: checkmark on the active device;
/// suspended devices (connected but delivering no frames — e.g. a clamshell
/// MacBook's built-in camera) are grayed out and not selectable.
/// Shared by the monitor's remote picker and the camera screen's local picker.
struct CameraDeviceMenuItem: View {
    let name: String
    let isActive: Bool
    let isSuspended: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            if isActive {
                Label(name, systemImage: "checkmark")
            } else if isSuspended {
                Label(String(format: NSLocalizedString("%@ (unavailable)", comment: "suspended camera"), name),
                      systemImage: "moon.zzz")
            } else {
                Text(name)
            }
        }
        .disabled(isSuspended)
    }
}

// MARK: - Aspect Ratio Crop Overlay

/// Draws semi-transparent black bars over areas that will be cropped for the selected aspect ratio.
struct AspectRatioCropOverlay: View {
    let selectedRatio: AspectRatio
    let imageSize: CGSize

    var body: some View {
        GeometryReader { geometry in
            let viewSize = geometry.size
            let imageRatio = imageSize.width / imageSize.height
            let targetRatio: CGFloat = {
                // For portrait images, invert the ratio
                if imageSize.height > imageSize.width {
                    return 1.0 / selectedRatio.widthToHeight
                }
                return selectedRatio.widthToHeight
            }()

            // No overlay needed if the image already matches the target
            if abs(imageRatio - targetRatio) > 0.01 {
                let fittedSize = fittedImageSize(viewSize: viewSize, imageRatio: imageRatio)
                let cropSize = croppedSize(fittedSize: fittedSize, targetRatio: targetRatio)
                let xOffset = (viewSize.width - fittedSize.width) / 2
                let yOffset = (viewSize.height - fittedSize.height) / 2

                // Determine bar positions
                if fittedSize.width / fittedSize.height > targetRatio {
                    // Crop sides
                    let barWidth = (fittedSize.width - cropSize.width) / 2
                    HStack(spacing: 0) {
                        Color.black.opacity(0.5)
                            .frame(width: barWidth)
                        Color.clear
                            .frame(width: cropSize.width)
                        Color.black.opacity(0.5)
                            .frame(width: barWidth)
                    }
                    .frame(width: fittedSize.width, height: fittedSize.height)
                    .offset(x: xOffset, y: yOffset)
                } else {
                    // Crop top/bottom
                    let barHeight = (fittedSize.height - cropSize.height) / 2
                    VStack(spacing: 0) {
                        Color.black.opacity(0.5)
                            .frame(height: barHeight)
                        Color.clear
                            .frame(height: cropSize.height)
                        Color.black.opacity(0.5)
                            .frame(height: barHeight)
                    }
                    .frame(width: fittedSize.width, height: fittedSize.height)
                    .offset(x: xOffset, y: yOffset)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func fittedImageSize(viewSize: CGSize, imageRatio: CGFloat) -> CGSize {
        let viewRatio = viewSize.width / viewSize.height
        if imageRatio > viewRatio {
            let w = viewSize.width
            return CGSize(width: w, height: w / imageRatio)
        } else {
            let h = viewSize.height
            return CGSize(width: h * imageRatio, height: h)
        }
    }

    private func croppedSize(fittedSize: CGSize, targetRatio: CGFloat) -> CGSize {
        let currentRatio = fittedSize.width / fittedSize.height
        if currentRatio > targetRatio {
            return CGSize(width: fittedSize.height * targetRatio, height: fittedSize.height)
        } else {
            return CGSize(width: fittedSize.width, height: fittedSize.width / targetRatio)
        }
    }
}


// MARK: - Shared tray components (used by the 1:1 monitor and the director)

/// The PHOTO / VIDEO (/ SHORTS) segmented capsule shared by the 1:1 monitor and
/// the director. Each segment carries its own active state and action; the
/// capsule shell, type, and paddings are fixed so both screens read identically.
struct CaptureModeSelector: View {
    struct Segment: Identifiable {
        let id: Int
        let title: String
        let isActive: Bool
        let action: () -> Void
    }
    let segments: [Segment]
    var isEnabled: Bool = true

    var body: some View {
        HStack(spacing: 4) {
            ForEach(segments) { seg in
                Button(action: seg.action) {
                    Text(seg.title)
                        .font(.system(size: 13, weight: .semibold))
                        .tracking(0.5)
                        .foregroundColor(seg.isActive ? AppTheme.accent : .white.opacity(0.75))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(seg.isActive ? Color.white.opacity(0.16) : Color.clear))
                        .contentShape(Capsule())
                }
            }
        }
        .padding(4)
        .background(Capsule().fill(.ultraThinMaterial))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.08)))
        .disabled(!isEnabled)
    }
}

/// The glass tray shell shared by the 1:1 monitor and the director: a drag
/// handle above a 3-column tile grid on a rounded `.ultraThinMaterial` panel.
/// The tiles (`content`) and their cycling logic stay with each screen; only
/// the shell is shared. An optional `footnote` sits below the grid.
struct TrayPanelShell<Content: View>: View {
    var footnote: String? = nil
    /// In a sheet the system draws the glass and the grab handle, and owns
    /// the drag that dismisses them. As an overlay the panel draws its own
    /// glass and no handle: nothing there can be dragged, and a handle that
    /// does not drag is a promise the panel cannot keep.
    var presentation: TrayPresentation = .overlay
    @ViewBuilder let content: () -> Content

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)

    var body: some View {
        VStack(spacing: 18) {
            LazyVGrid(columns: columns, spacing: 20) { content() }

            if let footnote {
                Text(footnote)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
            }
        }
        .padding(.top, presentation == .sheet ? 20 : 10)
        .padding(.horizontal, 20)
        .padding(.bottom, 28)
        .frame(maxWidth: .infinity)
        .background(glass)
    }

    @ViewBuilder
    private var glass: some View {
        if presentation == .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.ultraThinMaterial)
                .ignoresSafeArea(edges: .bottom)
        }
    }
}
