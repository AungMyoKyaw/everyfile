import AppKit
import EveryFileCore
import SwiftUI

/// Floating Spotlight-style Quick-Find HUD (v2.0) summoned via Cmd+Option+Space.
@MainActor
final class QuickFindHUDController {
    private let appState: AppState
    private let onExpandToMainWindow: (String) -> Void
    private var panel: NSPanel?
    private let hudModel: QuickFindHUDModel

    init(appState: AppState, onExpandToMainWindow: @escaping (String) -> Void) {
        self.appState = appState
        self.onExpandToMainWindow = onExpandToMainWindow
        self.hudModel = QuickFindHUDModel(appState: appState)
    }

    func toggle() {
        if let panel, panel.isVisible {
            panel.orderOut(nil)
            return
        }
        show()
    }

    func show() {
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.titleVisibility = .hidden
            p.titlebarAppearsTransparent = true
            p.isFloatingPanel = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isMovableByWindowBackground = true
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isReleasedWhenClosed = false

            let view = QuickFindHUDView(
                model: hudModel,
                onDismiss: { [weak p] in p?.orderOut(nil) },
                onExpand: { [weak self, weak p] query in
                    p?.orderOut(nil)
                    self?.onExpandToMainWindow(query)
                }
            )
            p.contentView = NSHostingView(rootView: view)
            panel = p
        }

        guard let panel else { return }
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            let x = frame.midX - panel.frame.width / 2
            let y = frame.maxY - panel.frame.height - 90
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
        hudModel.refresh()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
}

@MainActor
@Observable
final class QuickFindHUDModel {
    private let appState: AppState
    var query: String = "" {
        didSet { refresh() }
    }
    var results: [ResolvedEntry] = []
    var selectedIndex: Int = 0
    var elapsedMs: Double = 0

    init(appState: AppState) {
        self.appState = appState
    }

    func refresh() {
        let resp = appState.indexManager.search(
            query: query,
            options: appState.options,
            sort: SortSpec(column: .name, ascending: true, foldersFirst: true),
            limit: 12
        )
        elapsedMs = resp.elapsedMilliseconds
        results = resp.matches.prefix(12).map { appState.indexManager.resolve($0) }
        selectedIndex = results.isEmpty ? 0 : min(selectedIndex, results.count - 1)
    }

    func moveSelection(delta: Int) {
        guard !results.isEmpty else { return }
        selectedIndex = max(0, min(results.count - 1, selectedIndex + delta))
    }

    func openSelected(reveal: Bool = false) {
        guard results.indices.contains(selectedIndex) else { return }
        let url = URL(fileURLWithPath: results[selectedIndex].fullPath)
        if reveal {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}

struct QuickFindHUDView: View {
    @Bindable var model: QuickFindHUDModel
    let onDismiss: () -> Void
    let onExpand: (String) -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "bolt.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                TextField("EveryFile Quick-Find (Everything 1.5 syntax)…", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 18, weight: .regular))
                    .focused($isFocused)
                    .onSubmit {
                        model.openSelected(reveal: false)
                        onDismiss()
                    }
                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                Text(String(format: "%.1f ms", model.elapsedMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            Divider()

            if model.results.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Text("No matching files")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(model.results.enumerated()), id: \.element.entryId) { idx, entry in
                            HStack(spacing: 10) {
                                Image(systemName: entry.isDirectory ? "folder.fill" : "doc")
                                    .foregroundStyle(entry.isDirectory ? .blue : .secondary)
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .lineLimit(1)
                                    Text(entry.parentPath)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                }
                                Spacer()
                                if entry.isDatalessCloud {
                                    Image(systemName: "icloud")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                idx == model.selectedIndex
                                    ? Color.accentColor.opacity(0.22)
                                    : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                model.selectedIndex = idx
                                model.openSelected(reveal: false)
                                onDismiss()
                            }
                        }
                    }
                    .padding(8)
                }
            }

            Divider()

            HStack {
                Text("↩ Open  ·  ⌘↩ Reveal  ·  ⇥ Full Table  ·  ⎋ Close")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open in Table") {
                    onExpand(model.query)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .onAppear { isFocused = true }
        .onKeyPress(.upArrow) { model.moveSelection(delta: -1); return .handled }
        .onKeyPress(.downArrow) { model.moveSelection(delta: 1); return .handled }
        .onKeyPress(.escape) { onDismiss(); return .handled }
        .onKeyPress(.tab) { onExpand(model.query); return .handled }
    }
}
