import SwiftUI

struct OnboardingView: View {
    var appState: AppState
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "magnifyingglass.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to EveryFile")
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Instant Voidtools Everything–style fuzzy file search, native for macOS.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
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

            VStack(alignment: .leading, spacing: 10) {
                Text("Choose Folders or Drives to Index")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text("EveryFile runs inside the macOS App Sandbox with zero network access. Grant access to your Home folder, projects, external drives, or any volume you want to search instantly.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                .padding(.top, 2)
            }

            Divider()

            AuthorFollowCard()
        }
        .padding(24)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct AuthorFollowCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("100% Free Forever — Zero Telemetry")
                .font(.subheadline.bold())
                .fixedSize(horizontal: false, vertical: true)
            Text("No paywalls, no trials, no background network calls. If EveryFile saves you time, follow Aung Myo Kyaw:")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Link("Follow on GitHub", destination: AppState.githubURL)
                    .buttonStyle(.bordered)
                Link("Follow on LinkedIn", destination: AppState.linkedInURL)
                    .buttonStyle(.bordered)
            }
        }
        .padding(14)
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
                .fixedSize(horizontal: false, vertical: true)
            AuthorFollowCard()
        }
        .padding(24)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}
