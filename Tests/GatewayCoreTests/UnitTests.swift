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

@Suite struct ModelCatalogTests {
    @Test func listsVariants() {
        let catalog = ModelCatalog()
        #expect(catalog.variants.map(\.id) == [
            "claude-sonnet-5-5", "claude-sonnet-5-5-low", "claude-opus-5-5", "claude-opus-5-5-low",
            "claude-fable-5-2", "claude-fable-5-2-low", "claude-haiku-5-5",
        ])
        #expect(catalog.defaultVariant.id == "claude-sonnet-5-5")
        #expect(catalog.defaultVariant.effort == "medium")
    }

    @Test func datedCLINamesGetCleanIDs() {
        let catalog = ModelCatalog(cliNames: ["haiku": "claude-haiku-4-5-20251001", "bogus": "x", "opus": ""])
        let haiku = catalog.variant(named: "claude-haiku-4-5")
        #expect(haiku?.cliName == "claude-haiku-4-5-20251001")
        #expect(catalog.variant(named: "claude-haiku-4-5-20251001") == haiku)
        #expect(catalog.variant(named: "opus")?.cliName == "claude-opus-5-5")
        #expect(catalog.variant(named: "opus")?.effort == "medium")
        #expect(catalog.variant(named: "opus-low")?.id == "claude-opus-5-5-low")
        #expect(catalog.variant(named: "gpt-4o") == nil)
        #expect(catalog.variant(named: nil) == nil)
    }

    @Test func aNewModelFromRefreshChangesTheIDs() {
        // What Refresh Models does when the CLI reports newer models: the ids follow the new names.
        let refreshed = ModelCatalog(cliNames: ["sonnet": "claude-sonnet-6", "haiku": "claude-haiku-6-20270101"])
        #expect(refreshed.variants.map(\.id).prefix(2) == ["claude-sonnet-6", "claude-sonnet-6-low"])
        #expect(refreshed.variant(named: "claude-haiku-6")?.cliName == "claude-haiku-6-20270101")
        #expect(refreshed.variant(named: "claude-opus-5-5") != nil)  // families not refreshed keep their model
        #expect(refreshed.variant(named: "claude-sonnet-5-5") == nil)  // the old id is gone: requests fall back to the default
        #expect(refreshed.defaultVariant.id == "claude-sonnet-6")
    }

    @Test func effortRules() throws {
        let catalog = ModelCatalog()
        let sonnet = try #require(catalog.variant(named: "claude-sonnet-5-5"))
        let low = try #require(catalog.variant(named: "claude-sonnet-5-5-low"))
        let haiku = try #require(catalog.variant(named: "haiku"))
        #expect(catalog.effort(for: sonnet, reasoningEffort: nil) == "medium")
        #expect(catalog.effort(for: sonnet, reasoningEffort: "high") == "high")
        #expect(catalog.effort(for: sonnet, reasoningEffort: "none") == "low")
        #expect(catalog.effort(for: sonnet, reasoningEffort: "bogus") == "medium")
        #expect(catalog.effort(for: low, reasoningEffort: "max") == "low")
        #expect(catalog.effort(for: haiku, reasoningEffort: "high") == "high")
        // The "-nothink" ids of earlier versions now mean "-low".
        #expect(catalog.variant(named: "claude-opus-5-5-nothink")?.id == "claude-opus-5-5-low")
        // Haiku has no -low id; asking for one gives plain Haiku, not the default model.
        #expect(catalog.variant(named: "claude-haiku-5-5-low")?.id == "claude-haiku-5-5")
        #expect(catalog.variant(named: "haiku-low")?.id == "claude-haiku-5-5")
        #expect(catalog.variant(named: "claude-haiku-5-5-nothink")?.id == "claude-haiku-5-5")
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
