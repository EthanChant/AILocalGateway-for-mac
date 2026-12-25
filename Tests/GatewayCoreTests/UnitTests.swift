import Foundation
import Testing
@testable import GatewayCore

private let local = RemoteAddress(host: "127.0.0.1", isLoopback: true)

@Suite struct HTTPParserTests {
    private func parse(_ text: String) -> HTTPParse {
        HTTPParser.parse(Data(text.utf8), remote: local)
    }

    @Test func parsesRequestWithBody() throws {
        let result = parse("POST /v1/chat/completions?x=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nX-Session-Id: abc\r\n\r\nhelloNEXT")
        guard case .request(let request, let consumed) = result else {
            Issue.record("expected a request")
            return
        }
        #expect(request.method == "POST")
        #expect(request.path == "/v1/chat/completions")
        #expect(request.header("x-session-id") == "abc")
        #expect(String(decoding: request.body, as: UTF8.self) == "hello")
        #expect(consumed == Data("POST /v1/chat/completions?x=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\nX-Session-Id: abc\r\n\r\nhello".utf8).count)
        #expect(request.keepAlive)
    }

    @Test func waitsForTheRestOfTheBody() {
        guard case .incomplete(let wantsContinue) = parse("POST / HTTP/1.1\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\nabc") else {
            Issue.record("expected incomplete")
            return
        }
        #expect(wantsContinue)
        guard case .incomplete(false) = parse("GET /health HTTP/1.1\r\nHost") else {
            Issue.record("expected incomplete head")
            return
        }
    }

    @Test func decodesChunkedBody() {
        guard case .request(let request, _) = parse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6;x=y\r\n world\r\n0\r\n\r\n") else {
            Issue.record("expected a request")
            return
        }
        #expect(String(decoding: request.body, as: UTF8.self) == "hello world")
    }

    @Test func rejectsBadRequests() {
        guard case .invalid(400, _) = parse("NONSENSE\r\n\r\n") else {
            Issue.record("expected 400")
            return
        }
        guard case .invalid(413, _) = parse("POST / HTTP/1.1\r\nContent-Length: 99999999999\r\n\r\n") else {
            Issue.record("expected 413")
            return
        }
    }

    @Test func connectionCloseAndHTTP10() {
        guard case .request(let closing, _) = parse("GET / HTTP/1.1\r\nConnection: close\r\n\r\n"),
              case .request(let old, _) = parse("GET / HTTP/1.0\r\n\r\n") else {
            Issue.record("expected requests")
            return
        }
        #expect(!closing.keepAlive)
        #expect(!old.keepAlive)
    }
}

@Suite struct PromptBuilderTests {
    @Test func singleQuestionPassesThroughUnchanged() {
        let built = PromptBuilder.build(messages: [
            ["role": "system", "content": "Translate to French."],
            ["role": "user", "content": "Good morning"],
        ])
        #expect(built.prompt == "Good morning")
        #expect(built.system == "Translate to French.")  // the client's system prompt and nothing else
        #expect(built.images.isEmpty)
    }

    @Test func noSystemPromptMeansAnEmptyOne() {
        #expect(PromptBuilder.build(messages: [["role": "user", "content": "Hi"]]).system.isEmpty)
    }

    @Test func multiTurnBecomesATranscript() {
        let built = PromptBuilder.build(messages: [
            ["role": "user", "content": "Hi"],
            ["role": "assistant", "content": "Hello!"],
            ["role": "user", "content": [["type": "text", "text": "And now?"]]],
        ])
        #expect(built.prompt == "User: Hi\n\nAssistant: Hello!\n\nUser: And now?")
        #expect(built.system.contains(PromptBuilder.transcriptNote))
    }

    @Test func toolsAndToolHistory() {
        let tools: [Any] = [["type": "function", "function": ["name": "get_weather", "parameters": ["type": "object"]]]]
        let built = PromptBuilder.build(messages: [
            ["role": "user", "content": "Weather in Oslo?"],
            ["role": "assistant", "content": NSNull(), "tool_calls": [
                ["id": "call_1", "type": "function", "function": ["name": "get_weather", "arguments": "{\"city\":\"Oslo\"}"]],
            ]],
            ["role": "tool", "tool_call_id": "call_1", "content": "4 degrees"],
        ], tools: tools, toolChoice: "required")
        #expect(built.system.contains("\"name\":\"get_weather\""))
        #expect(!built.system.contains("\"type\":\"function\""))  // only the inner schema is sent
        #expect(built.system.contains("You must call at least one tool"))
        #expect(built.prompt.contains("\"arguments\":{\"city\":\"Oslo\"}"))
        #expect(built.prompt.contains("Tool result (call_1): 4 degrees"))
    }

    @Test func namedToolChoiceAndJSONSchema() {
        let built = PromptBuilder.build(
            messages: [["role": "user", "content": "x"]],
            tools: [["type": "function", "function": ["name": "a"]]],
            toolChoice: ["type": "function", "function": ["name": "a"]],
            jsonMode: true, jsonSchema: ["type": "object"]
        )
        #expect(built.system.contains("You must call the tool \"a\""))
        #expect(built.system.contains(PromptBuilder.jsonInstructions))
        #expect(built.system.contains("{\"type\":\"object\"}"))
    }

    @Test func imagesBecomeStreamJSONInput() throws {
        let built = PromptBuilder.build(messages: [["role": "user", "content": [
            ["type": "text", "text": "What is this?"],
            ["type": "image_url", "image_url": ["url": "data:image/png;base64,AAAA"]],
            ["type": "image_url", "image_url": ["url": "https://example.com/cat.png"]],
        ]]])
        #expect(built.images == [PromptImage(mediaType: "image/png", base64: "AAAA")])
        #expect(built.prompt == "What is this?\n[Image: https://example.com/cat.png]")
        let line = try #require(JSONSerialization.jsonObject(with: PromptBuilder.cliInput(for: built)) as? JSONObject)
        let content = try #require((line["message"] as? JSONObject)?["content"] as? [JSONObject])
        #expect(content.count == 2)
        #expect(content[1]["type"] as? String == "image")
    }

    @Test func textsThatLookLikeCommandsReachTheModel() throws {
        func sent(_ text: String) throws -> String? {
            let built = PromptBuilder.build(messages: [["role": "user", "content": text]])
            let line = try JSONSerialization.jsonObject(with: PromptBuilder.cliInput(for: built)) as? JSONObject
            return (line?["message"] as? JSONObject)?["content"] as? String
        }
        #expect(try sent("/clear") == "User: /clear")
        #expect(try sent(" \n/cost") == "User:  \n/cost")
        #expect(try sent("Either/or") == "Either/or")
    }

    @Test func savedUsageNumbersAreNotLive() {
        #expect(ClaudeUsage.isLive(["rate_limits": ["limits": [], "five_hour": ["utilization": 1]]]))
        #expect(!ClaudeUsage.isLive(["rate_limits": ["five_hour": ["utilization": 1]]]))
        #expect(!ClaudeUsage.isLive([:]))
    }

    @Test func veryLongSystemPromptMovesIntoTheInput() {
        let long = String(repeating: "x", count: PromptBuilder.maxSystemArgumentBytes + 1)
        let built = PromptBuilder.build(messages: [["role": "system", "content": long], ["role": "user", "content": "hi"]])
        #expect(built.system.utf8.count < 2000)
        #expect(built.prompt.hasPrefix("<system_instructions>"))
        #expect(built.prompt.hasSuffix("hi"))
    }

    @Test func systemOnlyRequestIsStillAnswered() {
        let built = PromptBuilder.build(messages: [["role": "system", "content": "Say hi"]])
        #expect(built.prompt == "Say hi")
    }
}

@Suite struct ReplyParserTests {
    @Test func stripsFences() {
        #expect(ReplyParser.stripFences("```json\n{\"a\": 1}\n```") == "{\"a\": 1}")
        #expect(ReplyParser.stripFences("  plain  ") == "plain")
    }

    @Test func findsToolCalls() throws {
        let calls = try #require(ReplyParser.toolCalls(in: "```json\n{\"tool_calls\": [{\"name\": \"f\", \"arguments\": {\"x\": 1}}, {\"name\": \"g\"}]}\n```"))
        #expect(calls.map(\.name) == ["f", "g"])
        #expect(calls[0].arguments == "{\"x\":1}")
        #expect(calls[1].arguments == "{}")
        #expect(calls[0].id.hasPrefix("call_"))
        #expect(calls[0].id != calls[1].id)
    }

    @Test func plainTextIsNotAToolCall() {
        #expect(ReplyParser.toolCalls(in: "The weather is fine.") == nil)
        #expect(ReplyParser.toolCalls(in: "{\"answer\": 42}") == nil)
        #expect(ReplyParser.toolCalls(in: "{\"tool_calls\": []}") == nil)
    }
}

/// What Claude Code answers to the "initialize" handshake, shortened.
let initializeResponse = #"""
{"type":"control_response","response":{"subtype":"success","request_id":"models","response":{"commands":[],"models":[\
{"value":"default","resolvedModel":"claude-opus-9","displayName":"Default (recommended)","supportedEffortLevels":["low","medium","high","xhigh","max"]},\
{"value":"opus","resolvedModel":"claude-opus-9","displayName":"Opus 9","description":"For complex work","supportedEffortLevels":["low","medium","high","xhigh","max"]},\
{"value":"sonnet","resolvedModel":"claude-sonnet-9-20270101","displayName":"Sonnet 9","supportedEffortLevels":["low","medium","high","xhigh","max","ultra"]},\
{"value":"claude-opus-4-6","resolvedModel":"claude-opus-4-6","displayName":"Opus 4.6","overflow":true,"supportedEffortLevels":["low","medium","high","max"]},\
{"value":"claude-haiku-4-5-20251001","resolvedModel":"claude-haiku-4-5-20251001","displayName":"Haiku 4.5","overflow":true}]}}}
"""#.replacingOccurrences(of: "\\\n", with: "")

@Suite struct ModelCatalogTests {
    let catalog = ModelCatalog(models: ClaudeCLI.parseModels(initializeResponse))

    @Test func takesModelsAndLevelsFromClaudeCode() {
        #expect(catalog.models.map(\.id) == ["claude-opus-9", "claude-sonnet-9", "claude-opus-4-6", "claude-haiku-4-5"])
        #expect(catalog.models.map(\.name) == ["Opus 9", "Sonnet 9", "Opus 4.6", "Haiku 4.5"])
        #expect(catalog.models.map(\.isOlder) == [false, false, true, true])
        #expect(catalog.efforts == ["low", "medium", "high", "xhigh", "max", "ultra"])  // a level we never heard of
        #expect(catalog.efforts.map(ModelCatalog.label(forEffort:)) == ["Low", "Medium", "High", "Extra high", "Max", "Ultra"])
        #expect(catalog.effort == "medium")
        #expect(catalog.servingModel.id == "claude-sonnet-9")
        #expect(ClaudeCLI.parseModels("not json\n{}").isEmpty)
        #expect(ModelCatalog(models: []).models == ModelCatalog.builtIn)
    }

    @Test func findsModelsByAnyName() {
        #expect(catalog.find("opus")?.model.id == "claude-opus-9")
        #expect(catalog.find("claude-sonnet-9")?.model.cliName == "claude-sonnet-9-20270101")
        #expect(catalog.find("claude-sonnet-9-20270101")?.model.id == "claude-sonnet-9")
        #expect(catalog.find("claude-sonnet-9")?.effort == nil)
        #expect(catalog.find("claude-sonnet-9-low")?.model.id == "claude-sonnet-9")
        #expect(catalog.find("claude-sonnet-9-low")?.effort == "low")
        #expect(catalog.find("opus-xhigh")?.effort == "xhigh")
        #expect(catalog.find("opus-nothink")?.effort == "none")
        #expect(catalog.find("gpt-4o") == nil)
        #expect(catalog.find("gpt-low") == nil)
        #expect(catalog.find(nil) == nil)
    }

    @Test func effortRules() throws {
        let opus = try #require(catalog.find("opus")).model
        let older = try #require(catalog.find("claude-opus-4-6")).model
        let none = try #require(catalog.find("claude-haiku-4-5")).model
        #expect(catalog.effort(for: opus) == "medium")
        #expect(catalog.effort(for: opus, requested: "max") == "max")
        #expect(catalog.effort(for: opus, requested: "none") == "low")
        #expect(catalog.effort(for: opus, requested: "bogus") == "medium")
        let extraHigh = ModelCatalog(models: catalog.models, defaults: .init(effort: "xhigh"))
        #expect(extraHigh.effort(for: opus) == "xhigh")
        #expect(extraHigh.effort(for: older) == "high")  // no xhigh: the next level down
        #expect(catalog.effort(for: none) == nil)
        #expect(catalog.effort(for: none, requested: "high") == nil)
        // A saved level that no longer exists goes back to the default.
        #expect(ModelCatalog(models: catalog.models, defaults: .init(effort: "gone")).effort == "medium")
    }

    @Test func servingModelAndOverride() {
        let models = catalog.models
        var fallback = ModelCatalog(models: models, defaults: .init(alias: "opus", effort: "high"), forced: .init(alias: "sonnet", effort: "max"))
        #expect(fallback.servingModel.name == "Opus 9")
        #expect(fallback.choose(requested: nil, reasoningEffort: nil) == .init(model: models[0], effort: "high", modelSource: .defaults, effortSource: .defaults))
        #expect(fallback.choose(requested: "gpt-4o", reasoningEffort: nil) == .init(model: models[0], effort: "high", isUnknownName: true, modelSource: .defaults, effortSource: .defaults))
        #expect(fallback.choose(requested: "sonnet", reasoningEffort: "max") == .init(model: models[1], effort: "max"))
        #expect(fallback.choose(requested: "sonnet-low", reasoningEffort: "max") == .init(model: models[1], effort: "low"))
        // Each of the two can come from the client or the default. A level that doesn't exist counts as none.
        #expect(fallback.choose(requested: "sonnet", reasoningEffort: nil).effortSource == .defaults)
        #expect(fallback.choose(requested: "sonnet", reasoningEffort: "bogus").effortSource == .defaults)
        #expect(fallback.choose(requested: "sonnet", reasoningEffort: "none").effortSource == .client)
        #expect(fallback.choose(requested: "", reasoningEffort: "low") == .init(model: models[0], effort: "low", modelSource: .defaults))

        // The other mode has its own model and effort, and changing them leaves the defaults alone.
        fallback.overridesClients = true
        #expect(fallback.choose(requested: "opus-low", reasoningEffort: "low") == .init(model: models[1], effort: "max", modelSource: .forced, effortSource: .forced))
        fallback.active.effort = "low"
        #expect(fallback.choose(requested: "opus", reasoningEffort: nil) == .init(model: models[1], effort: "low", modelSource: .forced, effortSource: .forced))
        fallback.overridesClients = false
        #expect(fallback.active == .init(alias: "opus", effort: "high"))
        // A chosen model that Claude Code no longer lists: Sonnet.
        #expect(ModelCatalog(models: models, defaults: .init(alias: "claude-gone")).servingModel.name == "Sonnet 9")
    }
}

@Suite struct UsageTests {
    private func usage(_ rates: String) -> ClaudeUsage? {
        let line = #"{"type":"control_response","response":{"subtype":"success","response":{"rate_limits":"# + rates + "}}}"
        return ClaudeCLI.controlResponses("not json\n" + line).first.flatMap(ClaudeUsage.init)
    }

    @Test func limitsAndCredits() throws {
        let found = try #require(usage(#"""
        {"limits":[{"kind":"session","percent":7,"percent_precise":6.4,"resets_at":"2026-12-24T15:00:00+00:00","scope":null},
        {"kind":"weekly_all","percent":80,"resets_at":"2026-12-28T12:00:00.5+00:00","scope":null},
        {"kind":"weekly_scoped","percent":95,"resets_at":null,"scope":{"model":{"display_name":"Opus"}}}],
        "meter":{"warning":75,"critical":90},"extra_usage":{"credits_can_pay":"no"},"spend":{"balance":null}}
        """#.replacingOccurrences(of: "\n", with: "")))
        #expect(found.limits.map(\.name) == ["Current session", "This week", "This week, Opus"])
        #expect(found.limits.map(\.percent) == [6.4, 80, 95])
        #expect(found.limits.map(found.level(of:)) == [.normal, .warning, .critical])
        #expect(found.limits[0].resetsAt == Date(timeIntervalSince1970: 1_798_124_400))
        #expect(found.limits[1].resetsAt != nil)
        #expect(found.hasCredits == false && found.creditBalance == nil)
    }

    @Test func olderAnswersAndBalances() throws {
        let plain = try #require(usage(#"{"five_hour":{"utilization":12,"resets_at":null},"seven_day":null}"#))
        #expect(plain.limits.map(\.kind) == ["session"])
        #expect(plain.hasCredits == nil)  // not said: no warning
        let empty = try #require(usage(#"{"spend":{"balance":{"amount_minor":0,"currency":"USD","exponent":2}}}"#))
        #expect(empty.hasCredits == false)
        let paid = try #require(usage(#"{"extra_usage":{"credits_can_pay":"yes"},"spend":{"balance":{"amount_minor":1250,"currency":"USD","exponent":2}}}"#))
        #expect(paid.hasCredits == true && paid.creditBalance?.contains("12") == true)
        #expect(usage("null") == nil)
    }

    @Test func alertsFireOncePerLevelAndSession() {
        let reset = Date(timeIntervalSince1970: 1_798_124_400)
        var tracker = UsageAlertTracker()
        func level(_ percent: Double, week: Double = 0, resets: Date? = reset) -> Int? {
            tracker.alert(for: ClaudeUsage(limits: [.init(kind: "session", percent: percent, resetsAt: resets), .init(kind: "weekly_all", percent: week)]))?.level
        }
        #expect(level(24.9) == nil)
        #expect(level(25) == 25)
        #expect(level(30, resets: reset + 1) == nil)  // the time may shift a little
        #expect(level(78) == 75)  // passed 50 and 75 at once: only the higher one
        #expect(level(80) == 80)
        #expect(level(91) == 90)
        #expect(level(94.9) == nil)
        #expect(level(95) == 95)
        #expect(level(100) == nil)
        // Reopening the app repeats nothing.
        tracker = try! JSONDecoder().decode(UsageAlertTracker.self, from: JSONEncoder().encode(tracker))
        #expect(level(100) == nil)
        // A new session starts over, whether or not there was a pause without one.
        #expect(level(26, resets: reset + 5 * 3600) == 25)
        #expect(level(0, resets: nil) == nil)
        #expect(level(27, resets: reset + 5 * 3600) == 25)
        // The week alone doesn't notify.
        #expect(level(10, week: 96, resets: reset + 10 * 3600) == nil)
    }

    @Test func alertTexts() {
        let reset = Date(timeIntervalSince1970: 1_798_124_400)
        func alert(_ level: Int, week: Double) -> UsageAlert {
            UsageAlert(level: level, session: .init(kind: "session", percent: Double(level) + 0.7, resetsAt: reset), week: .init(kind: "weekly_all", percent: week, resetsAt: reset))
        }
        #expect(alert(25, week: 49.9).title == "You've used 25% of this session")
        #expect(!alert(25, week: 49.9).body.contains("week"))
        #expect(alert(25, week: 50).body.contains("This week: 50% used."))
        #expect(alert(75, week: 75).body.contains("75% used, getting high"))
        #expect(alert(80, week: 90).body.contains("⚠️ This week: 90% used"))
        for level in UsageAlert.levels {
            #expect(alert(level, week: 0).title.contains("⚠️") == (level >= 90))
            #expect(alert(level, week: 0).body.contains("Resets") == (level == 95))
        }
        #expect(alert(25, week: 95).body.contains("Resets"))
    }

    @Test func fableIsListedApart() {
        let models = ModelCatalog.builtIn + [
            ClaudeModel(alias: "claude-fable-5", cliName: "claude-fable-5", name: "Fable 5", efforts: [], isOlder: true),
            ClaudeModel(alias: "claude-opus-5", cliName: "claude-opus-5", name: "Opus 5", efforts: [], isOlder: true),
        ]
        let catalog = ModelCatalog(models: models)
        #expect(catalog.current.map(\.name) == ["Opus 5.6", "Sonnet 5.6", "Haiku 5.5"])
        #expect(catalog.older.map(\.name) == ["Opus 5"])
        #expect(catalog.needingCredits.map(\.name) == ["Fable 5.2", "Fable 5"])
    }
}

@Suite struct ClientTests {
    private func request(_ remote: RemoteAddress, agent: String?) -> HTTPRequest {
        HTTPRequest(method: "POST", path: "/", version: "HTTP/1.1", headers: agent.map { ["user-agent": $0] } ?? [:], body: Data(), remote: remote)
    }

    @Test func appNames() {
        #expect(LocalApp.name(forPath: "/Applications/Zed.app/Contents/MacOS/zed") == "Zed")
        #expect(LocalApp.name(forPath: "/Applications/Google Chrome.app/Contents/Frameworks/X.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper") == "Google Chrome")
        #expect(LocalApp.name(forPath: "/usr/bin/curl") == "curl")
    }

    @Test func networkDevicesGoByKeyName() {
        let device = RemoteAddress(host: "192.168.0.8", isLoopback: false, port: 5000)
        let named = Client.identify(request(device, agent: "Mozilla/5.0 (iPad)"), serverPort: 1, keyName: "iPad")
        #expect(named.name == "iPad")
        #expect(named.place == "192.168.0.8")
        #expect(Client.identify(request(device, agent: "Mozilla/5.0"), serverPort: 1, keyName: nil).name == "Unknown device")
        // A local connection whose owner can't be seen falls back to what the client calls itself.
        let local = RemoteAddress(host: "127.0.0.1", isLoopback: true, port: 1)
        #expect(Client.identify(request(local, agent: "MyTool/2.0 (x)"), serverPort: 1, keyName: nil).name == "MyTool")
    }

    @Test func activityIsKeptPerModelAndEffort() {
        let store = ActivityStore()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let zed = Client(name: "Zed", place: "This Mac"), pad = Client(name: "iPad", place: "192.168.0.8")
        func opus(_ effort: String, _ source: ModelCatalog.Source = .client) -> ModelCatalog.Choice {
            .init(model: ClaudeModel(alias: "opus", cliName: "opus", name: "Opus", efforts: []), effort: effort, effortSource: source)
        }
        let low = store.begin(client: zed, choice: opus("low"), at: start)
        _ = store.begin(client: zed, choice: opus("max"), at: start + 5)
        let other = store.begin(client: pad, choice: opus("low"), at: start)
        #expect(store.begin(client: zed, choice: opus("low"), at: start + 1) == low)
        store.end(low, .done, duration: 2)
        store.end(other, .failed, duration: 1)

        let rows = store.recent(at: start + 10)
        #expect(rows.map(\.client.name) == ["Zed", "Zed", "iPad"])  // the same model at two efforts: two rows, newest first
        #expect(rows.map(\.effort) == ["max", "low", "low"])
        #expect(rows.map(\.running) == [1, 1, 0])
        #expect(rows.map(\.requests) == [1, 2, 1])
        #expect(rows[2].outcome == .failed)

        let clients = ClientActivity.byClient(rows)
        #expect(clients.map(\.client.name) == ["Zed", "iPad"])
        #expect(clients[0].running == 2)
        #expect(clients[0].requests == 3)
        #expect(clients[0].effort == "max")  // the newest

        // After an hour only clients with a running request are left.
        #expect(store.recent(at: start + 4000).map(\.client.name) == ["Zed", "Zed"])

        // Low by default is kept apart from low by request.
        #expect(store.begin(client: zed, choice: opus("low", .defaults), at: start + 4000) != low)
        #expect(store.recent(at: start + 4000).map(\.effortSource) == [.defaults, .client, .client])
    }
}

@Suite struct StoreTests {
    @Test func keysPersistAndValidate() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gw-keys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = KeyStore(file: file)
        #expect(!store.isValid(""))
        let key = store.add(name: " iPad ")
        #expect(key.name == "iPad")
        #expect(key.key.hasPrefix("sk-gw-"))
        #expect(key.masked.contains("••••"))
        #expect(store.isValid(key.key))
        #expect(!store.isValid(key.key + "x"))
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)

        let reloaded = KeyStore(file: file)
        #expect(reloaded.keys.map(\.key) == [key.key])
        #expect(reloaded.keys.map(\.id) == [key.id])
        reloaded.remove(id: key.id)
        #expect(!reloaded.isValid(key.key))
    }

    @Test func keysCanBeEdited() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gw-keys-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = KeyStore(file: file)
        let first = store.add(name: "iPad"), second = store.add(name: "Laptop")

        let edited = try store.update(id: first.id, name: " Tablet ", key: "  my-own-secret-key-2026\n")
        #expect(edited.name == "Tablet")
        #expect(edited.key == "my-own-secret-key-2026")
        #expect(edited.created == first.created)
        #expect(store.isValid("my-own-secret-key-2026"))
        #expect(!store.isValid(first.key))  // the old value stops working
        #expect(KeyStore(file: file).isValid("my-own-secret-key-2026"))  // and the change is saved

        #expect(throws: KeyStore.EditError.tooShort) { try store.update(id: first.id, name: "x", key: "short") }
        #expect(throws: KeyStore.EditError.hasSpaces) { try store.update(id: first.id, name: "x", key: "has a space in the key") }
        #expect(throws: KeyStore.EditError.duplicate) { try store.update(id: first.id, name: "x", key: second.key) }
        #expect(throws: KeyStore.EditError.notFound) { try store.update(id: UUID(), name: "x", key: "another-valid-key-123") }
        #expect(store.isValid("my-own-secret-key-2026"))  // failed edits change nothing
    }

    @Test func logKeepsRecentEntries() {
        let log = LogStore()
        for index in 0..<10 { log.info("line \(index)") }
        #expect(log.entries(from: 0).count == 10)
        #expect(log.entries(from: 7).map(\.message) == ["line 7", "line 8", "line 9"])
        #expect(log.entries(from: 10).isEmpty)
    }

    @Test func webPageOrigins() {
        #expect(Gateway.isWebPageOrigin("https://evil.example"))
        #expect(Gateway.isWebPageOrigin("null"))
        #expect(!Gateway.isWebPageOrigin("http://localhost:3000"))
        #expect(!Gateway.isWebPageOrigin("http://127.0.0.1:8080"))
        #expect(!Gateway.isWebPageOrigin("chrome-extension://abcdef"))
    }
}
