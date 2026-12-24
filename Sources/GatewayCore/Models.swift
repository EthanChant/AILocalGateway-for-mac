import Foundation

/// One model, as Claude Code lists it.
public struct ClaudeModel: Codable, Equatable, Identifiable, Sendable {
    /// Claude Code's short name ("opus"), or the full name for models that have none.
    public var alias: String
    /// The full model name, passed to `claude --model`.
    public var cliName: String
    /// The name Claude Code shows, e.g. "Opus 5.6".
    public var name: String
    public var detail: String
    /// The effort levels the model supports, lowest first. Empty if it has no effort setting.
    public var efforts: [String]
    /// Claude Code lists it under its additional models, after the current ones.
    public var isOlder: Bool

    public init(alias: String, cliName: String, name: String, detail: String = "", efforts: [String], isOlder: Bool = false) {
        self.alias = alias
        self.cliName = cliName
        self.name = name
        self.detail = detail
        self.efforts = efforts
        self.isOlder = isOlder
    }

    /// Fable is paid for with usage credits, not covered by the subscription. Claude Code's list doesn't say so,
    /// it only refuses the request, so this goes by the name.
    public var needsCredits: Bool { cliName.hasPrefix("claude-fable") }

    /// The id clients use: the full name without a trailing -YYYYMMDD date.
    public var id: String {
        cliName.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
    }
}

/// The models the gateway serves and the effort level it uses.
///
/// Both the models and the levels come from Claude Code (`ClaudeCLI.models`), so new ones appear without
/// a change here. The built-in list only serves until Claude Code has been asked for the first time.
public struct ModelCatalog: Equatable, Sendable {
    static let builtInEfforts = ["low", "medium", "high", "xhigh", "max"]
    public static let builtIn = [
        ClaudeModel(alias: "opus", cliName: "claude-opus-5-6", name: "Opus 5.6", efforts: builtInEfforts),
        ClaudeModel(alias: "sonnet", cliName: "claude-sonnet-5-6", name: "Sonnet 5.6", efforts: builtInEfforts),
        ClaudeModel(alias: "fable", cliName: "claude-fable-5-2", name: "Fable 5.2", efforts: builtInEfforts),
        ClaudeModel(alias: "haiku", cliName: "claude-haiku-5-5", name: "Haiku 5.5", efforts: builtInEfforts),
    ]
    public static let defaultEffort = "medium"

    /// In Claude Code's order. Never empty.
    public let models: [ClaudeModel]
    /// Every effort level some model supports, lowest first.
    public let efforts: [String]
    /// A model, by its short name so that "opus" moves on to the next Opus by itself, and an effort level.
    public struct Selection: Equatable, Sendable {
        public var alias: String
        public var effort: String
        public init(alias: String = "sonnet", effort: String = ModelCatalog.defaultEffort) {
            self.alias = alias
            self.effort = effort
        }
    }

    /// Fills in what a request leaves out, while clients choose for themselves.
    public var defaults: Selection
    /// Used for every request, whatever the client asks for, while `overridesClients` is on.
    public var forced: Selection
    public var overridesClients: Bool

    /// The selection that applies now.
    public var active: Selection {
        get { overridesClients ? forced : defaults }
        set { if overridesClients { forced = newValue } else { defaults = newValue } }
    }

    public init(models: [ClaudeModel] = [], defaults: Selection = Selection(), forced: Selection = Selection(), overridesClients: Bool = false) {
        self.defaults = defaults
        self.forced = forced
        self.overridesClients = overridesClients
        self.models = models.isEmpty ? Self.builtIn : models
        var levels = self.models.map(\.efforts).max { $0.count < $1.count } ?? []
        for level in self.models.flatMap(\.efforts) where !levels.contains(level) { levels.append(level) }
        efforts = levels
    }

    /// The models covered by the subscription: the current ones, then the older ones.
    public var current: [ClaudeModel] { models.filter { !$0.isOlder && !$0.needsCredits } }
    public var older: [ClaudeModel] { models.filter { $0.isOlder && !$0.needsCredits } }
    public var needingCredits: [ClaudeModel] { models.filter(\.needsCredits) }

    /// The effort level that applies now. A saved level that no longer exists becomes the default one.
    public var effort: String {
        efforts.contains(active.effort) || !efforts.contains(Self.defaultEffort) ? active.effort : Self.defaultEffort
    }

    /// The name Claude Code shows for an effort level.
    public static func label(forEffort effort: String) -> String {
        effort == "xhigh" ? "Extra high" : effort.capitalized
    }

    /// The model that applies now: for requests that name no model or an unknown one, or for every request with
    /// `overridesClients`. If the chosen one is gone, the current Sonnet, which uses less of the
    /// subscription's limits than Opus.
    public var servingModel: ClaudeModel {
        models.first { $0.alias == active.alias } ?? models.first { $0.alias == "sonnet" } ?? models[0]
    }

    /// Who decided on a model or an effort level.
    public enum Source: Equatable, Sendable {
        case client
        /// The client asked for none, or for one that doesn't exist.
        case defaults
        /// `overridesClients` was on.
        case forced
    }

    /// What one request runs on.
    public struct Choice: Equatable, Sendable {
        public var model: ClaudeModel
        /// Nil if the model has no effort setting.
        public var effort: String?
        /// The request named a model that isn't in the list.
        public var isUnknownName = false
        public var modelSource = Source.client
        public var effortSource = Source.client
    }

    /// Decide what a request runs on. A level in the model's name wins over the client's `reasoning_effort`,
    /// which wins over `effort`; with `overridesClients` neither counts.
    public func choose(requested: String?, reasoningEffort: String?) -> Choice {
        if overridesClients {
            return Choice(model: servingModel, effort: effort(for: servingModel), modelSource: .forced, effortSource: .forced)
        }
        let found = find(requested)
        let model = found?.model ?? servingModel
        let level = found?.effort ?? reasoningEffort
        return Choice(model: model, effort: effort(for: model, requested: level),
                      isUnknownName: found == nil && requested?.isEmpty == false,
                      modelSource: found == nil ? .defaults : .client,
                      effortSource: level.map(isKnownLevel) == true ? .client : .defaults)
    }

    /// The model for a requested name: an id, a full name or a short name such as "opus". An effort level may
    /// be added at the end ("claude-opus-5-6-low"), for clients that can't send `reasoning_effort`.
    /// Returns nil for unknown names; callers fall back to `servingModel`.
    public func find(_ requested: String?) -> (model: ClaudeModel, effort: String?)? {
        guard let requested, !requested.isEmpty else { return nil }
        func named(_ name: String) -> ClaudeModel? { models.first { $0.id == name || $0.cliName == name || $0.alias == name } }
        if let model = named(requested) { return (model, nil) }
        // "-nothink" ids are from earlier versions of the gateway.
        for (suffix, level) in efforts.map({ ("-" + $0, $0) }) + [("-nothink", "none")] where requested.hasSuffix(suffix) {
            if let model = named(String(requested.dropLast(suffix.count))) { return (model, level) }
        }
        return nil
    }

    /// Levels clients may ask for that mean "don't think", which Claude's models don't offer.
    private static let noThinking = ["none", "minimal"]

    private func isKnownLevel(_ level: String) -> Bool { efforts.contains(level) || Self.noThinking.contains(level) }

    /// The effort level a model runs at: the requested one if it is a known level, otherwise `effort`,
    /// lowered to one the model supports. Nil if the model has no effort setting.
    public func effort(for model: ClaudeModel, requested: String? = nil) -> String? {
        guard let lowest = model.efforts.first else { return nil }
        if let requested, Self.noThinking.contains(requested) { return lowest }  // the closest there is
        let wanted = requested.flatMap(efforts.firstIndex(of:)) ?? efforts.firstIndex(of: effort) ?? 0
        return efforts[...wanted].last(where: model.efforts.contains) ?? lowest
    }
}
