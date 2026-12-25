import Foundation

public enum GatewayError: LocalizedError {
    case portInUse(UInt16)

    public var errorDescription: String? {
        switch self {
        case .portInUse(let port): return "Port \(port) is already in use by another program"
        }
    }
}

/// The gateway: an OpenAI-compatible HTTP API that answers requests with `claude --print` processes.
public final class Gateway: @unchecked Sendable {
    public let keys: KeyStore
    public let log: LogStore

    private let lock = NSLock()
    private var catalogValue: ModelCatalog
    private var cliValue: URL?
    private var server: HTTPServer?
    private var requests = 0
    private var port: UInt16 = 0
    private let activityStore = ActivityStore()
    /// Earlier turns, for clients that send a session id and only the newest turn.
    private let conversations = SessionStore()
    let cliSessions = CLISessionPool()
    /// Keeps personal details out of requests. Nil only in tests.
    private let privacy: PrivacyGuard?
    /// Called if the server stops by itself after starting (for example, the network stack fails).
    public var onFailure: (@Sendable (String) -> Void)?

    /// Called after each chat request that Claude answered or refused.
    public var onRequestFinished: (@Sendable () -> Void)?

    public init(keys: KeyStore, log: LogStore, catalog: ModelCatalog = ModelCatalog(), privacy: PrivacyGuard?) {
        self.privacy = privacy
        self.keys = keys
        self.log = log
        self.catalogValue = catalog
    }

    public var catalog: ModelCatalog {
        get { lock.withLock { catalogValue } }
        set { lock.withLock { catalogValue = newValue } }
    }

    /// The `claude` executable. Looked up on first use if not set.
    public var cliPath: URL? {
        get { lock.withLock { cliValue } }
        set { lock.withLock { cliValue = newValue } }
    }

    /// Chat requests handled since launch.
    public var requestCount: Int { lock.withLock { requests } }

    /// What each client has been running in the last hour.
    public var activity: [ClientActivity] { activityStore.recent() }

    // MARK: Lifecycle

    public func start(port: UInt16, lanAccess: Bool) async throws {
        await stop()
        // Binding can succeed next to a listener on another address, so check that nothing answers first.
        guard !Self.isServing(port: port) else { throw GatewayError.portInUse(port) }
        let server = HTTPServer { [weak self] request, writer in
            await self?.handle(request, writer)
        }
        server.onFailure = { [weak self] error in
            self?.log.error("The server stopped: \(error.localizedDescription)")
            self?.onFailure?(error.localizedDescription)
        }
        try await server.start(port: port, loopbackOnly: !lanAccess)
        lock.withLock {
            self.server = server
            self.port = port
        }
        if lanAccess {
            log.info("Listening on port \(port): this Mac needs no key, devices on the network need an API key")
        } else {
            log.info("Listening on http://127.0.0.1:\(port) (this Mac only)")
        }
    }

    public func stop() async {
        let server = lock.withLock { () -> HTTPServer? in
            defer { self.server = nil }
            return self.server
        }
        guard let server else { return }
        await server.stop()
        RunningProcesses.shared.terminateAll()
        log.info("Gateway stopped")
    }

    /// Close the sessions kept open for a next request, for example because the account changed.
    public func closeIdleSessions() { cliSessions.closeIdle() }

    /// True when something accepts TCP connections on the port on this Mac.
    public static func isServing(port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    // MARK: Routing

    func handle(_ request: HTTPRequest, _ writer: ResponseWriter) async {
        if let refusal = accessRefusal(for: request) {
            log.warning("Refused \(request.method) \(request.path) from \(request.remote): \(refusal.reason)")
            await writer.respond(status: refusal.status, body: OpenAIResponse.error(refusal.message, type: "invalid_request_error", code: refusal.code))
            return
        }
        // Clients often forget the /v1 prefix or add a trailing slash; accept both.
        var path = request.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        if path == "/chat/completions" || path == "/models" { path = "/v1" + path }

        switch (request.method, path) {
        case ("GET", "/health"), ("GET", "/"):
            await writer.respond(status: 200, body: jsonData(["status": "ok", "model": catalog.servingModel.id]))
        case ("GET", "/v1/models"):
            let created = Int(Date().timeIntervalSince1970)
            let models = catalog.models.map { ["id": $0.id, "object": "model", "created": created, "owned_by": "anthropic"] as JSONObject }
            await writer.respond(status: 200, body: jsonData(["object": "list", "data": models]))
        case ("POST", "/v1/chat/completions"):
            await chat(request, writer)
        default:
            await writer.respond(status: 404, body: OpenAIResponse.error(
                "Unknown endpoint \(request.method) \(request.path). The base URL should end in /v1.",
                type: "invalid_request_error", code: "not_found"))
        }
    }

    private struct Refusal {
        var status: Int
        var message: String
        var code: String
        var reason: String
    }

    /// Requests from this Mac pass freely. Network devices need an API key, and so do web pages:
    /// without this, any site open in a browser on this Mac could use the gateway.
    private func accessRefusal(for request: HTTPRequest) -> Refusal? {
        let fromNetwork = !request.remote.isLoopback
        let fromWebPage = request.header("origin").map(Self.isWebPageOrigin) ?? false
        guard fromNetwork || fromWebPage else { return nil }
        if keys.isValid(Self.keySent(with: request)) { return nil }
        return fromNetwork
            ? Refusal(status: 401, message: "Invalid API key", code: "invalid_api_key", reason: "missing or wrong API key")
            : Refusal(status: 403, message: "Requests from web pages need an API key", code: "origin_not_allowed",
                      reason: "web page origin \(request.header("origin") ?? "") without an API key")
    }

    private static func keySent(with request: HTTPRequest) -> String {
        var sent = request.header("authorization") ?? ""
        if sent.lowercased().hasPrefix("bearer ") { sent = String(sent.dropFirst(7)) }
        return sent.trimmingCharacters(in: .whitespaces)
    }

    /// True for a browser page on some website. Local pages and browser extensions don't count.
    static func isWebPageOrigin(_ origin: String) -> Bool {
        guard let url = URL(string: origin), let scheme = url.scheme?.lowercased() else { return true }  // e.g. "null"
        guard scheme == "http" || scheme == "https" else { return false }
        let host = (url.host ?? "").lowercased()
        return !(host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host.hasSuffix(".localhost"))
    }

    // MARK: Chat completions

    private func chat(_ request: HTTPRequest, _ writer: ResponseWriter) async {
        guard let body = (try? JSONSerialization.jsonObject(with: request.body)) as? JSONObject else {
            await writer.respond(status: 400, body: OpenAIResponse.error("Invalid JSON body", type: "invalid_request_error", code: "invalid_json"))
            return
        }
        guard var messages = body["messages"] as? [JSONObject], !messages.isEmpty else {
            await writer.respond(status: 400, body: OpenAIResponse.error("`messages` must be a non-empty list", type: "invalid_request_error", code: "invalid_messages"))
            return
        }
        lock.withLock { requests += 1 }

        // Optional memory for clients that send only the newest turn.
        let sessionID = body["session_id"] as? String ?? request.header("x-session-id")
        if let sessionID { messages = conversations.messages(for: sessionID) + messages }

        let toolChoice = body["tool_choice"]
        var tools = body["tools"] as? [Any]
        if tools?.isEmpty == true || toolChoice as? String == "none" { tools = nil }
        let format = body["response_format"] as? JSONObject
        let formatType = format?["type"] as? String
        let jsonMode = formatType == "json_object" || formatType == "json_schema"
        let built = PromptBuilder.build(
            messages: messages, tools: tools, toolChoice: toolChoice, jsonMode: jsonMode,
            jsonSchema: (format?["json_schema"] as? JSONObject)?["schema"]
        )

        let catalog = self.catalog
        let requested = body["model"] as? String
        let choice = catalog.choose(requested: requested, reasoningEffort: body["reasoning_effort"] as? String)
        let claude = choice.model, effort = choice.effort
        let model = requested ?? claude.id  // echo the client's own name back
        let streaming = body["stream"] as? Bool ?? false
        let includeUsage = (body["stream_options"] as? JSONObject)?["include_usage"] as? Bool ?? false

        guard let executable = cliPath ?? ClaudeCLI.locate() else {
            log.error("Claude Code isn't installed: the `claude` command was not found")
            await writer.respond(status: 503, body: OpenAIResponse.error(
                "Claude Code isn't installed. Open Claude Gateway to install it.", type: "server_error", code: "claude_cli_missing"))
            return
        }
        cliPath = executable

        let setup: PrivacyGuard.Setup
        do {
            setup = try await privacy?.setup(for: executable) ?? PrivacyGuard.Setup()
        } catch {
            log.error("503: \(error.localizedDescription)")
            let code = error as? PrivacyGuard.Problem == .notSignedIn ? "claude_not_signed_in" : "privacy_check_failed"
            await writer.respond(status: 503, body: OpenAIResponse.error(error.localizedDescription, type: "server_error", code: code))
            return
        }
        let arguments = ClaudeCLI.chatArguments(model: claude.cliName, effort: effort, system: built.system)

        var details = [claude.cliName]
        if let effort { details.append("\(effort) effort") }
        if choice.isUnknownName { details.append("unknown model \"\(model)\", using the default") }
        if catalog.overridesClients, let requested, catalog.find(requested)?.model != claude { details.append("instead of \"\(requested)\"") }
        if streaming { details.append("streaming") }
        if let tools { details.append("\(tools.count) tools") }
        if jsonMode { details.append("JSON mode") }
        if !built.images.isEmpty { details.append("\(built.images.count) image(s)") }
        let keySent = Self.keySent(with: request)
        let client = Client.identify(request, serverPort: lock.withLock { port }, keyName: keys.key(matching: keySent)?.name)
        log.info("POST \(request.path) from \(client.name) (\(client.place)): \(details.joined(separator: ", "))")

        let context = ChatContext(
            id: "chatcmpl-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            model: model, hasTools: tools != nil, jsonMode: jsonMode, includeUsage: includeUsage, started: Date(),
            remember: { [conversations] reply in
                guard let sessionID else { return }
                let history = messages.filter { !["system", "developer"].contains($0["role"] as? String ?? "") }
                conversations.store(history + [["role": "assistant", "content": reply]], for: sessionID)
            }
        )
        let call = CLICall(key: CLISession.Key(client: Self.sessionOwner(client, request.remote, keySent), executable: executable, arguments: arguments, setup: setup),
                           message: PromptBuilder.cliInput(for: built))
        let activity = activityStore.begin(client: client, choice: choice, unknownModel: choice.isUnknownName ? requested : nil)
        let outcome = streaming
            ? await streamReply(call, context, writer)
            : await completeReply(call, context, writer)
        activityStore.end(activity, outcome, duration: Date().timeIntervalSince(context.started))
        onRequestFinished?()
    }

    /// Clients never share a session. Another address or API key means another client; on this Mac, where no key
    /// is needed, so does another app.
    static func sessionOwner(_ client: Client, _ remote: RemoteAddress, _ keySent: String) -> String {
        "\(remote.isLoopback ? client.id : remote.host)\n\(keySent)"
    }

    /// What to ask, and which sessions may answer it.
    private struct CLICall {
        var key: CLISession.Key
        var message: Data
    }

    private struct ChatContext {
        var id: String
        var model: String
        var hasTools: Bool
        var jsonMode: Bool
        var includeUsage: Bool
        var started: Date
        var remember: (String) -> Void

        var elapsed: String { String(format: "%.1fs", Date().timeIntervalSince(started)) }
    }

    private struct Failure {
        var status: Int
        var message: String
        var type = "server_error"
        var code = "claude_cli_error"

        var body: Data { OpenAIResponse.error(message, type: type, code: code) }

        /// The CLI ran but reported an error instead of a reply.
        init(result: CLIResult) {
            switch result.errorKind {
            case "authentication_failed":
                self.init(status: 503, message: "Claude Code is not signed in. Open Claude Gateway and sign in with your Claude subscription.",
                          code: "claude_not_signed_in")
            case "rate_limit":
                self.init(status: 429, message: result.text, type: "rate_limit_error", code: "rate_limit_exceeded")
            default:
                self.init(status: 500, message: "Claude CLI failed: \(result.text.isEmpty ? "unknown error" : result.text)")
            }
        }

        init(error: Error?) {
            self.init(status: error is CLIError && (error as? CLIError)?.isTimeout == true ? 504 : 500,
                      message: "Claude CLI failed: \(error?.localizedDescription ?? "it ended without a reply")")
        }

        init(status: Int, message: String, type: String = "server_error", code: String = "claude_cli_error") {
            self.status = status
            self.message = message
            self.type = type
            self.code = code
        }
    }

    /// Non-streaming: wait for the whole reply, then answer once.
    private func completeReply(_ call: CLICall, _ context: ChatContext, _ writer: ResponseWriter) async -> ClientActivity.Outcome {
        var result: CLIResult?
        var failure: Error?
        var answeredBy = ""
        do {
            let (session, number) = try await cliSessions.session(for: call.key)
            answeredBy = Self.label(session, number)
            for try await event in session.ask(call.message) {
                if case .finished(let finished) = event { result = finished }
            }
        } catch {
            failure = error
        }
        if Task.isCancelled {
            log.info("Client disconnected after \(context.elapsed); stopped the request\(answeredBy)")
            return .disconnected
        }
        guard let result, !result.isError else {
            let failure = result.map(Failure.init(result:)) ?? Failure(error: failure)
            log.error("\(failure.status) after \(context.elapsed): \(failure.message)\(answeredBy)")
            await writer.respond(status: failure.status, body: failure.body)
            return .failed
        }
        let text = context.jsonMode ? ReplyParser.stripFences(result.text) : result.text
        let toolCalls = context.hasTools ? ReplyParser.toolCalls(in: text) : nil
        context.remember(text)
        logDone(context, result.usage, toolCalls, answeredBy)
        await writer.respond(status: 200, body: OpenAIResponse.completion(
            id: context.id, model: context.model, text: text, toolCalls: toolCalls, usage: result.usage))
        return .done
    }

    /// Streaming: forward text as server-sent events while Claude writes.
    private func streamReply(_ call: CLICall, _ context: ChatContext, _ writer: ResponseWriter) async -> ClientActivity.Outcome {
        /// With tools or JSON mode the reply may have to be read whole before any of it can be sent.
        enum Mode { case forward, undecided, hold }
        var mode: Mode = context.jsonMode ? .hold : context.hasTools ? .undecided : .forward
        var held = ""
        var fullText = ""
        var result: CLIResult?
        var failure: Error?
        var answeredBy = ""
        var keepAlive: Task<Void, Never>?
        defer { keepAlive?.cancel() }

        func chunk(_ delta: JSONObject?, finish: String? = nil, usage: TokenUsage? = nil) -> Data {
            OpenAIResponse.chunk(id: context.id, model: context.model, delta: delta, finish: finish, usage: usage)
        }
        // The response starts only once Claude does, so earlier failures can still use a proper HTTP status.
        func begin() async throws {
            guard keepAlive == nil else { return }
            try await writer.beginStream()
            try await writer.write(chunk(["role": "assistant", "content": ""]))
            keepAlive = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    if Task.isCancelled { break }
                    try? await writer.write(OpenAIResponse.keepAlive)
                }
            }
        }

        do {
            do {
                let (session, number) = try await cliSessions.session(for: call.key)
                answeredBy = Self.label(session, number)
                for try await event in session.ask(call.message) {
                    switch event {
                    case .started:
                        break
                    case .responding:
                        try await begin()
                    case .finished(let finished):
                        result = finished
                    case .text(let text):
                        try await begin()
                        fullText += text
                        if mode == .forward {
                            try await writer.write(chunk(["content": text]))
                            continue
                        }
                        held += text
                        if mode == .undecided, let first = held.first(where: { !$0.isWhitespace }) {
                            // A tool call is a JSON object, possibly inside a code fence. Anything else is prose.
                            if first == "{" || first == "`" {
                                mode = .hold
                            } else {
                                mode = .forward
                                try await writer.write(chunk(["content": held]))
                            }
                        }
                    }
                }
            } catch let error as CLIError {
                failure = error
            }
            if Task.isCancelled {
                log.info("Client disconnected after \(context.elapsed); stopped the request\(answeredBy)")
                return .disconnected
            }
            guard let result, !result.isError else {
                let failure = result.map(Failure.init(result:)) ?? Failure(error: failure)
                log.error("\(failure.status) after \(context.elapsed): \(failure.message)\(answeredBy)")
                if writer.hasResponded {
                    try await writer.write(Data("data: ".utf8) + failure.body + Data("\n\n".utf8))
                    try await writer.write(OpenAIResponse.done)
                    await writer.end()
                } else {
                    await writer.respond(status: failure.status, body: failure.body)
                }
                return .failed
            }

            try await begin()
            var toolCalls: [ToolCall]?
            if mode != .forward {
                if held.isEmpty { held = result.text }
                let text = context.jsonMode ? ReplyParser.stripFences(held) : held
                toolCalls = context.hasTools ? ReplyParser.toolCalls(in: text) : nil
                if let toolCalls {
                    let calls = toolCalls.enumerated().map { index, call in call.json.merging(["index": index]) { _, new in new } }
                    try await writer.write(chunk(["tool_calls": calls]))
                } else if !text.isEmpty {
                    try await writer.write(chunk(["content": text]))
                }
            }
            try await writer.write(chunk([:], finish: toolCalls == nil ? "stop" : "tool_calls"))
            if context.includeUsage { try await writer.write(chunk(nil, usage: result.usage)) }
            try await writer.write(OpenAIResponse.done)
            await writer.end()
            context.remember(fullText.isEmpty ? result.text : fullText)
            logDone(context, result.usage, toolCalls, answeredBy)
            return .done
        } catch {
            // Writing failed: the client went away.
            log.info("Client disconnected after \(context.elapsed); stopped the request\(answeredBy)")
            return .disconnected
        }
    }

    private static func label(_ session: CLISession, _ request: Int) -> String { " (shared session \(session.number), request \(request))" }

    private func logDone(_ context: ChatContext, _ usage: TokenUsage, _ toolCalls: [ToolCall]?, _ answeredBy: String) {
        let calls = toolCalls.map { ", tool calls: " + $0.map(\.name).joined(separator: ", ") } ?? ""
        log.info("200 in \(context.elapsed), \(usage.prompt) + \(usage.completion) tokens\(calls)\(answeredBy)")
    }
}

extension CLIError {
    var isTimeout: Bool {
        if case .timedOut = self { return true }
        return false
    }
}
