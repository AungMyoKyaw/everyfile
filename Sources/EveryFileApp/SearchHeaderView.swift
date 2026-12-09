import EveryFileCore
import SwiftUI

struct SearchHeaderView: View {
    @Bindable var appState: AppState
    let onTogglePreview: () -> Void
    let onOpenSettings: () -> Void
    let onFocusTable: () -> Void

    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Fuzzy search every file… (e.g. qfhud, ext:swift !test)", text: $appState.queryText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14, design: .monospaced))
                        .focused($isSearchFocused)
                        .onSubmit { onFocusTable() }

                    if !appState.queryText.isEmpty {
                        Button {
                            appState.queryText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))

                // Match-mode toggles
                HStack(spacing: 4) {
                    modeToggle("Aa", active: appState.options.caseSensitive, help: "Match Case (case:)") {
                        appState.options.caseSensitive.toggle()
                    }
                    modeToggle(".*", active: appState.options.regex, help: "Regular Expression (regex:)") {
                        appState.options.regex.toggle()
                    }
                    modeToggle("/", active: appState.options.matchPath, help: "Match Full Path (path:)") {
                        appState.options.matchPath.toggle()
                    }
                    modeToggle("~", active: appState.options.fuzzy, help: "Fuzzy Subsequence (fuzzy:)") {
                        appState.options.fuzzy.toggle()
                    }
                }

                Divider().frame(height: 18)

                Button(action: onTogglePreview) {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(appState.previewVisible ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help("Toggle Quick Look Preview (⌘P)")

                Button {
                    appState.rescanAll()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Rescan Indexed Volumes")

                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Settings (⌘,)")
            }

            // Quick Filter Bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(QuickFilter.allCases) { filter in
                        Button {
                            appState.selectedFilter = filter
                        } label: {
                            Text(filter.rawValue)
                                .font(.system(size: 11.5, weight: appState.selectedFilter == filter ? .semibold : .regular))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(
                                    appState.selectedFilter == filter
                                        ? Color.accentColor.opacity(0.2)
                                        : Color.secondary.opacity(0.1),
                                    in: Capsule()
                                )
                                .foregroundStyle(appState.selectedFilter == filter ? Color.accentColor : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onAppear { isSearchFocused = true }
    }

    private func modeToggle(_ label: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .frame(minWidth: 24, minHeight: 22)
                .background(active ? Color.accentColor.opacity(0.22) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(active ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: 1)
                )
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

struct StatusBarView: View {
    var appState: AppState

    var body: some View {
        HStack(spacing: 12) {
            statusIndicator
            Text("\(appState.matchedIDs.count.formatted()) of \(appState.totalIndexed.formatted()) items")
                .monospacedDigit()
            Text(String(format: "%.1f ms", appState.lastSearchMs))
                .foregroundStyle(.secondary)
                .monospacedDigit()

            if !appState.selectedIDs.isEmpty {
                Divider().frame(height: 12)
                Text("\(appState.selectedIDs.count) selected (\(ByteCountFormatter.string(fromByteCount: Int64(appState.selectedTotalBytes), countStyle: .file)))")
                    .monospacedDigit()
            }

            Spacer()

            Text(String(format: "Index: %.1f MB", appState.estimatedMemoryMB))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch appState.indexStatus {
        case .idle:
            Circle().fill(.gray).frame(width: 7, height: 7)
        case .loadingSnapshot:
            ProgressView().controlSize(.mini)
            Text("Loading snapshot…")
        case .scanning(let count):
            ProgressView().controlSize(.mini)
            Text("Scanning \(count.formatted())…")
        case .ready:
            Circle().fill(.green).frame(width: 7, height: 7)
        }
    }
}
