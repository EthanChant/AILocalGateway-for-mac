import Foundation

/// Token counts reported by the CLI for one request.
public struct TokenUsage: Equatable, Sendable {
    public var prompt = 0
    public var completion = 0
    public init(prompt: Int = 0, completion: Int = 0) {
        self.prompt = prompt
        self.completion = completion
    }
}

public struct CLIResult: Sendable {
    public var text: String
    public var isError: Bool
    /// The CLI's error category, e.g. "authentication_failed" or "rate_limit".
    public var errorKind: String?
    public var usage: TokenUsage
}

public enum CLIEvent: Sendable {
    /// The CLI started and reports the model it will use.
    case started(model: String)
    /// Claude began answering.
    case responding
    case text(String)
    case finished(CLIResult)
}

public enum CLIError: LocalizedError {
    case notFound
    case launchFailed(String)
    case failed(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .notFound: return "Claude Code isn't installed (the `claude` command was not found)"
        case .launchFailed(let detail): return "Could not start the claude CLI: \(detail)"
        case .failed(let detail): return detail
        case .timedOut: return "The claude CLI took too long and was stopped"
        }
    }
}

public struct CLIInvocation: Sendable {
    public var executable: URL
    public var arguments: [String]
    public var extraEnvironment: [String: String] = [:]
    public var input: Data

    public init(executable: URL, arguments: [String], extraEnvironment: [String: String] = [:], input: Data) {
        self.executable = executable
        self.arguments = arguments
        self.extraEnvironment = extraEnvironment
        self.input = input
    }
}

public enum ClaudeCLI {
    /// Hard limit for one CLI call.
    public static let timeout: TimeInterval = 15 * 60

    // MARK: Locating the CLI

    /// Where the `claude` command usually lives. Apps opened from Finder don't get the shell's PATH,
    /// so these are checked directly before asking a login shell.
    static var candidatePaths: [String] {
        let home = NSHomeDirectory()
        return [
            "\(home)/.local/bin/claude",  // Anthropic's installer
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.claude/local/claude",
            "\(home)/.npm-global/bin/claude",
        ]
    }

    /// Find the `claude` executable, or nil. Set CLAUDE_GATEWAY_CLI to force a path.
    public static func locate() -> URL? {
        let files = FileManager.default
        if let forced = ProcessInfo.processInfo.environment["CLAUDE_GATEWAY_CLI"], files.isExecutableFile(atPath: forced) {
            return URL(fileURLWithPath: forced)
        }
        if let found = candidatePaths.first(where: { files.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: found)
        }
        // Last resort: ask the user's login shell, which knows about nvm, asdf and custom PATHs.
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let output = try? runToEnd(URL(fileURLWithPath: shell), ["-lic", "command -v claude"], timeout: 10)
        let path = output?.stdout.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return path.hasPrefix("/") && files.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    // MARK: Environment

    /// Environment for the CLI: ours, minus API credentials so the subscription sign-in is used.
    public static func environment(extra: [String: String] = [:]) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for name in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"] { environment[name] = nil }
        // If the app was started from inside a Claude Code session, that session's variables would make
        // the CLI describe the session (its scratchpad and so on) to the model. Start clean instead.
        // (With them the CLI also makes an extra model call per request, to name the "session".)
        // CLAUDE_CONFIG_DIR stays: it says where the sign-in lives.
        for name in environment.keys
        where (name.hasPrefix("CLAUDE_") && name != "CLAUDE_CONFIG_DIR") || name == "CLAUDECODE" || name == "AI_AGENT" {
            environment[name] = nil
        }
        return environment.merging(extra) { _, new in new }
    }

    /// An empty folder to run the CLI from, so Claude sees no project files.
    public static let workingDirectory: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeGateway-cwd", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    // MARK: Short commands

    public struct Output: Sendable {
        public var status: Int32
        public var stdout: String
        public var stderr: String
    }

    /// Run a short command to completion (blocking). `input` is a line or two for its standard input.
    public static func runToEnd(_ executable: URL, _ arguments: [String], input: String? = nil, timeout: TimeInterval = 30) throws -> Output {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment()
        process.currentDirectoryURL = workingDirectory
        let stdout = Pipe(), stderr = Pipe()
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        if let stdin, let input {
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        // Read both pipes fully before waiting, so a chatty command can't block on a full pipe.
        var errorData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errorData = stderr.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        timer.cancel()
        return Output(
            status: process.terminationStatus,
            stdout: String(decoding: outputData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            stderr: String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    // MARK: Streaming a request

    /// Run `claude --print` with stream-json output and yield its events.
    /// Ending the stream early (or cancelling the task that reads it) stops the CLI.
    public static func stream(_ invocation: CLIInvocation) -> AsyncThrowingStream<CLIEvent, Error> {
        AsyncThrowingStream { continuation in
            let process = Process()
            process.executableURL = invocation.executable
            process.arguments = invocation.arguments
            process.environment = environment(extra: invocation.extraEnvironment)
            process.currentDirectoryURL = workingDirectory
            let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = stderr

            let state = StreamState()
            let finished = DispatchGroup()  // stdout closed, stderr closed, process exited
            for _ in 0..<3 { finished.enter() }

            stdout.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    finished.leave()
                    return
                }
                for line in state.lines(adding: data) {
                    guard let event = state.event(fromLine: line) else { continue }
                    continuation.yield(event)
                    // The reply is complete. Ending the stream here stops the CLI (see onTermination) before
                    // its own after-turn work, which would add a couple of seconds and another model call.
                    if case .finished = event { continuation.finish() }
                }
            }
            stderr.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    finished.leave()
                    return
                }
                state.addErrorOutput(data)
            }
            process.terminationHandler = { process in
                RunningProcesses.shared.remove(process)
                finished.leave()
            }

            do {
                try process.run()
            } catch {
                stdout.fileHandleForReading.readabilityHandler = nil
                stderr.fileHandleForReading.readabilityHandler = nil
                continuation.finish(throwing: CLIError.launchFailed(error.localizedDescription))
                return
            }
            RunningProcesses.shared.add(process)
            if !process.isRunning { RunningProcesses.shared.remove(process) }  // it may have exited already

            DispatchQueue.global().async {
                // Fails harmlessly if the CLI exited before reading its input.
                try? stdin.fileHandleForWriting.write(contentsOf: invocation.input)
                try? stdin.fileHandleForWriting.close()
            }
            let timer = DispatchWorkItem {
                state.markTimedOut()
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)

            finished.notify(queue: .global()) {
                timer.cancel()
                if state.sawResult {
                    continuation.finish()
                } else if state.timedOut {
                    continuation.finish(throwing: CLIError.timedOut)
                } else {
                    let detail = state.errorOutput.isEmpty ? "exit code \(process.terminationStatus)" : state.errorOutput
                    continuation.finish(throwing: CLIError.failed(detail))
                }
            }
            continuation.onTermination = { _ in
                if process.isRunning { process.terminate() }
            }
        }
    }

    // MARK: Questions to Claude Code itself

    /// Ask Claude Code for its model list: the one its own model picker shows, with each model's effort levels.
    /// Blocks for a second or two.
    public static func models(executable: URL) throws -> [ClaudeModel] {
        let output = try ask("initialize", executable)
        let models = parseModels(output.stdout)
        guard !models.isEmpty else {
            throw CLIError.failed(output.stderr.isEmpty ? "Claude Code did not report its models" : output.stderr)
        }
        return models
    }

    /// Ask Claude Code how much of the subscription's limits is used. Blocks for a second or two.
    public static func usage(executable: URL) throws -> ClaudeUsage {
        let output = try ask("get_usage", executable)
        guard let response = controlResponses(output.stdout).first, let usage = ClaudeUsage(response) else {
            throw CLIError.failed(output.stderr.isEmpty ? "Claude Code did not report the usage" : output.stderr)
        }
        return usage
    }

    /// Send one of the requests Claude Code's SDK uses. This calls no model and uses no tokens.
    private static func ask(_ subtype: String, _ executable: URL) throws -> Output {
        try runToEnd(
            executable,
            ["--print", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
             "--setting-sources", "", "--disable-slash-commands", "--strict-mcp-config", "--no-session-persistence", "--tools", ""],
            input: #"{"type":"control_request","request_id":"gateway","request":{"subtype":"\#(subtype)"}}"# + "\n"
        )
    }

    static func controlResponses(_ output: String) -> [[String: Any]] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  object["type"] as? String == "control_response" else { return nil }
            return (object["response"] as? [String: Any])?["response"] as? [String: Any]
        }
    }

    static func parseModels(_ output: String) -> [ClaudeModel] {
        for response in controlResponses(output) {
            guard let entries = response["models"] as? [[String: Any]] else { continue }
            var models: [ClaudeModel] = []
            for entry in entries {
                // "default" only repeats one of the other models.
                guard let alias = entry["value"] as? String, !alias.isEmpty, alias != "default" else { continue }
                let model = ClaudeModel(
                    alias: alias,
                    cliName: entry["resolvedModel"] as? String ?? alias,
                    name: entry["displayName"] as? String ?? alias,
                    detail: entry["description"] as? String ?? "",
                    efforts: entry["supportedEffortLevels"] as? [String] ?? [],
                    isOlder: entry["overflow"] as? Bool ?? false
                )
                if !models.contains(where: { $0.id == model.id }) { models.append(model) }
            }
            return models
        }
        return []
    }
}

/// Parses the CLI's stream-json lines. Shared between the pipe-reading callbacks, hence the lock.
final class StreamState: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var errorData = Data()
    private var errorKind: String?
    private var result = false
    private var timeout = false
    private var messageText = ""  // text of the message being written
    private var messageInput = 0  // its input tokens
    private var usage = TokenUsage()  // completed messages so far

    var sawResult: Bool { lock.withLock { result } }
    var timedOut: Bool { lock.withLock { timeout } }
    var errorOutput: String {
        lock.withLock { String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func markTimedOut() { lock.withLock { timeout = true } }

    func addErrorOutput(_ data: Data) {
        lock.withLock { if errorData.count < 16 * 1024 { errorData.append(data) } }
    }

    /// Add bytes from stdout and return the complete lines now available.
    func lines(adding data: Data) -> [Data] {
        lock.withLock {
            pending.append(data)
            var lines: [Data] = []
            while let newline = pending.firstIndex(of: 0x0A) {
                lines.append(pending.subdata(in: pending.startIndex..<newline))
                pending.removeSubrange(pending.startIndex...newline)
            }
            return lines
        }
    }

    func event(fromLine line: Data) -> CLIEvent? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        switch type {
        case "system":
            guard object["subtype"] as? String == "init" else { return nil }
            return .started(model: object["model"] as? String ?? "")
        case "stream_event":
            guard let event = object["event"] as? [String: Any] else { return nil }
            func count(_ usage: Any?, _ keys: String...) -> Int {
                keys.reduce(0) { $0 + (((usage as? [String: Any])?[$1] as? NSNumber)?.intValue ?? 0) }
            }
            switch event["type"] as? String {
            case "message_start":
                let input = count((event["message"] as? [String: Any])?["usage"],
                                  "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")
                lock.withLock {
                    messageText = ""
                    messageInput = input
                }
                return .responding
            case "content_block_delta":
                guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                      let text = delta["text"] as? String, !text.isEmpty else { return nil }
                lock.withLock { messageText += text }
                return .text(text)
            case "message_delta":
                // The end of one message. Unless Claude stopped to use one of the CLI's tools, it is the reply.
                let reason = (event["delta"] as? [String: Any])?["stop_reason"] as? String
                let output = count(event["usage"], "output_tokens")
                return lock.withLock {
                    usage.prompt += messageInput
                    usage.completion += output
                    messageInput = 0
                    guard let reason, reason != "tool_use", reason != "pause_turn", !result else { return nil }
                    result = true
                    return .finished(CLIResult(text: messageText, isError: false, errorKind: nil, usage: usage))
                }
            default:
                return nil
            }
        case "assistant":
            // An error from the API (not signed in, usage limit, ...) arrives as a synthetic assistant message.
            if let kind = object["error"] as? String { lock.withLock { errorKind = kind } }
            return nil
        case "result":
            let usage = object["usage"] as? [String: Any] ?? [:]
            func count(_ key: String) -> Int { (usage[key] as? NSNumber)?.intValue ?? 0 }
            // Reached when the reply's end was not seen above: errors, and CLIs without partial messages.
            let (kind, alreadyFinished): (String?, Bool) = lock.withLock {
                defer { result = true }
                return (errorKind, result)
            }
            if alreadyFinished { return nil }
            return .finished(CLIResult(
                text: object["result"] as? String ?? "",
                isError: (object["is_error"] as? Bool) ?? false,
                errorKind: kind,
                usage: TokenUsage(
                    prompt: count("input_tokens") + count("cache_creation_input_tokens") + count("cache_read_input_tokens"),
                    completion: count("output_tokens")
                )
            ))
        default:
            return nil
        }
    }
}

/// The CLI processes currently running, so they can all be stopped when the gateway stops.
public final class RunningProcesses: @unchecked Sendable {
    public static let shared = RunningProcesses()
    private let lock = NSLock()
    private var processes: [ObjectIdentifier: Process] = [:]

    func add(_ process: Process) { lock.withLock { processes[ObjectIdentifier(process)] = process } }
    func remove(_ process: Process) { lock.withLock { processes[ObjectIdentifier(process)] = nil } }

    public var count: Int { lock.withLock { processes.count } }

    public func terminateAll() {
        let running = lock.withLock { Array(processes.values) }
        for process in running where process.isRunning { process.terminate() }
    }
}
