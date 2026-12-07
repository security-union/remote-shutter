import SwiftUI

/// The sheet the system's own apps explain a feature with: a title, a few
/// points (an icon, a headline, a line or two), and one button. Every help
/// and welcome screen in the app is this.
struct WelcomeSheet: View {
    struct Point: Identifiable {
        let icon: String
        let title: String
        let detail: String
        var id: String { title }
    }

    let title: String
    var subtitle: String?
    let points: [Point]
    let buttonTitle: String
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    VStack(spacing: 8) {
                        Text(title)
                            .font(.largeTitle.bold())
                            .multilineTextAlignment(.center)
                            .minimumScaleFactor(0.6)
                        if let subtitle {
                            Text(subtitle)
                                .font(.body)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 48)
                    .padding(.bottom, 12)
                    ForEach(points) { point in
                        HStack(alignment: .top, spacing: 16) {
                            Image(systemName: point.icon)
                                .font(.title)
                                .foregroundColor(.accentColor)
                                .frame(width: 44)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(point.title).font(.headline)
                                Text(point.detail).font(.subheadline).foregroundColor(.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 32)
                .padding(.bottom, 16)
            }
            Button(action: onContinue, label: {
                Text(buttonTitle).multilineTextAlignment(.center).frame(maxWidth: .infinity)
            })
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.horizontal, 32)
            .padding(.vertical, 20)
        }
    }
}

/// How the app works, behind every screen's "?": the three steps, and the
/// two things people ask about most.
struct RemoteShutterHelpView: View {
    let onDismiss: () -> Void

    var body: some View {
        WelcomeSheet(
            title: NSLocalizedString("help_title", comment: "Help modal title"),
            subtitle: NSLocalizedString("help_subtitle", comment: "Help modal subtitle"),
            points: [
                point("camera.fill", "help_roles"),
                point("wifi", "help_connect"),
                point("photo.on.rectangle.angled", "help_capture"),
                point("network", "help_same_network"),
                point("square.and.arrow.down", "help_auto_save"),
            ],
            buttonTitle: NSLocalizedString("help_got_it", comment: "Help modal Got It button"),
            onContinue: onDismiss)
    }

    private func point(_ icon: String, _ key: String) -> WelcomeSheet.Point {
        WelcomeSheet.Point(icon: icon,
                           title: NSLocalizedString("\(key)_title", comment: ""),
                           detail: NSLocalizedString("\(key)_description", comment: ""))
    }
}
