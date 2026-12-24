import Foundation

/// What to tell the user when the current session's usage reaches one of `levels`.
public struct UsageAlert: Equatable, Sendable {
    public static let levels = [25, 50, 75, 80, 90, 95]
    /// From the first of these on, alerts also give the week's usage.
    static let weekFrom = 50.0

    /// The level that was reached.
    public var level: Int
    public var session: ClaudeUsage.Limit
    /// The week's usage, if it is high enough to mention.
    public var week: ClaudeUsage.Limit?

    public init(level: Int, session: ClaudeUsage.Limit, week: ClaudeUsage.Limit? = nil) {
        self.level = level
        self.session = session
        self.week = week.flatMap { $0.percent >= Self.weekFrom ? $0 : nil }
    }

    public var isWarning: Bool { level >= 90 }
    /// Rounded down, so it never says 100% too early.
    public var percent: Int { Int(session.percent) }

    public var title: String {
        switch level {
        case ..<75: return "You've used \(percent)% of this session"
        case ..<90: return "Session usage is at \(percent)%"
        default: return "⚠️ Session usage is at \(percent)%"
        }
    }

    public var body: String {
        var lines: [String] = []
        switch level {
        case ..<50: lines.append("Plenty left.")
        case ..<75: lines.append("Going well, with about half left.")
        case ..<80: lines.append("About a quarter left.")
        case ..<90: lines.append("About a fifth left.")
        case ..<95: lines.append("Close to the limit.")
        default: lines.append("Almost used up." + Self.reset(session))
        }
        if let week {
            // The week has levels of its own: 50, 75, 90 and 95%.
            let text = "This week: \(Int(week.percent))% used"
            switch week.percent {
            case ..<75: lines.append(text + ".")
            case ..<90: lines.append(text + ", getting high.")
            case ..<95: lines.append("⚠️ " + text + ", close to the limit.")
            default: lines.append("⚠️ " + text + ", almost used up." + Self.reset(week))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func reset(_ limit: ClaudeUsage.Limit) -> String { limit.resetsAt.map { " Resets \(ClaudeUsage.when($0))." } ?? "" }
}

/// Decides when an alert is due: once per level in each session. Saved, so reopening the app repeats nothing.
public struct UsageAlertTracker: Codable, Equatable, Sendable {
    /// When the session the levels were reached in ends.
    private var resetsAt: Date?
    private var reached = 0

    public init() {}

    /// The alert that is due, if any. If several levels were passed since the last look, only the highest counts.
    public mutating func alert(for usage: ClaudeUsage) -> UsageAlert? {
        guard let session = usage.limits.first(where: { $0.kind == "session" }) else { return nil }
        if let date = session.resetsAt {
            // The reported time can shift a little within one session.
            if let resetsAt, abs(date.timeIntervalSince(resetsAt)) > 600 { reached = 0 }
            resetsAt = date
        } else if session.percent < Double(UsageAlert.levels[0]) {
            reached = 0  // no session is running
        }
        guard let level = UsageAlert.levels.last(where: { session.percent >= Double($0) }), level > reached else { return nil }
        reached = level
        return UsageAlert(level: level, session: session, week: usage.limits.first { $0.kind == "weekly_all" })
    }
}
