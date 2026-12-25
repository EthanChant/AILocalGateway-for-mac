import GatewayCore
import SwiftUI
import UniformTypeIdentifiers

/// The main window: a sidebar of panes and the selected pane beside it.
struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            List(AppModel.Pane.allCases, selection: $model.selection) { pane in
                Label(pane.title, systemImage: pane.symbol).tag(pane)
            }
            .listStyle(.sidebar)
            .frame(width: 170)
            Divider()
            Group {
                switch model.selection {
                case .overview: OverviewPane()
                case .serving: ServingPane()
                case .keys: KeysPane()
                case .log: LogPane()
                case .settings: SettingsPane()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 860, minHeight: 460)
        .alert("Claude Gateway", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}

/// A value with a Copy button, for URLs and ids.
private struct CopyableValue: View {
    @Environment(AppModel.self) private var model
    let text: String
    @Local private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            Text(text).font(.body.monospaced()).textSelection(.enabled)
            Button(copied ? "Copied" : "Copy") {
                model.copy(text)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            }
            .controlSize(.small)
        }
    }
}

// MARK: - Overview

struct OverviewPane: View {
    @Environment(AppModel.self) private var model
    @Local private var confirmSignOut = false
    @Local private var confirmInstall = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    Circle().fill(Color(nsColor: model.serverState.color)).frame(width: 12, height: 12)
                    Text(model.serverState.title).font(.title3.weight(.semibold))
                    Spacer()
                    if model.serverState.isRunning || model.serverState == .starting {
                        Button("Restart") { model.restart() }
                        Button("Stop") { model.stop() }
                    } else {
                        Button("Start") { model.start() }.keyboardShortcut(.defaultAction)
                    }
                }
                if case .failed(let message) = model.serverState {
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                if let problem = model.privacyProblem {
                    LabeledContent {
                        Button("Check Again") { model.checkPrivacy() }
                    } label: {
                        Label(problem, systemImage: "hand.raised.fill").foregroundStyle(.red)
                    }
                }
                // Uptime and the request count change without the model knowing, so redraw every second.
                LabeledContent("Serving") {
                    HStack {
                        Text(model.servingSummary)
                        Button("Change…") { model.selection = .serving }
                    }
                }
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    LabeledContent("Uptime", value: uptime(at: timeline.date))
                    LabeledContent("Requests handled", value: "\(model.gateway.requestCount)")
                    LabeledContent("Clients in the last hour", value: "\(ClientActivity.byClient(model.gateway.activity).count)")
                }
            }

            if model.claude.isSignedIn { UsageSection() }

            Section {
                LabeledContent("This Mac") { CopyableValue(text: model.baseURL) }
                if model.lanAccess {
                    ForEach(model.networkURLs, id: \.self) { url in
                        LabeledContent("Other devices") { CopyableValue(text: url) }
                    }
                }
            } header: {
                Text("Base URL for OpenAI-compatible apps")
            } footer: {
                Text(model.lanAccess
                     ? "Apps on this Mac can use any API key. Other devices on your network need a key from API Keys."
                     : "Apps on this Mac can use any API key. Network access is off in Settings.")
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section("Claude Code") {
                LabeledContent("Command line tool") {
                    if let version = model.claude.version {
                        Text(version)
                    } else if model.claude.isInstalled {
                        Text("Installed")
                    } else if model.claude.account == .checking {
                        Text("Checking…").foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("Not installed").foregroundStyle(.red)
                            Button("Install…") { confirmInstall = true }
                        }
                    }
                }
                if model.claude.isInstalled {
                    LabeledContent("Account") {
                        HStack {
                            accountText
                            if model.claude.isSignedIn {
                                Button("Sign Out…") { confirmSignOut = true }
                            } else if model.claude.account != .checking {
                                Button("Sign In…") { model.signIn() }
                            }
                        }
                    }
                }
                if let activity = model.claudeActivity {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(activity).foregroundStyle(.secondary)
                        Spacer()
                        Button("Stop Waiting") { model.stopWaitingForClaude() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Sign out of Claude?", isPresented: $confirmSignOut) {
            Button("Sign Out", role: .destructive) { model.signOut() }
        } message: {
            Text("This signs Claude Code out on this whole Mac, not just the gateway. The gateway can't answer requests until you sign in again.")
        }
        .confirmationDialog("Install Claude Code?", isPresented: $confirmInstall) {
            Button("Install in Terminal") { model.installClaude() }
        } message: {
            Text("Claude Gateway needs Claude Code to talk to Claude. A Terminal window will run Anthropic's installer:\n\n\(ClaudeInstallation.installCommand)")
        }
    }

    @ViewBuilder private var accountText: some View {
        switch model.claude.account {
        case .checking:
            Text("Checking…").foregroundStyle(.secondary)
        case .unknown:
            Text("Unknown").foregroundStyle(.secondary)
        case .signedOut:
            Text("Not signed in").foregroundStyle(.red)
        case .signedIn(let email, let method, let subscription):
            if subscription {
                Text(email.map { "Signed in as \($0)" } ?? "Signed in")
            } else {
                Text("Signed in with \(method), not a Claude subscription").foregroundStyle(.orange)
            }
        }
    }

    private func uptime(at date: Date) -> String {
        guard case .running(let since) = model.serverState else { return "–" }
        let seconds = max(0, Int(date.timeIntervalSince(since)))
        return String(format: "%dh %02dm %02ds", seconds / 3600, seconds % 3600 / 60, seconds % 60)
    }
}

/// Meters for the subscription's limits.
private struct UsageSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            if let usage = model.usage {
                ForEach(usage.limits) { limit in
                    LabeledContent {
                        HStack(spacing: 10) {
                            ProgressView(value: min(max(limit.percent, 0), 100), total: 100)
                                .tint(color(usage.level(of: limit)))
                                .frame(width: 220)
                            Text("\(Int(limit.percent.rounded()))% used").monospacedDigit().frame(width: 76, alignment: .trailing)
                        }
                    } label: {
                        Text(limit.name)
                        if let date = limit.resetsAt { Text("Resets \(ClaudeUsage.when(date))") }
                    }
                }
                LabeledContent("Usage credits", value: credits(usage))
            } else {
                Text(model.usageProblem == nil ? "Checking…" : "Not available").foregroundStyle(.secondary)
            }
        } header: {
            Text("Claude usage")
        } footer: {
            HStack {
                Text(status)
                Spacer()
                if model.isRefreshingUsage { ProgressView().controlSize(.small) }
                Button("Refresh") { model.refreshUsage() }.disabled(model.isRefreshingUsage)
            }
        }
        .task {
            // The app checks every five minutes by itself. Someone looking gets newer numbers.
            model.refreshUsage(ifOlderThan: AppModel.usageInterval)
        }
    }

    private var status: String {
        let checked = model.usageDate.map { "Checked at \($0.formatted(date: .omitted, time: .shortened))." }
        let problem = model.usageProblem.map { "Could not check: \($0)" }
        return ["For your whole Claude account, not just the gateway.", problem ?? checked].compactMap { $0 }.joined(separator: " ")
    }

    private func color(_ level: ClaudeUsage.Level) -> Color {
        switch level {
        case .normal: return .accentColor
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private func credits(_ usage: ClaudeUsage) -> String {
        switch usage.hasCredits {
        case true?: return usage.creditBalance ?? "Available"
        case false?: return usage.creditBalance.map { "\($0), not usable" } ?? "None"
        case nil: return usage.creditBalance ?? "Unknown"
        }
    }
}

// MARK: - Serving

/// Which model and effort requests run on, and who is sending them.
struct ServingPane: View {
    @Environment(AppModel.self) private var model
    @Local private var activity: [ClientActivity] = []
    @Local private var now = Date()
    @Local private var order = [KeyPathComparator(\ClientActivity.lastStarted, order: .reverse)]
    @Local private var showModels = false

    private var catalog: ModelCatalog { model.catalog }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Mode", selection: Binding(get: { catalog.overridesClients },
                                              set: { new in model.changeServing { $0.overridesClients = new } })) {
                Text("Clients choose their own model and effort").tag(false)
                Text("Same model and effort for all clients").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Divider()
            HStack(spacing: 8) {
                Text(catalog.overridesClients ? "Model" : "Default model")
                modelMenu
                Text(catalog.overridesClients ? "Effort" : "Default effort").padding(.leading, 12)
                effortMenu
                Spacer()
                Button("Available Models…") { showModels = true }
            }
            Text(explanation)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if catalog.servingModel.needsCredits { creditNote }
            Divider()
            clients
        }
        .padding(20)
        .task {
            // Requests come and go without the model knowing, so look twice a second while the pane is open.
            while !Task.isCancelled {
                let latest = model.gateway.activity
                if latest != activity { activity = latest }
                if latest.contains(where: { $0.running > 0 }) { now = Date() }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .task(id: catalog.servingModel.id) {
            if catalog.servingModel.needsCredits { model.refreshUsage() }
        }
        .sheet(isPresented: $showModels) { ModelsSheet() }
    }

    private var modelMenu: some View {
        Menu(catalog.servingModel.name) {
            ForEach(catalog.current, content: modelItem)
            Divider()
            if !catalog.older.isEmpty {
                Menu("Older Models") { ForEach(catalog.older, content: modelItem) }
            }
            if !catalog.needingCredits.isEmpty {
                Menu("Needs Usage Credits") { ForEach(catalog.needingCredits, content: modelItem) }
            }
        }
        .fixedSize()
        .accessibilityLabel(catalog.overridesClients ? "Model" : "Default model")
        .accessibilityValue(catalog.servingModel.name)
    }

    /// A menu item with a checkmark if it is the chosen model.
    private func modelItem(_ item: ClaudeModel) -> some View {
        Toggle(item.name, isOn: Binding(get: { item == catalog.servingModel },
                                        set: { _ in model.changeServing { $0.active.alias = item.alias } }))
    }

    /// The level shown as chosen. With one model for everyone, the level that model really runs at.
    private var shownEffort: String? {
        catalog.overridesClients ? catalog.effort(for: catalog.servingModel) : catalog.effort
    }

    private var effortMenu: some View {
        // The default effort also applies to models clients name themselves, so it offers every level there is.
        let levels = catalog.overridesClients ? catalog.servingModel.efforts : catalog.efforts
        let shown = shownEffort.map(ModelCatalog.label(forEffort:)) ?? "None"
        return Menu(shown) {
            ForEach(levels, id: \.self) { level in
                Toggle(ModelCatalog.label(forEffort: level),
                       isOn: Binding(get: { level == shownEffort }, set: { _ in model.changeServing { $0.active.effort = level } }))
            }
        }
        .fixedSize()
        .disabled(levels.isEmpty)
        .accessibilityLabel(catalog.overridesClients ? "Effort" : "Default effort")
        .accessibilityValue(shown)
    }

    /// Whether the chosen model, which the subscription doesn't cover, can work.
    @ViewBuilder private var creditNote: some View {
        let name = catalog.servingModel.name
        HStack(alignment: .firstTextBaseline) {
            if model.isRefreshingUsage {
                ProgressView().controlSize(.small)
                Text("Checking your usage credits…").foregroundStyle(.secondary)
            } else if model.usage?.hasCredits == false {
                Label("\(name) won't work: it needs usage credits, and your account has none it can use. Requests will fail until you add credits or pick another model.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Manage Credits…") { NSWorkspace.shared.open(URL(string: "https://claude.ai/settings/usage")!) }
                Button("Check Again") { model.refreshUsage() }
            } else if model.usage?.hasCredits == true {
                Label("\(name) is paid for with your usage credits\(model.usage?.creditBalance.map { ", balance \($0)" } ?? "").", systemImage: "creditcard")
                    .foregroundStyle(.secondary)
            } else {
                Label("\(name) needs usage credits. Claude Code didn't say whether your account has any.", systemImage: "questionmark.circle")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Check Again") { model.refreshUsage() }
            }
        }
    }

    private var explanation: String {
        let name = catalog.servingModel.name
        let effort = catalog.effort(for: catalog.servingModel)
        var text = catalog.overridesClients
            ? "Every request runs on this, whatever the client asks for."
            : "Used only when a client doesn't ask for a model or an effort, or asks for a model that doesn't exist."
        if effort == nil {
            text += " \(name) has no effort setting."
        } else if let effort, !catalog.overridesClients, effort != catalog.effort {
            text += " \(name) doesn't have this level and runs at \(ModelCatalog.label(forEffort: effort))."
        }
        return text + " Changes apply from the next request."
    }

    @ViewBuilder private var clients: some View {
        let byClient = ClientActivity.byClient(activity)
        let running = activity.reduce(0) { $0 + $1.running }
        HStack {
            Text("Clients").font(.headline)
            Spacer()
            Text("\(byClient.count) in the last hour, \(running) \(running == 1 ? "request" : "requests") running").foregroundStyle(.secondary)
        }
        Group {
            if catalog.overridesClients {
                Table(byClient.sorted(using: order), sortOrder: $order) {
                    TableColumn("Client", value: \.client.name) { ClientName(activity: $0) }.width(min: 100, ideal: 150)
                    TableColumn("Client IP", value: \.client.place) { Text($0.client.place).running($0, .yellow) }.width(min: 90, ideal: 110)
                    TableColumn("Requests", value: \.requests) { Text("\($0.requests)") }.width(min: 60, ideal: 64)
                    TableColumn("Started", value: \.lastStarted) { StartTime(date: $0.lastStarted) }.width(min: 70, ideal: 90)
                    TableColumn("Status") { ActivityStatus(activity: $0, now: now) }.width(min: 112, ideal: 130)
                }
            } else {
                Table(activity.sorted(using: order), sortOrder: $order) {
                    TableColumn("Client", value: \.client.name) { ClientName(activity: $0) }.width(min: 70, ideal: 78)
                    TableColumn("Client IP", value: \.client.place) { Text($0.client.place).running($0, .yellow) }.width(min: 84, ideal: 100)
                    TableColumn("Model", value: \.model) { item in
                        Sourced(text: item.model, source: item.modelSource, help: item.unknownModel.map { "The client asked for \"\($0)\", which doesn't exist" })
                            .running(item, .gold)
                    }
                    .width(min: 118, ideal: 122)
                    TableColumn("Effort") { item in
                        if let effort = item.effort {
                            Sourced(text: ModelCatalog.label(forEffort: effort), source: item.effortSource).running(item, .gold)
                        } else {
                            Text("–").help("\(item.model) has no effort setting")
                        }
                    }
                    .width(min: 104, ideal: 106)
                    TableColumn("Requests", value: \.requests) { Text("\($0.requests)") }.width(min: 58, ideal: 60)
                    TableColumn("Started", value: \.lastStarted) { StartTime(date: $0.lastStarted) }.width(min: 66, ideal: 70)
                    TableColumn("Status") { ActivityStatus(activity: $0, now: now) }.width(min: 112, ideal: 114)
                }
            }
        }
        .frame(minHeight: 120)
        .overlay {
            if activity.isEmpty { Text("No requests in the last hour").foregroundStyle(.secondary) }
        }
    }
}

/// The colours of a row while its request runs. The dark appearance has the bright ones; on white they need to be deeper.
private enum RunningColor {
    case teal, yellow, gold, green

    var color: Color {
        let (light, dark): ((Double, Double, Double), (Double, Double, Double)) = switch self {
        case .teal: ((0.00, 0.47, 0.50), (0.25, 0.80, 0.85))
        case .yellow: ((0.55, 0.44, 0.00), (1.00, 0.88, 0.25))
        case .gold: ((0.70, 0.42, 0.00), (0.93, 0.66, 0.20))
        case .green: ((0.08, 0.50, 0.20), (0.30, 0.82, 0.40))
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            let (red, green, blue) = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        })
    }
}

private extension View {
    /// Colour a cell while the row has a request running.
    func running(_ activity: ClientActivity, _ color: RunningColor) -> some View {
        foregroundStyle(activity.running > 0 ? color.color : Color.primary)
    }
}

private struct ClientName: View {
    let activity: ClientActivity
    var body: some View { Text(activity.client.name).running(activity, .teal).help(activity.client.userAgent ?? activity.client.name) }
}

/// A model or effort, marked if the client didn't ask for it.
private struct Sourced: View {
    let text: String
    let source: ModelCatalog.Source
    var help: String?

    var body: some View {
        switch source {
        case .client: Text(text).help("The client asked for this")
        case .defaults: marked("default").help(help ?? "The client didn't ask for one, so it got the default")
        case .forced: marked("forced").help("Set by the gateway for all clients at the time")
        }
    }

    private func marked(_ mark: String) -> Text { Text(text) + Text(" (\(mark))").foregroundStyle(.secondary) }
}

/// When a request started. The list goes back an hour, so the time is enough.
private struct StartTime: View {
    let date: Date
    var body: some View { Text(date.formatted(date: .omitted, time: .standard)).monospacedDigit().help("When the newest request started") }
}

private struct ActivityStatus: View {
    let activity: ClientActivity
    let now: Date

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).monospacedDigit().running(activity, .green)
        }
    }

    private var color: Color {
        if activity.running > 0 { return RunningColor.green.color }
        return activity.outcome == .failed ? .red : Color.secondary.opacity(0.4)
    }

    private var text: String {
        if activity.running > 1 { return "\(activity.running) running" }
        if activity.running == 1 { return "Running, \(seconds(max(0, now.timeIntervalSince(activity.lastStarted))))" }
        switch activity.outcome {
        case .failed: return "Failed"
        case .disconnected: return "Client left"
        default: return "Done in \(seconds(activity.duration))"
        }
    }

    private func seconds(_ value: TimeInterval) -> String { String(format: "%.1fs", value) }
}

/// Every model clients can ask for, with the ids to put in their settings.
private struct ModelsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Local private var selected: ClaudeModel.ID?
    @Local private var showOlder = false

    var body: some View {
        let older = model.catalog.models.filter(\.isOlder)
        let credit = model.catalog.needingCredits.filter { showOlder || !$0.isOlder }
        VStack(alignment: .leading, spacing: 12) {
            Text("Available Models").font(.headline)
            Text("Clients can ask for any of these by model ID. The list is Claude Code's own and follows its updates.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            table(model.catalog.current + (showOlder ? model.catalog.older : []))
            if !credit.isEmpty {
                Text("Needs usage credits").font(.headline)
                Text("Not covered by the subscription. Requests fail if your account has no credits.")
                    .font(.callout).foregroundStyle(.secondary)
                table(credit).frame(height: 44 + 24 * CGFloat(credit.count))
            }
            if !older.isEmpty {
                Toggle("Show \(older.count) older models", isOn: $showOlder)
                    .onChange(of: showOlder) { selected = nil }
            }
            if let report = model.modelReport {
                Text(report).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Copy Model ID") { if let selected { model.copy(selected) } }.disabled(selected == nil)
                Button("Sync with Claude Code") { model.syncModels() }.disabled(model.isRefreshingModels)
                if model.isRefreshingModels { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 580)
    }

    private func table(_ models: [ClaudeModel]) -> some View {
        Table(models, selection: $selected) {
            TableColumn("Model") { Text($0.name).help($0.detail) }.width(min: 80, ideal: 100)
            TableColumn("Model ID") { Text($0.id).font(.body.monospaced()) }.width(min: 160, ideal: 180)
            TableColumn("Effort levels") { item in
                Text(item.efforts.isEmpty ? "–" : item.efforts.map(ModelCatalog.label(forEffort:)).joined(separator: ", "))
                    .foregroundStyle(.secondary)
            }
            .width(min: 200, ideal: 240)
        }
        .contextMenu(forSelectionType: ClaudeModel.ID.self) { ids in
            if let id = ids.first { Button("Copy Model ID") { model.copy(id) } }
        }
    }
}

// MARK: - API keys

struct KeysPane: View {
    @Environment(AppModel.self) private var model
    @Local private var selected: APIKey.ID?
    @Local private var newName = ""
    @Local private var note: String?
    @Local private var confirmRevoke = false
    @Local private var editing: APIKey?

    private var selectedKey: APIKey? { model.keys.first { $0.id == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Devices on your network send one of these keys as their API key. Apps on this Mac need none. Changes apply at once.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Table(model.keys, selection: $selected) {
                TableColumn("Name", value: \.name).width(min: 70, ideal: 110)
                TableColumn("Key") { Text($0.masked).font(.body.monospaced()) }.width(min: 200, ideal: 220)
                TableColumn("Created") { Text($0.created.formatted(date: .abbreviated, time: .shortened)) }.width(min: 110, ideal: 150)
            }
            .contextMenu(forSelectionType: APIKey.ID.self) { ids in
                if let key = model.keys.first(where: { ids.contains($0.id) }) {
                    Button("Edit…") { editing = key }
                    Button("Copy Key") { model.copy(key.key) }
                }
            } primaryAction: { ids in
                editing = model.keys.first { ids.contains($0.id) }  // double-click
            }
            .overlay {
                if model.keys.isEmpty { Text("No keys yet").foregroundStyle(.secondary) }
            }
            HStack {
                TextField("Name, e.g. iPad", text: $newName).frame(width: 180).onSubmit(add)
                Button("Add Key", action: add)
                Spacer()
                if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
                Button("Copy") {
                    if let key = selectedKey {
                        model.copy(key.key)
                        show("Copied")
                    }
                }
                .disabled(selectedKey == nil)
                Button("Edit…") { editing = selectedKey }.disabled(selectedKey == nil)
                Button("Revoke…") { confirmRevoke = true }.disabled(selectedKey == nil)
            }
        }
        .padding(20)
        .confirmationDialog("Revoke \"\(selectedKey?.name ?? "")\"?", isPresented: $confirmRevoke) {
            Button("Revoke", role: .destructive) {
                if let key = selectedKey { model.revokeKey(key) }
                selected = nil
            }
        } message: {
            Text("Devices using this key will be refused at once.")
        }
        .sheet(item: $editing) { key in
            KeyEditor(key: key) { show("Key saved") }
        }
    }

    private func add() {
        let key = model.addKey(name: newName)
        newName = ""
        selected = key.id
        model.copy(key.key)
        show("Key added and copied")
    }

    private func show(_ text: String) {
        note = text
        Task {
            try? await Task.sleep(for: .seconds(3))
            if note == text { note = nil }
        }
    }
}

/// A sheet for changing a key's name and value.
private struct KeyEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let key: APIKey
    let onSave: () -> Void
    @Local private var name = ""
    @Local private var value = ""
    @Local private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit API Key").font(.headline)
            Form {
                TextField("Name", text: $name)
                TextField("Key", text: $value).font(.body.monospaced())
            }
            Text(problem ?? "Use your own value or keep the generated one. If you change the key, devices using the old value are refused at once.")
                .font(.callout).foregroundStyle(problem == nil ? Color.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Generate New Value") { value = model.gateway.keys.generateValue() }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            name = key.name
            value = key.key
        }
    }

    private func save() {
        do {
            try model.updateKey(key, name: name, value: value)
            onSave()
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}

// MARK: - Log

struct LogPane: View {
    @Environment(AppModel.self) private var model
    @Local private var follow = true

    var body: some View {
        VStack(spacing: 0) {
            LogTextView(log: model.log, generation: model.logGeneration, follow: follow)
            Divider()
            HStack {
                Toggle("Follow new lines", isOn: $follow).toggleStyle(.checkbox)
                Spacer()
                Button("Copy All") { model.copy(model.logText()) }
                Button("Save…", action: save)
                Button("Clear") { model.clearLog() }
            }
            .padding(10)
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let stamp = Date().formatted(.iso8601.year().month().day().dateSeparator(.omitted))
        panel.nameFieldStringValue = "claude-gateway-log-\(stamp).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try model.logText().write(to: url, atomically: true, encoding: .utf8)
        } catch {
            model.alertMessage = "Could not save the log: \(error.localizedDescription)"
        }
    }
}

// MARK: - Settings

struct SettingsPane: View {
    @Environment(AppModel.self) private var model
    @Local private var portText = ""

    private var enteredPort: Int? {
        Int(portText.trimmingCharacters(in: .whitespaces)).flatMap { AppModel.portRange.contains($0) ? $0 : nil }
    }

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                LabeledContent("Port") {
                    HStack {
                        TextField("Port", text: $portText).labelsHidden().frame(width: 80).onSubmit(applyPort)
                        Button("Apply", action: applyPort).disabled(enteredPort == nil || enteredPort == model.port)
                    }
                }
                if enteredPort == nil {
                    Text("Enter a port from 1024 to 65535.").font(.callout).foregroundStyle(.red)
                }
                Toggle("Allow devices on my network to connect", isOn: Binding(
                    get: { model.lanAccess },
                    set: { model.setNetwork(port: model.port, lanAccess: $0) }
                ))
            } header: {
                Text("Gateway")
            } footer: {
                Text("Network devices need a key from API Keys, and traffic is not encrypted, so use this on networks you trust. macOS may ask whether to allow incoming connections. A running gateway restarts when these change.")
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                Toggle("Keep the Mac awake while the gateway is running", isOn: $model.keepAwake)
            } footer: {
                Text("A sleeping Mac can't answer requests. With this on, the Mac won't go to sleep by itself, on battery or on power, as long as the gateway runs; the display can still turn off. Closing the lid or choosing Sleep still puts it to sleep. On battery this uses more power.")
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                Toggle("Notify me as the current session fills up", isOn: $model.usageAlerts)
                LabeledContent("See what a notification looks like") {
                    Menu("Show Sample") {
                        ForEach(UsageAlert.levels, id: \.self) { level in
                            Button("\(level)%") { model.showSampleAlert(level: level) }
                        }
                    }
                    .fixedSize()
                }
                if model.alertsBlocked {
                    LabeledContent {
                        Button("Open System Settings…") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                        }
                    } label: {
                        Text("macOS doesn't allow notifications from Claude Gateway.").foregroundStyle(.red)
                    }
                }
            } header: {
                Text("Usage")
            } footer: {
                Text("At 25, 50, 75, 80, 90 and 95% of the session limit, once each per session. From 50% of the weekly limit on, they show that too.")
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section("App") {
                Toggle("Start the gateway when the app opens", isOn: $model.startOnLaunch)
                Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Picker("Appearance", selection: $model.appearance) {
                    ForEach(AppModel.Appearance.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("Version") { Text(AppModel.version).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
        .onAppear { portText = String(model.port) }
    }

    private func applyPort() {
        guard let port = enteredPort else { return }
        model.setNetwork(port: port, lanAccess: model.lanAccess)
    }
}
