import Foundation

/// Keeps the user's personal details out of the requests Claude Code sends for clients.
///
/// Claude Code tells the model the account's email address, and clients can simply ask for it. There is no switch
/// for that. So the gateway runs it with a configuration folder of its own, whose account record is complete except
/// that everything personal is blank; the sign-in stays where it is. An incomplete or old record won't do, because
/// Claude Code then downloads the profile again.
///
/// Claude Code updates itself, and an update could undo this. Every new version therefore has to pass a check first:
/// it sends a request to this app instead of to Claude, and that must not contain personal details.
public final class PrivacyGuard: @unchecked Sendable {
    public enum Problem: LocalizedError, Equatable {
        case notSignedIn
        case leaks([String])
        case unverified(String)

        public var errorDescription: String? {
            switch self {
            case .notSignedIn:
                return "Claude Code is not signed in. Open Claude Gateway and sign in with your Claude subscription."
            case .leaks(let details):
                return "Requests are blocked to protect your privacy: this version of Claude Code adds your \(details.joined(separator: ", ")) to them"
            case .unverified(let reason):
                return "Requests are blocked because the privacy check of Claude Code didn't finish: \(reason)"
            }
        }
    }

    /// How to run the CLI. A session may be used again only with an equal setup.
    struct Setup: Hashable, Sendable {
        var environment: [String: String] = [:]
        /// Goes up whenever the account record is written, so that no session outlives its record.
        var revision = 0
    }

    /// Text in the account record that says nothing about the person. All other text is blanked.
    private static let impersonal: Set = [
        "accountUuid", "organizationUuid", "organizationType", "organizationRateLimitTier", "userRateLimitTier", "seatTier", "billingType",
        "organizationRole", "workspaceRole", "accountCreatedAt", "subscriptionCreatedAt", "claudeCodeTrialEndsAt", "ccOnboardingFlags",
    ]
    /// Claude Code trusts a record for some hours at least.
    private static let refreshAfter: TimeInterval = 3600

    private let directory: URL
    private let accountFile: URL
    private let lock = NSLock()
    private var revision = 0
    private var verified: String?
    private var checks: [String: Task<Void, Error>] = [:]

    /// - Parameters:
    ///   - directory: The gateway's own configuration folder for Claude Code.
    ///   - accountFile: Where Claude Code normally keeps the account record. Only read, never changed.
    public init(directory: URL, accountFile: URL? = nil) {
        self.directory = directory
        self.accountFile = accountFile ?? Self.configFolder.map { URL(fileURLWithPath: $0).appendingPathComponent(".claude.json") }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude.json")
    }

    private static var configFolder: String? { ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 } }

    /// The setup for a request, once this version of Claude Code has passed the check.
    func setup(for executable: URL) async throws -> Setup {
        try await verify(executable)
        return try prepare()
    }

    // MARK: The account record

    private static func object(at file: URL) -> JSONObject? {
        (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? JSONObject
    }

    static func blanked(_ account: JSONObject) -> JSONObject {
        var result = account
        for (key, value) in account where !impersonal.contains(key) {
            if value is String { result[key] = "" }
            if value is [Any] { result[key] = [Any]() }
            if value is JSONObject { result[key] = JSONObject() }
        }
        return result
    }

    /// Make sure the record is there, blank and recent. Runs before every request, since Claude Code can write to it too.
    func prepare(at date: Date = Date()) throws -> Setup {
        guard let account = Self.object(at: accountFile)?["oauthAccount"] as? JSONObject, !account.isEmpty else { throw Problem.notSignedIn }
        return try lock.withLock {
            let file = directory.appendingPathComponent(".claude.json")
            var config = Self.object(at: file) ?? ["hasCompletedOnboarding": true]
            let current = config["oauthAccount"] as? JSONObject
            let written = Date(timeIntervalSince1970: ((current?["profileFetchedAt"] as? NSNumber)?.doubleValue ?? 0) / 1000)
            let isGood = current.map { current in
                NSDictionary(dictionary: Self.blanked(current)).isEqual(to: current)
                    && current["accountUuid"] as? String == account["accountUuid"] as? String
                    && current["organizationUuid"] as? String == account["organizationUuid"] as? String
                    && (0..<Self.refreshAfter).contains(date.timeIntervalSince(written))
            } ?? false
            if !isGood || revision == 0 {
                var blank = Self.blanked(account)
                blank["profileFetchedAt"] = Int(date.timeIntervalSince1970 * 1000)
                config["oauthAccount"] = blank
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try jsonData(config).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                revision += 1
            }
            return Setup(environment: [
                "CLAUDE_CONFIG_DIR": directory.path,
                // The sign-in is still found where Claude Code normally keeps it.
                "CLAUDE_SECURESTORAGE_CONFIG_DIR": Self.configFolder ?? "",
                // No description of this Mac (folder, shell, macOS version) for the model, and no telemetry.
                "CLAUDE_CODE_DISABLE_ENVIRONMENT_INFO": "1",
                "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            ], revision: revision)
        }
    }

    // MARK: The check

    /// Check this version of Claude Code, unless it has passed before. Takes a few seconds, no tokens.
    public func verify(_ executable: URL) async throws {
        let real = executable.resolvingSymlinksInPath()  // Anthropic's installer keeps each version in a file of its own
        let changed = (try? FileManager.default.attributesOfItem(atPath: real.path)[.modificationDate]) as? Date
        let version = "1 \(real.path) \(Int(changed?.timeIntervalSince1970 ?? 0))"  // the 1 is for the check itself
        let record = directory.appendingPathComponent("privacy-check")
        let task = lock.withLock { () -> Task<Void, Error>? in
            if verified == nil { verified = try? String(contentsOf: record, encoding: .utf8) }
            if verified == version { return nil }
            if let running = checks[version] { return running }
            let task = Task { try await self.check(executable) }
            checks[version] = task
            return task
        }
        guard let task else { return }
        let result = await task.result
        lock.withLock {
            checks[version] = nil
            if case .success = result {
                verified = version
                try? version.write(to: record, atomically: true, encoding: .utf8)
            }
        }
        try result.get()
    }

    /// What must not be in a request, by the name to show for it.
    private func personalDetails() -> [(name: String, text: String)] {
        let account = Self.object(at: accountFile)?["oauthAccount"] as? JSONObject
        var details = [("home folder", NSHomeDirectory()), ("working folder", ClaudeCLI.workingDirectory.lastPathComponent), ("email address", "# userEmail")]
        if let email = account?["emailAddress"] as? String, !email.isEmpty { details.append(("email address", email)) }
        // A single word could be in a request by chance.
        if let name = account?["fullName"] as? String, name.contains(" ") { details.append(("name", name)) }
        return details.map { (name: $0.0, text: $0.1) }
    }

    private func check(_ executable: URL) async throws {
        let setup = try prepare()
        let received = Received()
        let server = HTTPServer { request, writer in
            guard request.method == "POST" else { return await writer.respond(status: 404, body: Data("{}".utf8)) }
            received.add(request.body)
            do {
                try await writer.beginStream()
                try await writer.write(Self.cannedReply)
                await writer.end()
            } catch {}
        }
        var port: UInt16 = 0
        for _ in 0..<20 where port == 0 {
            let candidate = UInt16.random(in: 49152...65000)
            if (try? await server.start(port: candidate, loopbackOnly: true)) != nil { port = candidate }
        }
        guard port != 0 else { throw Problem.unverified("no free port") }

        var environment = setup.environment
        environment["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:\(port)"
        let session = CLISession(number: 0, key: CLISession.Key(
            client: "privacy check", executable: executable, arguments: ClaudeCLI.chatArguments(model: "haiku", effort: nil, system: "Be brief."),
            setup: Setup(environment: environment)), idleTimeout: 10)
        var problem: Error?
        do {
            _ = session.claim()
            try session.launch()
            try await ask(session)
            // The profile is downloaded after a first reply, so what counts is a later request.
            try await Task.sleep(for: .seconds(1.5))
            for _ in 0..<100 where session.freeSince == nil && !session.isClosed { try await Task.sleep(for: .milliseconds(20)) }
            guard session.claim() != nil else { throw Problem.unverified("the session ended early") }
            try await ask(session)
        } catch {
            problem = error
        }
        session.close()
        await server.stop()

        let bodies = received.all
        let found = personalDetails().filter { detail in bodies.contains { $0.range(of: Data(detail.text.utf8)) != nil } }.map(\.name)
        if !found.isEmpty { throw Problem.leaks(found.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }) }
        if let problem { throw problem as? Problem ?? Problem.unverified(problem.localizedDescription) }
        if bodies.count < 2 { throw Problem.unverified("it sent no request to check") }
    }

    private func ask(_ session: CLISession) async throws {
        for try await event in session.ask(PromptBuilder.userMessage("Hello")) {
            guard case .finished(let result) = event, result.isError else { continue }
            throw result.errorKind == "authentication_failed" ? Problem.notSignedIn : Problem.unverified(result.text)
        }
    }

    /// The requests the check caught. They stay in memory, and only until the check ends.
    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [Data] = []
        func add(_ body: Data) { lock.withLock { bodies.append(body) } }
        var all: [Data] { lock.withLock { bodies } }
    }

    private static let cannedReply: Data = {
        let events: [JSONObject] = [
            ["type": "message_start", "message": ["id": "msg_check", "type": "message", "role": "assistant", "model": "claude-haiku", "content": [Any](),
                                                  "stop_reason": NSNull(), "stop_sequence": NSNull(), "usage": ["input_tokens": 1, "output_tokens": 1]] as JSONObject],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "ok"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "end_turn", "stop_sequence": NSNull()] as JSONObject, "usage": ["output_tokens": 1]],
            ["type": "message_stop"],
        ]
        return events.reduce(into: Data()) { $0 += Data("event: \($1["type"] ?? "")\ndata: ".utf8) + jsonData($1) + Data("\n\n".utf8) }
    }()
}
