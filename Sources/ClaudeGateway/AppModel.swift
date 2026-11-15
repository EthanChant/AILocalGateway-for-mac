import AppKit
import GatewayCore
import Observation
import ServiceManagement

/// The app's state: settings, the gateway, and what the views show.
@MainActor
@Observable
final class AppModel {
    enum ServerState: Equatable {
        case stopped
        case starting
        case running(since: Date)
        case failed(String)

        var title: String {
            switch self {
            case .stopped: return "Stopped"
            case .starting: return "Starting…"
            case .running: return "Running"
            case .failed: return "Couldn't start"
            }
        }

        var color: NSColor {
            switch self {
            case .stopped: return .systemGray
            case .starting: return .systemOrange
            case .running: return .systemGreen
            case .failed: return .systemRed
            }
        }

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    enum Pane: String, CaseIterable, Identifiable {
        case overview, models, keys, log, settings

        var id: String { rawValue }
        var title: String {
            switch self {
            case .overview: return "Overview"
            case .models: return "Models"
            case .keys: return "API Keys"
            case .log: return "Log"
            case .settings: return "Settings"
            }
        }
        var symbol: String {
            switch self {
            case .overview: return "gauge.with.dots.needle.50percent"
            case .models: return "cpu"
            case .keys: return "key"
            case .log: return "text.alignleft"
            case .settings: return "gearshape"
            }
        }
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
    }

    static let defaultPort = 8086
    static let portRange = 1024...65535

    // MARK: State

    let log = LogStore()
    let gateway: Gateway
    private let defaults = UserDefaults.standard
    /// Called when the menu bar icon should change.
    @ObservationIgnored var onStatusChange: (() -> Void)?
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    @ObservationIgnored private var accountWatch: Task<Void, Never>?

    var selection = Pane.overview
    private(set) var serverState = ServerState.stopped {
        didSet {
            onStatusChange?()
            updateSleepPrevention()
        }
    }
    private(set) var claude = ClaudeInstallation() { didSet { onStatusChange?() } }
    /// Shown while waiting for something the user does in Terminal.
    private(set) var claudeActivity: String?
    private(set) var catalog: ModelCatalog
    private(set) var keys: [APIKey]
    private(set) var isRefreshingModels = false
    private(set) var modelReport: String?
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var networkAddresses = lanAddresses()
    /// Bumped by Clear in the Log pane.
    private(set) var logGeneration = 0
    var alertMessage: String?

    private(set) var port: Int
    private(set) var lanAccess: Bool
    var startOnLaunch: Bool { didSet { defaults.set(startOnLaunch, forKey: "startOnLaunch") } }
    /// Keep the Mac from going to sleep by itself while the gateway runs, so clients can always reach it.
    var keepAwake: Bool {
        didSet {
            defaults.set(keepAwake, forKey: "keepAwake")
            updateSleepPrevention()
        }
    }
    @ObservationIgnored private var awakeActivity: NSObjectProtocol?
    var appearance: Appearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: "appearance")
            applyAppearance()
        }
    }

    init() {
        defaults.register(defaults: ["port": Self.defaultPort, "lanAccess": false, "startOnLaunch": true])
        let savedPort = defaults.integer(forKey: "port")
        port = Self.portRange.contains(savedPort) ? savedPort : Self.defaultPort
        lanAccess = defaults.bool(forKey: "lanAccess")
        startOnLaunch = defaults.bool(forKey: "startOnLaunch")
        keepAwake = defaults.bool(forKey: "keepAwake")
        appearance = Appearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system
        let savedCatalog = ModelCatalog(cliNames: defaults.dictionary(forKey: "models") as? [String: String] ?? [:])
        catalog = savedCatalog

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Claude Gateway", isDirectory: true)
        let keyStore = KeyStore(file: support.appendingPathComponent("api-keys.json"))
        keys = keyStore.keys
        gateway = Gateway(keys: keyStore, log: log, catalog: savedCatalog)
        gateway.onFailure = { [weak self] message in
            Task { @MainActor in self?.serverState = .failed(message) }
        }
    }

    /// True the first time the app runs on this Mac.
    var isFirstLaunch: Bool {
        let seen = defaults.bool(forKey: "hasLaunched")
        defaults.set(true, forKey: "hasLaunched")
        return !seen
    }

    func launch() {
        applyAppearance()
        refreshClaude()
        if startOnLaunch { start() }
    }

    // MARK: Gateway

    var baseURL: String { "http://127.0.0.1:\(port)/v1" }
    var networkURLs: [String] { networkAddresses.map { "http://\($0):\(port)/v1" } }

    func start() {
        guard !serverState.isRunning, serverState != .starting else { return }
        serverState = .starting
        let port = UInt16(port), lanAccess = lanAccess
        enqueue {
            do {
                try await self.gateway.start(port: port, lanAccess: lanAccess)
                self.serverState = .running(since: Date())
            } catch {
                let message = error.localizedDescription
                self.log.error("Could not start on port \(port): \(message)")
                self.serverState = .failed(message)
            }
        }
    }

    func stop() {
        enqueue {
            await self.gateway.stop()
            self.serverState = .stopped
        }
    }

    func restart() {
        stop()
        enqueue { self.start() }
    }

    /// Run gateway start/stop steps one after another, in the order they were asked for.
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = lifecycle
        lifecycle = Task {
            await previous?.value
            await operation()
        }
    }

    /// Change the port or network access. A running gateway restarts to pick it up.
    func setNetwork(port newPort: Int, lanAccess newLanAccess: Bool) {
        guard Self.portRange.contains(newPort), newPort != port || newLanAccess != lanAccess else { return }
        port = newPort
        lanAccess = newLanAccess
        defaults.set(newPort, forKey: "port")
        defaults.set(newLanAccess, forKey: "lanAccess")
        networkAddresses = lanAddresses()
        onStatusChange?()
        if serverState.isRunning || serverState == .starting {
            restart()
        } else if case .failed = serverState {
            serverState = .stopped
            start()
        }
    }

    // MARK: Claude Code

    /// Re-check the CLI and the sign-in.
    func refreshClaude() {
        Task {
            let found = await Task.detached { ClaudeInstallation.inspect() }.value
            claude = found
            gateway.cliPath = found.path
            networkAddresses = lanAddresses()
        }
    }

    func installClaude() {
        do {
            try ClaudeInstallation.openInstaller()
            watchClaude("Waiting for the installer in Terminal…") { $0.isInstalled }
        } catch {
            alertMessage = "Could not open Terminal: \(error.localizedDescription)"
        }
    }

    func signIn() {
        guard let cli = claude.path else { return }
        do {
            try ClaudeInstallation.openSignIn(cli: cli)
            watchClaude("Waiting for sign-in in Terminal…") { $0.isSignedIn }
        } catch {
            alertMessage = "Could not open Terminal: \(error.localizedDescription)"
        }
    }

    func signOut() {
        guard let cli = claude.path else { return }
        claudeActivity = "Signing out…"
        Task {
            await Task.detached { ClaudeInstallation.signOut(cli: cli) }.value
            claudeActivity = nil
            refreshClaude()
        }
    }

    func stopWaitingForClaude() {
        accountWatch?.cancel()
        accountWatch = nil
        claudeActivity = nil
        refreshClaude()
    }

    /// Check every few seconds until `done` holds (the user finished in Terminal), for up to ten minutes.
    private func watchClaude(_ activity: String, until done: @escaping (ClaudeInstallation) -> Bool) {
        accountWatch?.cancel()
        claudeActivity = activity
        accountWatch = Task {
            for _ in 0..<200 {
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { return }
                let found = await Task.detached { ClaudeInstallation.inspect() }.value
                if Task.isCancelled { return }
                claude = found
                gateway.cliPath = found.path
                if done(found) { break }
            }
            claudeActivity = nil
        }
    }

    // MARK: Models

    /// Ask the CLI what each family ("sonnet", "opus", ...) points to now, and serve those.
    func refreshModels() {
        guard !isRefreshingModels else { return }
        guard let cli = claude.path else {
            modelReport = "Claude Code isn't installed."
            return
        }
        isRefreshingModels = true
        let before = catalog
        Task {
            var names: [String: String] = [:]
            var failures: [String] = []
            await withTaskGroup(of: (String, Result<String, Error>).self) { group in
                for family in ModelCatalog.families {
                    group.addTask {
                        do {
                            return (family, .success(try await ClaudeCLI.resolveAlias(family, executable: cli)))
                        } catch {
                            return (family, .failure(error))
                        }
                    }
                }
                for await (family, result) in group {
                    switch result {
                    case .success(let name): names[family] = name
                    case .failure(let error): failures.append("\(family.capitalized): \(error.localizedDescription)")
                    }
                }
            }
            // Families that could not be checked keep what they had.
            let updated = ModelCatalog(cliNames: before.cliNames.merging(names) { _, new in new })
            catalog = updated
            gateway.catalog = updated
            defaults.set(updated.cliNames, forKey: "models")

            let changed = ModelCatalog.families.filter { before.cliNames[$0] != updated.cliNames[$0] }
            var report = changed.isEmpty
                ? "Up to date."
                : "Updated: " + changed.map { "\($0.capitalized) is now \(updated.cliNames[$0] ?? "")" }.joined(separator: ", ")
                    + ". Clients using an old model ID need the new one."
            if !failures.isEmpty { report += "\nCould not check " + failures.sorted().joined(separator: "; ") }
            modelReport = report
            log.info("Models refreshed. \(report.replacingOccurrences(of: "\n", with: " "))")
            isRefreshingModels = false
        }
    }

    // MARK: API keys

    @discardableResult
    func addKey(name: String) -> APIKey {
        let key = gateway.keys.add(name: name)
        keys = gateway.keys.keys
        log.info("API key \"\(key.name)\" added")
        return key
    }

    /// Change a key's name or value. Throws `KeyStore.EditError` if the new value isn't acceptable.
    func updateKey(_ key: APIKey, name: String, value: String) throws {
        let updated = try gateway.keys.update(id: key.id, name: name, key: value)
        keys = gateway.keys.keys
        log.info(updated.key == key.key
                 ? "API key \"\(key.name)\" renamed to \"\(updated.name)\""
                 : "API key \"\(updated.name)\" changed; its old value no longer works")
    }

    func revokeKey(_ key: APIKey) {
        gateway.keys.remove(id: key.id)
        keys = gateway.keys.keys
        log.info("API key \"\(key.name)\" revoked")
    }

    // MARK: Log

    func clearLog() {
        log.clear()
        logGeneration += 1
    }

    /// The whole log as text, for Copy and Save.
    func logText() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return log.entries(from: 0)
            .map { "\(formatter.string(from: $0.date)) \($0.level.rawValue) \($0.message)" }
            .joined(separator: "\n")
    }

    // MARK: App settings

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            alertMessage = "Could not change the login item: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Hold a "don't idle-sleep" request with macOS exactly while the setting is on and the gateway runs.
    /// The display may still sleep, and closing the lid or choosing Sleep still sleeps the Mac.
    private func updateSleepPrevention() {
        let wanted = keepAwake && serverState.isRunning
        if wanted, awakeActivity == nil {
            awakeActivity = ProcessInfo.processInfo.beginActivity(
                options: .idleSystemSleepDisabled, reason: "Claude Gateway is serving requests")
            log.info("Keeping the Mac awake while the gateway runs")
        } else if !wanted, let activity = awakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            awakeActivity = nil
            log.info("The Mac may sleep again")
        }
    }

    private func applyAppearance() {
        switch appearance {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
