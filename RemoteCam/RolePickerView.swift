import SwiftUI

struct RolePickerView: View {
    let onCamera: () -> Void
    let onRemote: () -> Void
    let onWatchRemote: (() -> Void)?
    let onTakes: () -> Void

    /// Live pairing state — WCSession activation completes asynchronously, so
    /// observing keeps the Watch Remote button from being missing on cold launch.
    @ObservedObject private var watchManager = WatchSessionManager.shared

    @State private var appeared = false
    @State private var hasEarnedAsk = false

    var body: some View {
        ZStack {
            AppTheme.backgroundGradient

            VStack(spacing: 12) {
                Spacer()

                Button(action: onCamera) {
                    glassPanel(
                        icon: "camera.fill",
                        title: NSLocalizedString("Camera", comment: ""),
                        subtitle: NSLocalizedString("Capture photos & video", comment: ""),
                        tint: AppTheme.accent
                    )
                }
                .buttonStyle(.plain)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 20)

                Button(action: onRemote) {
                    glassPanel(
                        icon: "antenna.radiowaves.left.and.right",
                        // Multicam reframes this role as the "Director" of one or
                        // more cameras; single-cam keeps the "Remote" wording.
                        title: NSLocalizedString("Director", comment: ""),
                        subtitle: NSLocalizedString("Control one or more iPhone cameras", comment: ""),
                        tint: AppTheme.secondary
                    )
                }
                .buttonStyle(.plain)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 20)

                if watchManager.watchPaired, let onWatchRemote = onWatchRemote {
                    Button(action: onWatchRemote) {
                        glassPanel(
                            icon: "applewatch",
                            title: NSLocalizedString("Watch Remote", comment: ""),
                            subtitle: NSLocalizedString("Control from your wrist", comment: ""),
                            tint: Color.green
                        )
                    }
                    .buttonStyle(.plain)
                    .opacity(appeared ? 1 : 0)
                    .offset(y: appeared ? 0 : 20)
                }

                Button(action: onTakes) {
                    glassPanel(
                        icon: "square.grid.2x2.fill",
                        title: NSLocalizedString("Takes", comment: ""),
                        subtitle: NSLocalizedString("Watch every angle of a take, in sync", comment: ""),
                        tint: AppTheme.accent,
                        // Comes with the max-cameras pack and with Pro.
                        trailingIcon: StoreManager.shared.hasMaxCamerasFeature() ? "chevron.right" : "lock.fill"
                    )
                }
                .buttonStyle(.plain)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 20)

                Button(action: openGearPage) {
                    glassPanel(
                        icon: "bag.fill",
                        title: NSLocalizedString("Works best on a tripod", comment: ""),
                        subtitle: NSLocalizedString("Tripods, mounts & lenses", comment: ""),
                        tint: AppTheme.accentLight
                    )
                }
                .buttonStyle(.plain)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 20)

                Spacer()

                if hasEarnedAsk {
                    Button(action: openAppStoreReview) {
                        HStack(spacing: 6) {
                            Image(systemName: "heart.fill")
                                .font(.caption)
                            Text(NSLocalizedString("Rate on App Store", comment: ""))
                                .font(.subheadline)
                        }
                        .foregroundColor(AppTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 8)
                    .opacity(appeared ? 1 : 0)
                }
            }
            .padding(.horizontal, 16)
        }
        .onAppear {
            hasEarnedAsk = hasEarnedReviewAsk()
            withAnimation(.easeOut(duration: 0.5).delay(0.1)) {
                appeared = true
            }
        }
    }

    // MARK: - Glass Panel

    private func glassPanel(
        icon: String,
        title: String,
        subtitle: String,
        tint: Color,
        trailingIcon: String = "chevron.right"
    ) -> some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.12))
                    .frame(width: 56, height: 56)

                Circle()
                    .strokeBorder(tint.opacity(0.25), lineWidth: 1.5)
                    .frame(width: 56, height: 56)

                Image(systemName: icon)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundColor(tint)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundColor(.primary)

                Text(subtitle)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Image(systemName: trailingIcon)
                .font(.body.weight(.semibold))
                .foregroundColor(tint.opacity(0.6))
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(AppTheme.glassBorder, lineWidth: 0.5)
                )
                .shadow(color: AppTheme.glassShadow, radius: 8, y: 4)
        )
    }
}

// MARK: - Preview

struct RolePickerView_Previews: PreviewProvider {
    static var previews: some View {
        NavigationView {
            RolePickerView(
                onCamera: {},
                onRemote: {},
                onWatchRemote: {},
                onTakes: {}
            )
            .navigationTitle(NSLocalizedString("Pick a role", comment: ""))
            .navigationBarTitleDisplayMode(.large)
        }
    }
}
