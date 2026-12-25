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
        case overview, serving, keys, log, settings

        var id: String { rawValue }
        var title: String {
            switch self {
            case .overview: return "Overview"
            case .serving: return "Serving"
            case .keys: return "API Keys"
            case .log: return "Log"
            case .settings: return "Settings"
            }
        }
        var symbol: String {
            switch self {
            case .overview: return "gauge.with.dots.needle.50percent"
            case .serving: return "cpu"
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

    /// From Info.plist. A bare development build has none.
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development build"
    static let defaultPort = 8086
    static let portRange = 1024...65535

    // MARK: State

    let log = LogStore()
    let gateway: Gateway
    private let privacy: PrivacyGuard
    /// Why requests are blocked, if they are.
    private(set) var privacyProblem: String?
    private let defaults = UserDefaults.standard
    /// Called when the menu bar icon should change.
    @ObservationIgnored var onStatusChange: (() -> Void)?
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    @ObservationIgnored private var servingLog: Task<Void, Never>?
    @ObservationIgnored private var accountWatch: Task<Void, Never>?

    var selection = Pane.overview
    private(set) var serverState = ServerState.stopped {
        didSet {
            onStatusChange?()
            updateSleepPrevention()
        }
    }
    private(set) var claude = ClaudeInstallation() {
        didSet {
            onStatusChange?()
            // At launch, after a Claude Code update and after signing in, its models may have changed.
            if claude != oldValue && claude.isSignedIn {
                syncModels()
                refreshUsage()
                checkPrivacy()
            }
            if claude.account != oldValue.account { gateway.closeIdleSessions() }
            if claude.account == .signedOut {
                usage = nil
                usageProblem = nil
                privacyProblem = nil
            }
        }
    }
    /// Shown while waiting for something the user does in Terminal.
    private(set) var claudeActivity: String?
    private(set) var catalog: ModelCatalog
    private(set) var keys: [APIKey]
    private(set) var isRefreshingModels = false
    private(set) var modelReport: String?
    private(set) var usage: ClaudeUsage?
    private(set) var usageDate: Date?
    private(set) var usageProblem: String?
    private(set) var isRefreshingUsage = false
    @ObservationIgnored private var usageAsked = Date.distantPast
    @ObservationIgnored private var usageTimer: Task<Void, Never>?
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
    /// Show a notification when the session's usage reaches certain levels.
    var usageAlerts: Bool {
        didSet {
            defaults.set(usageAlerts, forKey: "usageAlerts")
            if usageAlerts { prepareAlerts() }
        }
    }
    /// macOS doesn't let the app show notifications.
    private(set) var alertsBlocked = false
    @ObservationIgnored let notifier = UsageNotifier()
    @ObservationIgnored private var alertTracker: UsageAlertTracker
    @ObservationIgnored private var awakeActivity: NSObjectProtocol?
    @ObservationIgnored private var timerActivity: NSObjectProtocol?
    var appearance: Appearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: "appearance")
            applyAppearance()
        }
    }

    init() {
        defaults.register(defaults: ["port": Self.defaultPort, "lanAccess": false, "startOnLaunch": true, "usageAlerts": true])
        let savedPort = defaults.integer(forKey: "port")
        port = Self.portRange.contains(savedPort) ? savedPort : Self.defaultPort
        lanAccess = defaults.bool(forKey: "lanAccess")
        startOnLaunch = defaults.bool(forKey: "startOnLaunch")
        keepAwake = defaults.bool(forKey: "keepAwake")
        usageAlerts = defaults.bool(forKey: "usageAlerts")
        alertTracker = defaults.data(forKey: "alertTracker").flatMap { try? JSONDecoder().decode(UsageAlertTracker.self, from: $0) } ?? UsageAlertTracker()
        appearance = Appearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system
        let savedModels = defaults.data(forKey: "modelList").flatMap { try? JSONDecoder().decode([ClaudeModel].self, from: $0) }
        let whenUnasked = ModelCatalog.Selection(alias: defaults.string(forKey: "servingModel") ?? "sonnet",
                                                 effort: defaults.string(forKey: "effort") ?? ModelCatalog.defaultEffort)
        let savedCatalog = ModelCatalog(
            models: savedModels ?? [], defaults: whenUnasked,
            forced: ModelCatalog.Selection(alias: defaults.string(forKey: "forcedModel") ?? whenUnasked.alias,
                                           effort: defaults.string(forKey: "forcedEffort") ?? whenUnasked.effort),
            overridesClients: defaults.bool(forKey: "overridesClients"))
        defaults.removeObject(forKey: "models")  // the list format of earlier versions
        catalog = savedCatalog

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Claude Gateway", isDirectory: true)
        let keyStore = KeyStore(file: support.appendingPathComponent("api-keys.json"))
        keys = keyStore.keys
        privacy = PrivacyGuard(directory: support.appendingPathComponent("claude", isDirectory: true))
        gateway = Gateway(keys: keyStore, log: log, catalog: savedCatalog, privacy: privacy)
        gateway.onFailure = { [weak self] message in
            Task { @MainActor in self?.serverState = .failed(message) }
        }
        gateway.onRequestFinished = { [weak self] in
            Task { @MainActor in self?.refreshUsageSoon() }
        }
    }

    /// True the first time the app runs on this Mac.
    var isFirstLaunch: Bool {
        let seen = defaults.bool(forKey: "hasLaunched")
        defaults.set(true, forKey: "hasLaunched")
        return !seen
    }

    func launch() {
        log.info("Claude Gateway \(Self.version)")
        applyAppearance()
        refreshClaude()
        if startOnLaunch { start() }
        if usageAlerts { prepareAlerts() }
        // Without this, macOS slows down the timers of an app that has no window open.
        timerActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Serving requests and checking the usage")
        Task {
            while true {
                try? await Task.sleep(for: Self.usageCheckInterval)
                refreshUsage(ifOlderThan: Self.usageInterval)
            }
        }
        // The app can run for weeks while Claude Code updates itself, so look again now and then.
        Task {
            while true {
                try? await Task.sleep(for: .seconds(6 * 3600))
                refreshClaude()
                if claude.isSignedIn { syncModels() }
            }
        }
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

    /// Check a new Claude Code version now, so that the first request needn't wait for it.
    func checkPrivacy() {
        guard let cli = claude.path else { return }
        Task {
            do {
                try await privacy.verify(cli)
                privacyProblem = nil
                log.info("Privacy check passed: Claude Code adds no personal details to requests")
            } catch {
                privacyProblem = error.localizedDescription
                log.error(error.localizedDescription)
            }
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

    /// Change the mode, or the model and effort that go with it. No restart is needed: the gateway reads them at
    /// the start of each request, so the next one uses them and any running now finish as they began.
    func changeServing(_ change: (inout ModelCatalog) -> Void) {
        var updated = catalog
        change(&updated)
        guard updated != catalog else { return }
        catalog = updated
        gateway.catalog = updated
        defaults.set(updated.defaults.alias, forKey: "servingModel")
        defaults.set(updated.defaults.effort, forKey: "effort")
        defaults.set(updated.forced.alias, forKey: "forcedModel")
        defaults.set(updated.forced.effort, forKey: "forcedEffort")
        defaults.set(updated.overridesClients, forKey: "overridesClients")
        onStatusChange?()
        // Log where the choice ends up, not every stop on the way.
        servingLog?.cancel()
        servingLog = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { log.info(servingSummary) }
        }
    }

    /// For example "Clients choose, default Sonnet 5.6, Low effort".
    var servingSummary: String {
        let model = catalog.servingModel
        let choice = catalog.effort(for: model).map { "\(model.name), \(ModelCatalog.label(forEffort: $0)) effort" } ?? model.name
        return catalog.overridesClients ? "All clients get \(choice)" : "Clients choose, default \(choice)"
    }

    /// Take over Claude Code's current models and effort levels. Keeps the present list if that fails.
    func syncModels() {
        guard !isRefreshingModels else { return }
        guard let cli = claude.path else {
            modelReport = "Claude Code isn't installed."
            return
        }
        isRefreshingModels = true
        Task {
            defer { isRefreshingModels = false }
            let result = await Task.detached { Result { try ClaudeCLI.models(executable: cli) } }.value
            switch result {
            case .failure(let error):
                modelReport = "Could not get the models from Claude Code: \(error.localizedDescription)"
                log.warning(modelReport ?? "")
            case .success(let models):
                let before = catalog
                let updated = ModelCatalog(models: models, defaults: before.defaults, forced: before.forced, overridesClients: before.overridesClients)
                catalog = updated
                gateway.catalog = updated
                if let data = try? JSONEncoder().encode(models) { defaults.set(data, forKey: "modelList") }

                let added = updated.models.filter { model in !before.models.contains { $0.id == model.id } }.map(\.name)
                let removed = before.models.filter { model in !updated.models.contains { $0.id == model.id } }.map(\.name)
                var changes: [String] = []
                if !added.isEmpty { changes.append("Added \(added.joined(separator: ", ")).") }
                if !removed.isEmpty { changes.append("Removed \(removed.joined(separator: ", ")).") }
                let version = claude.version?.split(separator: " ").first.map { " \($0)" } ?? ""  // "2.1.357 (Claude Code)"
                let time = Date().formatted(date: .omitted, time: .shortened)
                modelReport = (["In sync with Claude Code\(version) at \(time)."] + changes).joined(separator: " ")
                if updated != before { log.info("Models synced with Claude Code. \(changes.joined(separator: " "))") }
            }
        }
    }

    // MARK: Usage

    /// Asking takes Claude Code about a second and no tokens. Still, a busy gateway needn't ask more often than this.
    static let usageInterval: TimeInterval = 60
    /// Also ask this often while nothing happens here: the limits are shared with claude.ai and other apps.
    private static let usageCheckInterval = Duration.seconds(300)
    /// A first failure counts only if a second try fails too. Right after the Mac wakes, the network takes a moment.
    private static let usageRetryDelay = Duration.seconds(15)

    /// Ask Claude Code how much of the limits is used, unless that was done less than `age` seconds ago.
    func refreshUsage(ifOlderThan age: TimeInterval = 0) {
        guard let cli = claude.path, claude.isSignedIn, !isRefreshingUsage, Date().timeIntervalSince(usageAsked) >= age else { return }
        isRefreshingUsage = true
        usageAsked = Date()
        Task {
            defer { isRefreshingUsage = false }
            func ask() async -> Result<ClaudeUsage, Error> {
                await Task.detached { Result { try ClaudeCLI.usage(executable: cli) } }.value
            }
            var result = await ask()
            if case .failure = result, usageProblem == nil {
                try? await Task.sleep(for: Self.usageRetryDelay)
                result = await ask()
            }
            guard claude.isSignedIn else { return }  // signed out meanwhile
            switch result {
            case .success(let latest):
                if usageProblem != nil {
                    log.info("Usage checks work again")
                    notifier.removeProblem()
                }
                usage = latest
                usageDate = Date()
                usageProblem = nil
                alertIfDue()
            case .failure(let error):
                // Say it once, then stay quiet until a check works again.
                let isNew = usageProblem == nil
                usageProblem = error.localizedDescription
                guard isNew else { return }
                log.warning("Could not get the usage from Claude Code: \(error.localizedDescription)")
                if usageAlerts { notify { try await $0.showProblem() } }
            }
        }
    }

    /// Get permission for notifications, so that macOS asks now and not when the first alert is due.
    private func prepareAlerts() {
        Task {
            alertsBlocked = await !notifier.requestPermission()
            alertIfDue()
        }
    }

    /// Notify if the usage has reached a new level.
    private func alertIfDue() {
        guard usageAlerts, !alertsBlocked, let usage, let alert = alertTracker.alert(for: usage) else { return }
        if let data = try? JSONEncoder().encode(alertTracker) { defaults.set(data, forKey: "alertTracker") }
        show(alert)
    }

    /// Show what the alert for a level looks like, with the week's real usage.
    func showSampleAlert(level: Int) {
        let session = usage?.limits.first { $0.kind == "session" }
        show(UsageAlert(level: level, session: .init(kind: "session", percent: Double(level), resetsAt: session?.resetsAt),
                        week: usage?.limits.first { $0.kind == "weekly_all" }))
    }

    private func show(_ alert: UsageAlert) { notify { try await $0.show(alert) } }

    private func notify(_ show: @escaping @MainActor (UsageNotifier) async throws -> Void) {
        Task {
            alertsBlocked = await !notifier.requestPermission()
            guard !alertsBlocked else { return }
            do {
                try await show(notifier)
            } catch {
                log.warning("Could not show a notification: \(error.localizedDescription)")
            }
        }
    }

    /// After a request: at once, or as soon as the last time is a minute ago. Requests in between share that one.
    private func refreshUsageSoon() {
        guard usageTimer == nil else { return }
        let wait = max(0, Self.usageInterval - Date().timeIntervalSince(usageAsked))
        usageTimer = Task {
            try? await Task.sleep(for: .seconds(wait))
            usageTimer = nil
            refreshUsage()
        }
    }

    /// For example "Current session 7%, This week 4%". Leaves out limits that have been reset since.
    var usageSummary: String? {
        let parts = (usage?.limits ?? []).filter { ($0.resetsAt ?? .distantFuture) > Date() }.map { "\($0.name) \(Int($0.percent.rounded()))%" }
        return parts.isEmpty ? nil : "Used: " + parts.joined(separator: ", ")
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
