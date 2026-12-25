import AppKit
import GatewayCore
import SwiftUI

/// Owns the menu bar item and the window. The app lives in the menu bar; it shows a Dock icon
/// only while its window is open.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var model: AppModel!
    private var statusItem: NSStatusItem!
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if activateRunningCopy() {
            NSApp.terminate(nil)
            return
        }
        // A client that disconnects mid-reply must not kill the app when the next write fails.
        signal(SIGPIPE, SIG_IGN)

        model = AppModel()
        NSApp.mainMenu = makeMainMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        model.onStatusChange = { [weak self] in self?.updateStatusItem() }
        updateStatusItem()
        model.notifier.onOpen = { [weak self] in
            self?.model.selection = .overview
            self?.showWindow()
        }
        model.launch()

        let firstLaunch = model.isFirstLaunch
        if firstLaunch || !launchedHidden { showWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        RunningProcesses.shared.terminateAll()
    }

    /// Opened at login, or with `--hidden`: stay in the menu bar.
    private var launchedHidden: Bool {
        if CommandLine.arguments.contains("--hidden") { return true }
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// If the app is already open, bring that copy forward. Returns true if there was one.
    private func activateRunningCopy() -> Bool {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }  // not bundled: a development run
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { $0 != NSRunningApplication.current }
        guard let other = others.first else { return false }
        other.activate()
        return true
    }

    // MARK: Menu bar item

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let state = model.serverState
        var symbol = state.isRunning ? "arrow.left.arrow.right.circle.fill" : "arrow.left.arrow.right.circle"
        if case .failed = state { symbol = "exclamationmark.circle" }
        // Something needs attention before requests can work.
        if state.isRunning && model.claude.account != .checking && !model.claude.isSignedIn { symbol = "exclamationmark.circle.fill" }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Claude Gateway: \(state.title)")
        image?.isTemplate = true  // follows the menu bar's light or dark look
        button.image = image
        button.toolTip = "Claude Gateway: \(statusLine)"
    }

    private var statusLine: String {
        switch model.serverState {
        case .running:
            if !model.claude.isInstalled && model.claude.account != .checking { return "Running, but Claude Code isn't installed" }
            if model.claude.account == .signedOut { return "Running, but Claude isn't signed in" }
            return "Running on port \(model.port)"
        case .failed(let message):
            return message
        default:
            return model.serverState.title
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        status.image = dotImage(model.serverState.color)
        status.isEnabled = false
        menu.addItem(status)
        let serving = NSMenuItem(title: model.servingSummary, action: nil, keyEquivalent: "")
        serving.isEnabled = false
        menu.addItem(serving)
        if let summary = model.usageSummary {
            let usage = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
            usage.isEnabled = false
            menu.addItem(usage)
        }
        menu.addItem(.separator())
        if model.serverState.isRunning || model.serverState == .starting {
            menu.addItem(item("Stop Gateway", #selector(stopGateway)))
        } else {
            menu.addItem(item("Start Gateway", #selector(startGateway)))
        }
        menu.addItem(item("Copy Base URL", #selector(copyBaseURL)))
        menu.addItem(.separator())
        menu.addItem(item("Open Claude Gateway", #selector(openWindow)))
        menu.addItem(.separator())
        let version = NSMenuItem(title: "Version \(AppModel.version)", action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        menu.addItem(item("Quit Claude Gateway", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func dotImage(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    @objc private func startGateway() { model.start() }
    @objc private func stopGateway() { model.stop() }
    @objc private func copyBaseURL() { model.copy(model.baseURL) }
    @objc private func openWindow() { showWindow() }
    @objc private func quit() {
        // macOS refuses to quit an app that has a sheet open.
        if let window, let sheet = window.attachedSheet { window.endSheet(sheet) }
        NSApp.terminate(nil)
    }

    // MARK: Window

    private func showWindow() {
        if window == nil {
            let hosting = NSHostingController(rootView: MainView().environment(model))
            let window = NSWindow(contentViewController: hosting)
            window.title = "Claude Gateway"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 1020, height: 560))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("Main")  // a new name when the default size grows
            self.window = window
        }
        model.refreshClaude()
        NSApp.setActivationPolicy(.regular)  // Dock icon and app switcher while the window is open
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)  // back to the menu bar only
    }

    /// A menu bar app still needs a main menu for the standard shortcuts (copy, paste, close, quit).
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let app = NSMenu()
        app.addItem(withTitle: "About Claude Gateway", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Claude Gateway", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(item("Quit Claude Gateway", #selector(quit), key: "q"))
        main.addItem(submenu: app)

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(submenu: edit)

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        main.addItem(submenu: window)
        NSApp.windowsMenu = window
        return main
    }
}

private extension NSMenu {
    func addItem(submenu: NSMenu) {
        let item = NSMenuItem()
        item.submenu = submenu
        addItem(item)
    }
}
