import Foundation

/// One model id offered to clients.
public struct ModelVariant: Equatable, Identifiable, Sendable {
    public var id: String
    public var family: String
    /// The model name passed to `claude --model`.
    public var cliName: String
    /// The effort level passed to `claude --effort`: how much the model thinks and how thorough it is.
    public var effort: String

    public var effortLabel: String { "\(effort.capitalized) effort" }
}

/// The models the gateway serves: one per Claude family at medium effort, plus (except for Haiku) a "-low"
/// id for clients that want faster, cheaper replies and can't send `reasoning_effort` themselves.
///
/// There are no "thinking off" ids. The Claude Code CLI has no way to ask for that, and most current
/// models don't allow it anyway. Effort is the control that works: at low effort the models think
/// little or not at all.
public struct ModelCatalog: Equatable, Sendable {
    /// Families in the order they are listed. The first is the default.
    public static let families = ["sonnet", "opus", "fable", "haiku"]
    public static let builtIn: [String: String] = [
        "sonnet": "claude-sonnet-5-5",
        "opus": "claude-opus-5-5",
        "fable": "claude-fable-5-2",
        "haiku": "claude-haiku-5-5",
    ]
    /// Families with no "-low" id. In testing, low effort made Haiku neither faster nor cheaper.
    static let familiesWithoutLowID: Set<String> = ["haiku"]
    public static let efforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]
    static let defaultEffort = "medium"

    /// family -> CLI model name
    public private(set) var cliNames: [String: String]
    public private(set) var variants: [ModelVariant] = []

    public init(cliNames: [String: String] = [:]) {
        self.cliNames = Self.builtIn.merging(cliNames.filter { Self.builtIn[$0.key] != nil && !$0.value.isEmpty }) { _, new in new }
        for family in Self.families {
            let cliName = self.cliNames[family]!
            let id = Self.clientID(for: cliName)
            variants.append(ModelVariant(id: id, family: family, cliName: cliName, effort: Self.defaultEffort))
            if !Self.familiesWithoutLowID.contains(family) {
                variants.append(ModelVariant(id: "\(id)-low", family: family, cliName: cliName, effort: "low"))
            }
        }
    }

    /// The id shown to clients: the CLI name without a trailing -YYYYMMDD date.
    static func clientID(for cliName: String) -> String {
        cliName.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
    }

    public var defaultVariant: ModelVariant { variants[0] }

    /// The variant for a requested model name. Also accepts a family name ("opus"), a dated CLI name,
    /// and the "-nothink" ids of earlier versions, which now mean "-low".
    /// Returns nil for unknown names; callers fall back to `defaultVariant`.
    public func variant(named requested: String?) -> ModelVariant? {
        guard var requested, !requested.isEmpty else { return nil }
        if requested.hasSuffix("-nothink") { requested = String(requested.dropLast("-nothink".count)) + "-low" }
        // A "-low" name for a family that has no such id means that family's one id.
        for suffix in ["-low"] where requested.hasSuffix(suffix) {
            let base = String(requested.dropLast(suffix.count))
            if !variants.contains(where: { $0.id == requested }),
               let plain = variants.first(where: { $0.id == base || $0.family == base }),
               Self.familiesWithoutLowID.contains(plain.family) {
                return plain
            }
        }
        return variants.first { $0.id == requested }
            ?? variants.first { ($0.family == requested || $0.cliName == requested) && $0.effort == Self.defaultEffort }
            ?? variants.first { "\($0.family)-low" == requested && $0.effort == "low" }
    }

    /// Effort for a request: a "-low" id always wins, then the client's `reasoning_effort`, then medium.
    public func effort(for variant: ModelVariant, reasoningEffort: String?) -> String {
        if variant.effort == "low" { return "low" }
        switch reasoningEffort {
        case "none"?, "minimal"?: return "low"  // the closest there is to "don't think"
        case let level? where Self.efforts.contains(level): return level
        default: return variant.effort
        }
    }
}
