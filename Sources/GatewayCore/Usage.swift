import Foundation

/// How much of the subscription's limits is used, and whether there are usage credits, as Claude Code reports it.
public struct ClaudeUsage: Equatable, Sendable {
    public struct Limit: Equatable, Identifiable, Sendable {
        /// The server's name for it, such as "session" or "weekly_all".
        public var kind: String
        /// What it applies to, for limits on one model only.
        public var scope: String?
        /// 0 to 100.
        public var percent: Double
        public var resetsAt: Date?

        public init(kind: String, scope: String? = nil, percent: Double, resetsAt: Date? = nil) {
            self.kind = kind
            self.scope = scope
            self.percent = percent
            self.resetsAt = resetsAt
        }

        public var id: String { "\(kind) \(scope ?? "")" }

        public var name: String {
            switch kind {
            case "session": return "Current session"
            case "weekly_all": return "This week"
            default:
                let period = kind.hasPrefix("weekly") ? "This week" : kind.replacingOccurrences(of: "_", with: " ").capitalized
                return scope.map { "\(period), \($0)" } ?? period
            }
        }
    }

    public enum Level: Sendable { case normal, warning, critical }

    public var limits: [Limit] = []
    /// Percentages from which Claude shows a limit as a warning and as critical.
    public var warningFrom = 75.0
    public var criticalFrom = 90.0
    /// Whether usage credits can pay for requests. Nil if Claude Code doesn't say.
    public var hasCredits: Bool?
    /// The credit balance, for example "$12.50", if Claude Code gives one.
    public var creditBalance: String?

    public func level(of limit: Limit) -> Level {
        limit.percent >= criticalFrom ? .critical : limit.percent >= warningFrom ? .warning : .normal
    }

    /// "16:00" today, "Monday 13:00" on other days.
    public static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.wide).hour().minute())
    }

    /// False for numbers Claude Code saved earlier. It answers with those, without any error, when it can't reach
    /// the server; only the list of limits is missing then.
    static func isLive(_ response: [String: Any]) -> Bool { (response["rate_limits"] as? [String: Any])?["limits"] is [Any] }

    init(limits: [Limit]) { self.limits = limits }

    /// Read the answer to a `get_usage` request. Nil if there are no limits, as with an API key sign-in.
    init?(_ response: [String: Any]) {
        guard let rates = response["rate_limits"] as? [String: Any] else { return nil }
        func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
        for entry in rates["limits"] as? [[String: Any]] ?? [] {
            guard let kind = entry["kind"] as? String, let percent = number(entry["percent_precise"]) ?? number(entry["percent"]) else { continue }
            let scope = entry["scope"] as? [String: Any]
            let about = scope?["model"] as? [String: Any] ?? scope
            limits.append(Limit(kind: kind, scope: (about?["display_name"] ?? entry["scope"]) as? String,
                                percent: percent, resetsAt: Self.date(entry["resets_at"])))
        }
        if limits.isEmpty {
            for (key, kind) in [("five_hour", "session"), ("seven_day", "weekly_all")] {
                guard let entry = rates[key] as? [String: Any], let percent = number(entry["utilization"]) else { continue }
                limits.append(Limit(kind: kind, percent: percent, resetsAt: Self.date(entry["resets_at"])))
            }
        }
        let meter = rates["meter"] as? [String: Any]
        warningFrom = number(meter?["warning"]) ?? warningFrom
        criticalFrom = number(meter?["critical"]) ?? criticalFrom

        switch (rates["extra_usage"] as? [String: Any])?["credits_can_pay"] as? String {
        case "no": hasCredits = false
        case "yes": hasCredits = true
        default: break
        }
        if let balance = (rates["spend"] as? [String: Any])?["balance"] as? [String: Any], let minor = number(balance["amount_minor"]) {
            let amount = minor / pow(10, number(balance["exponent"]) ?? 2)
            creditBalance = amount.formatted(.currency(code: balance["currency"] as? String ?? "USD"))
            if amount <= 0, hasCredits == nil { hasCredits = false }
        }
        if limits.isEmpty && hasCredits == nil { return nil }
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: text)
    }
}
