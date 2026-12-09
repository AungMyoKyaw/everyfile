import AppKit
import EveryFileCore
import SwiftUI

/// Custom floating panel that accepts key focus for typing and always dismisses on Escape.
private final class QuickFindPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// Floating Spotlight-style Quick-Find HUD (v2.0) summoned via Cmd+Option+Space.
/// Dismisses cleanly via Esc, clicking outside, Close button, or Cmd+Option+Space toggle.
@MainActor
final class QuickFindHUDController: NSObject, NSWindowDelegate {
    private let appState: AppState
    private let onExpandToMainWindow: (String) -> Void
    private var panel: QuickFindPanel?
    private let hudModel: QuickFindHUDModel

    init(appState: AppState, onExpandToMainWindow: @escaping (String) -> Void) {
        self.appState = appState
        self.onExpandToMainWindow = onExpandToMainWindow
        self.hudModel = QuickFindHUDModel(appState: appState)
        super.init()
    }

    func toggle() {
        if let panel, panel.isVisible {
            dismiss()
            return
        }
        show()
    }

    func dismiss() {
        panel?.orderOut(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        dismiss()
    }

    func show() {
        if panel == nil {
            let p = QuickFindPanel(
                contentRect: NSRect(x: 0, y: 0, width: 680, height: 440),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isMovableByWindowBackground = true
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = true
            p.delegate = self
            p.onEscape = { [weak self] in self?.dismiss() }

            let view = QuickFindHUDView(
                model: hudModel,
                onDismiss: { [weak self] in self?.dismiss() },
                onExpand: { [weak self] query in
                    self?.dismiss()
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
    private var searchTask: Task<Void, Never>?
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
        searchTask?.cancel()
        let q = query
        let opts = appState.options
        let manager = appState.indexManager

        searchTask = Task.detached(priority: .high) { [weak self] in
            let resp = manager.search(
                query: q,
                options: opts,
                sort: SortSpec(column: .name, ascending: true, foldersFirst: true),
                limit: 12
            )
            guard !resp.wasCancelled, !Task.isCancelled else { return }
            let resolved = resp.matches.prefix(12).map { manager.resolve($0) }
            await MainActor.run {
                guard let self else { return }
                self.elapsedMs = resp.elapsedMilliseconds
                self.results = resolved
                self.selectedIndex = resolved.isEmpty ? 0 : min(self.selectedIndex, resolved.count - 1)
            }
        }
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
                TextField("Fuzzy quick-find… (e.g. qfhud, ext:swift)", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17, weight: .regular))
                    .frame(minWidth: 0, maxWidth: .infinity)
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
                    .help("Clear query")
                }
                Text(String(format: "%.1f ms", model.elapsedMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(.quaternary.opacity(0.6), in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("Close Quick-Find (Esc)")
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
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(entry.parentPath)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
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

            HStack(spacing: 10) {
                Text("↩ Open  ·  ⇥ Full Table  ·  ⎋ Close")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 8)
                Button("Close", role: .cancel, action: onDismiss)
                    .controlSize(.small)
                    .fixedSize()
                Button("Open in Table") {
                    onExpand(model.query)
                }
                .controlSize(.small)
                .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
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
