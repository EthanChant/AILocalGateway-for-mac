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
                case .models: ModelsPane()
                case .keys: KeysPane()
                case .log: LogPane()
                case .settings: SettingsPane()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 720, minHeight: 460)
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
                // Uptime and the request count change without the model knowing, so redraw every second.
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    LabeledContent("Uptime", value: uptime(at: timeline.date))
                    LabeledContent("Requests handled", value: "\(model.gateway.requestCount)")
                }
            }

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

// MARK: - Models

struct ModelsPane: View {
    @Environment(AppModel.self) private var model
    @Local private var selected: ModelVariant.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Table(model.catalog.variants, selection: $selected) {
                TableColumn("Model ID") { Text($0.id).font(.body.monospaced()) }.width(min: 220, ideal: 250)
                TableColumn("Effort") { Text($0.effortLabel) }.width(min: 90, ideal: 110)
                TableColumn("Runs") { Text($0.cliName).foregroundStyle(.secondary) }
            }
            .contextMenu(forSelectionType: ModelVariant.ID.self) { ids in
                if let id = ids.first { Button("Copy Model ID") { model.copy(id) } }
            }
            HStack {
                Button("Copy Model ID") { if let selected { model.copy(selected) } }.disabled(selected == nil)
                Button("Refresh Models") { model.refreshModels() }.disabled(model.isRefreshingModels)
                if model.isRefreshingModels { ProgressView().controlSize(.small) }
                Spacer()
            }
            Text(model.modelReport ?? "Refresh asks Claude Code for the newest model of each family. Unknown model IDs in a request use \(model.catalog.defaultVariant.id).")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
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
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                Toggle("Keep the Mac awake while the gateway is running", isOn: $model.keepAwake)
            } footer: {
                Text("A sleeping Mac can't answer requests. With this on, the Mac won't go to sleep by itself, on battery or on power, as long as the gateway runs; the display can still turn off. Closing the lid or choosing Sleep still puts it to sleep. On battery this uses more power.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section("App") {
                Toggle("Start the gateway when the app opens", isOn: $model.startOnLaunch)
                Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Picker("Appearance", selection: $model.appearance) {
                    ForEach(AppModel.Appearance.allCases) { Text($0.title).tag($0) }
                }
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
