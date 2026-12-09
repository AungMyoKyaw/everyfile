import AppKit
import SwiftUI

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    private let appState: AppState
    private let tableVC: ResultsTableViewController
    private let previewVC = QuickLookPaneController()
    private let splitView = NSSplitView()
    private var previewItemView: NSView?
    private var settingsWindow: NSWindow?
    private var aboutWindow: NSWindow?

    init(appState: AppState) {
        self.appState = appState
        self.tableVC = ResultsTableViewController(appState: appState)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "EveryFile"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.minSize = NSSize(width: 720, height: 420)
        win.center()
        win.isReleasedWhenClosed = false

        super.init(window: win)
        win.delegate = self
        setupContent()

        appState.onResultsChanged = { [weak self] in
            self?.tableVC.reloadResults()
        }
        tableVC.onSelectionChanged = { [weak self] url in
            guard let self, self.appState.previewVisible else { return }
            self.previewVC.updatePreview(url: url)
        }
        tableVC.onRequestBatchRename = { [weak self] paths in
            self?.presentBatchRename(paths: paths)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupContent() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let headerView = NSHostingView(rootView: SearchHeaderView(
            appState: appState,
            onTogglePreview: { [weak self] in self?.togglePreview() },
            onOpenSettings: { [weak self] in self?.openSettings() },
            onFocusTable: { [weak self] in self?.tableVC.focusTable() }
        ))
        headerView.translatesAutoresizingMaskIntoConstraints = false

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.translatesAutoresizingMaskIntoConstraints = false
        splitView.addArrangedSubview(tableVC.view)

        let statusBar = NSHostingView(rootView: StatusBarView(appState: appState))
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerView)
        root.addSubview(splitView)
        root.addSubview(statusBar)

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            headerView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            splitView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            splitView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        window?.contentView = root
    }

    func togglePreview() {
        appState.previewVisible.toggle()
        if appState.previewVisible {
            let pView = previewVC.view
            pView.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
            splitView.addArrangedSubview(pView)
            previewItemView = pView
            previewVC.updatePreview(url: appState.primarySelectedURL)
        } else if let pView = previewItemView {
            splitView.removeArrangedSubview(pView)
            pView.removeFromSuperview()
            previewItemView = nil
        }
    }

    func summonWindow() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func openSettings() {
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "EveryFile Settings"
        win.contentView = NSHostingView(rootView: SettingsView(appState: appState))
        win.center()
        win.isReleasedWhenClosed = false
        settingsWindow = win
        win.makeKeyAndOrderFront(nil)
    }

    func openAbout() {
        if let existing = aboutWindow {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let hostingView = NSHostingView(rootView: AboutEveryFileView())
        hostingView.sizingOptions = [.intrinsicContentSize]
        let fitSize = hostingView.fittingSize
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: fitSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "About EveryFile"
        win.contentView = hostingView
        win.setContentSize(fitSize)
        win.center()
        win.isReleasedWhenClosed = false
        aboutWindow = win
        win.makeKeyAndOrderFront(nil)
    }

    func presentBatchRenameForSelection() {
        let paths = appState.selectedIDs.map { appState.indexManager.resolve($0).fullPath }
        guard !paths.isEmpty else { return }
        presentBatchRename(paths: paths)
    }

    func presentBatchRename(paths: [String]) {
        guard let hostWindow = window, !paths.isEmpty else { return }
        let sheet = DismissableSheetWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 470),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        sheet.title = "Batch Rename"
        sheet.onEscape = { [weak hostWindow, weak sheet] in
            guard let hostWindow, let sheet else { return }
            hostWindow.endSheet(sheet)
        }
        sheet.contentView = NSHostingView(rootView: BatchRenameSheet(
            paths: paths,
            renamer: appState.batchRenamer,
            onCompleted: { [weak self] in self?.appState.rescanAll() },
            onDismiss: { [weak hostWindow, weak sheet] in
                guard let hostWindow, let sheet else { return }
                hostWindow.endSheet(sheet)
            }
        ))
        hostWindow.beginSheet(sheet)
    }

    func undoLastBatchRename() {
        if (try? appState.batchRenamer.undoLast()) != nil {
            appState.rescanAll()
        }
    }

    func presentOnboardingIfNeeded() {
        guard appState.showOnboarding, let hostWindow = window else { return }
        let sheet = DismissableSheetWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        sheet.onEscape = { [weak self, weak hostWindow, weak sheet] in
            self?.appState.showOnboarding = false
            guard let hostWindow, let sheet else { return }
            hostWindow.endSheet(sheet)
        }
        let hostingView = NSHostingView(rootView: OnboardingView(appState: appState) { [weak hostWindow, weak sheet] in
            guard let hostWindow, let sheet else { return }
            hostWindow.endSheet(sheet)
        })
        hostingView.sizingOptions = [.intrinsicContentSize]
        sheet.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        sheet.setContentSize(hostingView.fittingSize)
        hostWindow.beginSheet(sheet)
    }

    // Closing the window hides to menu bar so the RAM index stays warm
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}

private final class DismissableSheetWindow: NSWindow {
    var onEscape: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}
