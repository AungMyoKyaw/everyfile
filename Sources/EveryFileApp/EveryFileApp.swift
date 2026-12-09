import AppKit
import Foundation

@main
@MainActor
final class EveryFileAppDelegate: NSObject, NSApplicationDelegate {
    private var appState: AppState!
    private var mainWindowController: MainWindowController!
    private var quickFindHUD: QuickFindHUDController!
    private var statusItem: NSStatusItem?
    private var hotKey: GlobalHotKey?

    static func main() {
        let app = NSApplication.shared
        let delegate = EveryFileAppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        appState = AppState()
        mainWindowController = MainWindowController(appState: appState)
        quickFindHUD = QuickFindHUDController(appState: appState) { [weak self] query in
            guard let self else { return }
            self.appState.queryText = query
            self.mainWindowController.summonWindow()
        }

        setupMainMenu()
        setupMenuBarItem()

        hotKey = GlobalHotKey { [weak self] in
            self?.mainWindowController.summonWindow()
        }
        hotKey?.registerDefault()
        hotKey?.registerQuickFindHUD { [weak self] in
            self?.quickFindHUD.toggle()
        }

        let hasInitialQuery: Bool
        if let qIdx = CommandLine.arguments.firstIndex(of: "--query"),
           qIdx + 1 < CommandLine.arguments.count {
            appState.queryText = CommandLine.arguments[qIdx + 1]
            hasInitialQuery = true
        } else {
            hasInitialQuery = false
        }

        mainWindowController.summonWindow()
        if !CommandLine.arguments.contains("--ui-testing") {
            if !hasInitialQuery && !CommandLine.arguments.contains("--skip-onboarding") {
                mainWindowController.presentOnboardingIfNeeded()
            }
            appState.startInitialIndexing()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindowController.summonWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState.flushOnQuit()
    }

    private func setupMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "EveryFile")
        let menu = NSMenu()
        menu.addItem(withTitle: "Show EveryFile (⌥Space)", action: #selector(showMainWindow), keyEquivalent: "")
        menu.addItem(withTitle: "Quick-Find HUD (⌘⌥Space)", action: #selector(toggleQuickFindHUD), keyEquivalent: "")
        menu.addItem(withTitle: "Find Duplicate Files", action: #selector(findDuplicates), keyEquivalent: "")
        menu.addItem(withTitle: "Rescan Volumes", action: #selector(rescanVolumes), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "About EveryFile & Follow Author", action: #selector(openAbout), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit EveryFile", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About EveryFile", action: #selector(openAbout), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide EveryFile", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit EveryFile", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let toolsMenuItem = NSMenuItem()
        let toolsMenu = NSMenu(title: "Tools")
        let renameItem = NSMenuItem(title: "Batch Rename Selected…", action: #selector(openBatchRename), keyEquivalent: "R")
        renameItem.keyEquivalentModifierMask = [.command, .shift]
        toolsMenu.addItem(renameItem)
        toolsMenu.addItem(withTitle: "Undo Last Batch Rename", action: #selector(undoBatchRename), keyEquivalent: "")
        toolsMenu.addItem(.separator())
        toolsMenu.addItem(withTitle: "Find Duplicate Files (SHA-256)", action: #selector(findDuplicates), keyEquivalent: "d")
        toolsMenu.addItem(withTitle: "Quick-Find HUD", action: #selector(toggleQuickFindHUD), keyEquivalent: "")
        toolsMenuItem.submenu = toolsMenu
        mainMenu.addItem(toolsMenuItem)

        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Toggle Preview Pane", action: #selector(togglePreview), keyEquivalent: "p")
        viewMenu.addItem(withTitle: "Rescan Volumes", action: #selector(rescanVolumes), keyEquivalent: "r")
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func showMainWindow() {
        mainWindowController.summonWindow()
    }

    @objc private func toggleQuickFindHUD() {
        quickFindHUD.toggle()
    }

    @objc private func openBatchRename() {
        mainWindowController.presentBatchRenameForSelection()
    }

    @objc private func undoBatchRename() {
        mainWindowController.undoLastBatchRename()
    }

    @objc private func findDuplicates() {
        appState.queryText = "sha256dupe:"
        mainWindowController.summonWindow()
    }

    @objc private func togglePreview() {
        mainWindowController.togglePreview()
    }

    @objc private func rescanVolumes() {
        appState.rescanAll()
    }

    @objc private func openSettings() {
        mainWindowController.openSettings()
    }

    @objc private func openAbout() {
        mainWindowController.openAbout()
    }
}
