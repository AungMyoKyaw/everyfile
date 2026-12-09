import SwiftUI

struct OnboardingView: View {
    var appState: AppState
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to EveryFile")
                        .font(.title2.bold())
                    Text("Instant Voidtools Everything–style file search, native for macOS.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    appState.showOnboarding = false
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(.quaternary.opacity(0.6), in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("Close (Esc)")
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Choose Folders or Drives to Index")
                    .font(.headline)
                Text("EveryFile runs inside the macOS App Sandbox with zero network access. Grant access to your Home folder, projects, external drives, or any volume you want to search instantly.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Choose Folder or Drive…") {
                        appState.addSandboxedFolder()
                        onDismiss()
                    }
                    .buttonStyle(.borderedProminent)

                    Spacer()

                    Button("Close", role: .cancel) {
                        appState.showOnboarding = false
                        onDismiss()
                    }
                }
            }

            Divider()

            AuthorFollowCard()
        }
        .padding(22)
        .frame(width: 480)
    }
}

struct AuthorFollowCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("100% Free Forever — Zero Telemetry")
                .font(.subheadline.bold())
            Text("No paywalls, no trials, no background network calls. If EveryFile saves you time, follow Aung Myo Kyaw:")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Link("Follow on GitHub", destination: AppState.githubURL)
                    .buttonStyle(.bordered)
                Link("Follow on LinkedIn", destination: AppState.linkedInURL)
                    .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct AboutEveryFileView: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "magnifyingglass.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(Color.accentColor)
            Text("EveryFile")
                .font(.title.bold())
            Text("Version 1.0.0 • Native Swift 6 + AppKit (Sandboxed)")
                .font(.caption)
                .foregroundStyle(.secondary)
            AuthorFollowCard()
        }
        .padding(22)
        .frame(width: 380)
    }
}
