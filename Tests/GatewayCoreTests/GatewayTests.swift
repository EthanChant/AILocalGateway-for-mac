import Foundation
import Testing
@testable import GatewayCore

/// A stand-in for the `claude` command. Like the real one it answers one stream-json message after another until its
/// input closes. It records its arguments and its latest message. The prompt picks the behaviour.
private let fakeCLI = #"""
#!/bin/sh
delta() { printf '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"%s"}}}\n' "$1"; }
result() { printf '{"type":"result","subtype":"success","is_error":%s,"result":"%s","usage":{"input_tokens":7,"cache_read_input_tokens":3,"output_tokens":5}}\n' "$1" "$2"; }
forgets=yes
context=""
while IFS= read -r input; do
  case "$input" in
    *'"\/clear"'*|*'"/clear"'*)
      if [ $forgets = yes ]; then context=""; echo '{"type":"conversation_reset"}'; fi
      result false ''
      continue ;;
  esac
  context="$context$input"
  if [ -n "$FAKE_CLAUDE_DUMP" ]; then
    { for a in "$@"; do printf 'arg:%s\n' "$a"; done
      printf 'apikey:%s\n' "${ANTHROPIC_API_KEY-unset}"
      printf 'attachments off:%s\n' "$CLAUDE_CODE_DISABLE_ATTACHMENTS"
      printf 'pid:%s\n' "$$"
      printf 'input:%s\n' "$context"; } > "$FAKE_CLAUDE_DUMP"
  fi
  echo '{"type":"system","subtype":"init","model":"claude-sonnet-5-5"}'
  case "$input" in
    *MODE_AUTH*)
      echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Not logged in"}]},"error":"authentication_failed"}'
      result true "Not logged in" ;;
    *MODE_CRASH*)
      echo "something broke" >&2
      exit 3 ;;
    *MODE_SLOW*)
      echo '{"type":"stream_event","event":{"type":"message_start"}}'
      exec sleep 30 ;;
    *MODE_TOOL*)
      echo '{"type":"stream_event","event":{"type":"message_start"}}'
      delta '{\"tool_calls\": [{\"name\": \"get_weather\", '
      delta '\"arguments\": {\"city\": \"Oslo\"}}]}'
      result false '{\"tool_calls\": [{\"name\": \"get_weather\", \"arguments\": {\"city\": \"Oslo\"}}]}' ;;
    *MODE_JSON*)
      echo '{"type":"stream_event","event":{"type":"message_start"}}'
      delta '```json\n{\"ok\": true}\n```'
      result false '```json\n{\"ok\": true}\n```' ;;
    *)
      case "$input" in *MODE_KEEPS_CONTEXT*) forgets=no ;; esac
      # Like the real CLI: the reply ends with message_delta, and the turn a little later with result.
      echo '{"type":"stream_event","event":{"type":"message_start","message":{"usage":{"input_tokens":7,"cache_read_input_tokens":3,"output_tokens":1}}}}'
      delta 'Hello'
      delta ' world'
      case "$input" in *MODE_PAUSE*) sleep 1 ;; esac
      echo '{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}}'
      result false 'Hello world' ;;
  esac
done
"""#

/// Starts a gateway on a free port, backed by the fake CLI.
private final class TestGateway {
    let gateway: Gateway
    let port: UInt16
    let directory: URL
    let dump: URL

    init() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("gw-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cli = directory.appendingPathComponent("claude")
        try fakeCLI.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        dump = directory.appendingPathComponent("dump.txt")
        setenv("FAKE_CLAUDE_DUMP", dump.path, 1)
        setenv("ANTHROPIC_API_KEY", "must-not-reach-the-cli", 1)

        gateway = Gateway(keys: KeyStore(file: directory.appendingPathComponent("keys.json")), log: LogStore(), privacy: nil)
        gateway.cliPath = cli
        // Stop sessions of earlier tests from counting here.
        RunningProcesses.shared.terminateAll()
        try await waitUntil { RunningProcesses.shared.count == 0 }
        var chosen: UInt16 = 0
        for _ in 0..<20 {
            let candidate = UInt16.random(in: 20000...60000)
            do {
                try await gateway.start(port: candidate, lanAccess: false)
                chosen = candidate
                break
            } catch {}
        }
        guard chosen != 0 else { throw GatewayError.portInUse(0) }
        port = chosen
    }

    func stop() async {
        await gateway.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    func request(_ path: String, body: JSONObject? = nil, headers: [String: String] = [:]) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try! JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    func json(_ path: String, body: JSONObject? = nil, headers: [String: String] = [:]) async throws -> (Int, JSONObject) {
        let (data, response) = try await URLSession.shared.data(for: request(path, body: body, headers: headers))
        let object = (try? JSONSerialization.jsonObject(with: data)) as? JSONObject ?? [:]
        return ((response as! HTTPURLResponse).statusCode, object)
    }

    /// The `data:` payloads of a streamed reply.
    func events(_ body: JSONObject) async throws -> [String] {
        let (bytes, _) = try await URLSession.shared.bytes(for: request("/v1/chat/completions", body: body))
        var events: [String] = []
        for try await line in bytes.lines where line.hasPrefix("data: ") {
            events.append(String(line.dropFirst(6)))
        }
        return events
    }

    var logLines: [String] { gateway.log.entries(from: 0).map(\.message) }

    var dumped: [String] {
        (try? String(contentsOf: dump, encoding: .utf8))?.components(separatedBy: "\n") ?? []
    }
}

private func chat(_ content: String, _ extra: JSONObject = [:]) -> JSONObject {
    extra.merging(["messages": [["role": "user", "content": content]]]) { current, _ in current }
}

private func message(_ reply: JSONObject) -> JSONObject {
    ((reply["choices"] as? [JSONObject])?.first?["message"] as? JSONObject) ?? [:]
}

private func deltas(_ events: [String]) -> [JSONObject] {
    events.compactMap { event in
        let object = (try? JSONSerialization.jsonObject(with: Data(event.utf8))) as? JSONObject
        return (object?["choices"] as? [JSONObject])?.first?["delta"] as? JSONObject
    }
}

// One gateway at a time: the fake CLI's dump file is shared through the environment.
@Suite(.serialized) struct GatewayTests {
    @Test func healthAndModels() async throws {
        let server = try await TestGateway()
        let (status, health) = try await server.json("/health")
        #expect(status == 200)
        #expect(health["status"] as? String == "ok")
        #expect(health["model"] as? String == "claude-sonnet-5-6")

        let (_, models) = try await server.json("/v1/models")
        let ids = (models["data"] as? [JSONObject])?.compactMap { $0["id"] as? String }
        #expect(ids == ["claude-opus-5-6", "claude-sonnet-5-6", "claude-fable-5-2", "claude-haiku-5-5"])

        let (_, withoutPrefix) = try await server.json("/models")
        #expect((withoutPrefix["data"] as? [JSONObject])?.count == 4)
        let (missing, _) = try await server.json("/v1/nothing")
        #expect(missing == 404)
        await server.stop()
    }

    @Test func completionPassesTheRightArgumentsToTheCLI() async throws {
        let server = try await TestGateway()
        let (status, reply) = try await server.json("/v1/chat/completions", body: chat("Hi there", ["model": "claude-opus-5-6"]))
        #expect(status == 200)
        #expect(message(reply)["content"] as? String == "Hello world")
        #expect(reply["model"] as? String == "claude-opus-5-6")
        #expect((reply["choices"] as? [JSONObject])?.first?["finish_reason"] as? String == "stop")
        let usage = reply["usage"] as? JSONObject
        #expect(usage?["prompt_tokens"] as? Int == 10)
        #expect(usage?["completion_tokens"] as? Int == 5)
        #expect(usage?["total_tokens"] as? Int == 15)

        let dumped = server.dumped
        #expect(dumped.contains { $0.hasPrefix("input:") && $0.contains("\"Hi there\"") })
        #expect(dumped.contains("attachments off:1"))  // or "@/some/file" in a text would send that file
        #expect(dumped.contains("arg:claude-opus-5-6"))
        #expect(dumped.contains("arg:--no-session-persistence"))
        #expect(!dumped.joined().contains("WebSearch"))  // none of Claude Code's tools
        let toolsFlag = try #require(dumped.firstIndex(of: "arg:--tools"))
        #expect(dumped[toolsFlag + 1] == "arg:")
        let systemFlag = try #require(dumped.firstIndex(of: "arg:--system-prompt"))
        #expect(dumped[systemFlag + 1] == "arg:")  // the client sent no system prompt, so there is none
        #expect(dumped.contains("arg:medium"))  // the default level
        #expect(dumped.contains("apikey:unset"))  // the API key never reaches the CLI
        #expect(server.gateway.requestCount == 1)
        await server.stop()
    }

    @Test func effortComesFromTheNameThenTheClientThenTheSetting() async throws {
        let server = try await TestGateway()
        server.gateway.catalog = ModelCatalog(defaults: .init(effort: "xhigh"))
        func sent(_ options: JSONObject) async throws -> (model: String, effort: String) {
            _ = try await server.json("/v1/chat/completions", body: chat("x", options))
            let dumped = server.dumped
            let model = try #require(dumped.firstIndex(of: "arg:--model"))
            let effort = dumped.firstIndex(of: "arg:--effort")
            return (dumped[model + 1], effort.map { dumped[$0 + 1] } ?? "")
        }
        #expect(try await sent(["model": "claude-opus-5-6"]) == ("arg:claude-opus-5-6", "arg:xhigh"))
        #expect(try await sent(["model": "haiku", "reasoning_effort": "high"]) == ("arg:claude-haiku-5-5", "arg:high"))
        #expect(try await sent(["model": "claude-opus-5-6-low", "reasoning_effort": "high"]) == ("arg:claude-opus-5-6", "arg:low"))
        #expect(try await sent(["model": "claude-sonnet-5-6-nothink"]) == ("arg:claude-sonnet-5-6", "arg:low"))
        #expect(try await sent(["model": "no-such-model"]) == ("arg:claude-sonnet-5-6", "arg:xhigh"))

        // Each model and effort is listed on its own, under the app that asked: this test runner.
        let activity = server.gateway.activity
        #expect(activity.count == 5)
        let fallback = try #require(activity.first)  // the newest: the unknown name, which got both defaults
        #expect(fallback.model == "Sonnet 5.6" && fallback.effort == "xhigh" && fallback.unknownModel == "no-such-model")
        #expect(fallback.modelSource == .defaults && fallback.effortSource == .defaults)
        #expect(activity.last?.modelSource == .client && activity.last?.effortSource == .defaults)
        #expect(Set(activity.map(\.client.place)) == ["This Mac"])
        let runner = LocalApp.name(forPath: try #require(Bundle.main.executablePath))
        #expect(Set(activity.map(\.client.name)) == [runner])
        try await waitUntil { server.gateway.activity.allSatisfy { $0.running == 0 && $0.outcome == .done } }

        // Switching modes takes effect on the next request, without a restart.
        server.gateway.catalog = ModelCatalog(forced: .init(alias: "opus", effort: "high"), overridesClients: true)
        #expect(try await sent(["model": "haiku-low", "reasoning_effort": "max"]) == ("arg:claude-opus-5-6", "arg:high"))

        // A model without effort levels gets no --effort at all.
        server.gateway.catalog = ModelCatalog(models: [ClaudeModel(alias: "old", cliName: "claude-old", name: "Old", efforts: [])])
        #expect(try await sent(["model": "old", "reasoning_effort": "high"]) == ("arg:claude-old", ""))
        await server.stop()
    }

    @Test func streaming() async throws {
        let server = try await TestGateway()
        let events = try await server.events(chat("Hi", ["stream": true, "stream_options": ["include_usage": true]]))
        #expect(events.last == "[DONE]")
        let content = deltas(events).compactMap { $0["content"] as? String }.joined()
        #expect(content == "Hello world")
        #expect(events.contains { $0.contains("\"finish_reason\":\"stop\"") })
        #expect(events.contains { $0.contains("\"total_tokens\":15") })
        #expect(server.dumped.contains("arg:--include-partial-messages"))
        await server.stop()
    }

    @Test func toolCalls() async throws {
        let server = try await TestGateway()
        let tools: [Any] = [["type": "function", "function": ["name": "get_weather"]]]
        let (_, reply) = try await server.json("/v1/chat/completions", body: chat("MODE_TOOL", ["tools": tools]))
        let calls = message(reply)["tool_calls"] as? [JSONObject]
        #expect(calls?.count == 1)
        #expect((calls?.first?["function"] as? JSONObject)?["name"] as? String == "get_weather")
        #expect((calls?.first?["function"] as? JSONObject)?["arguments"] as? String == "{\"city\":\"Oslo\"}")
        #expect(message(reply)["content"] is NSNull)
        #expect((reply["choices"] as? [JSONObject])?.first?["finish_reason"] as? String == "tool_calls")

        // Streamed: the JSON is held back and sent as one tool_calls delta.
        let events = try await server.events(chat("MODE_TOOL", ["tools": tools, "stream": true]))
        let streamed = deltas(events)
        #expect(streamed.compactMap { $0["content"] as? String }.joined().isEmpty)
        let streamedCalls = streamed.compactMap { $0["tool_calls"] as? [JSONObject] }.first
        #expect(streamedCalls?.first?["index"] as? Int == 0)
        #expect(events.contains { $0.contains("\"finish_reason\":\"tool_calls\"") })

        // With tools on offer but a prose answer, text still streams as it arrives.
        let prose = try await server.events(chat("Hi", ["tools": tools, "stream": true]))
        #expect(deltas(prose).compactMap { $0["content"] as? String }.filter { !$0.isEmpty } == ["Hello", " world"])
        await server.stop()
    }

    @Test func jsonModeStripsFences() async throws {
        let server = try await TestGateway()
        let body = chat("MODE_JSON", ["response_format": ["type": "json_object"]])
        let (_, reply) = try await server.json("/v1/chat/completions", body: body)
        #expect(message(reply)["content"] as? String == "{\"ok\": true}")
        let events = try await server.events(body.merging(["stream": true]) { _, new in new })
        #expect(deltas(events).compactMap { $0["content"] as? String }.joined() == "{\"ok\": true}")
        await server.stop()
    }

    @Test func sessionsRememberEarlierTurns() async throws {
        let server = try await TestGateway()
        _ = try await server.json("/v1/chat/completions", body: chat("First", ["session_id": "s1"]))
        _ = try await server.json("/v1/chat/completions", body: chat("Second", ["session_id": "s1"]))
        let input = server.dumped.joined(separator: "\n")
        #expect(input.contains("User: First"))
        #expect(input.contains("Assistant: Hello world"))
        #expect(input.contains("User: Second"))
        await server.stop()
    }

    @Test func aClientsRequestsShareASession() async throws {
        let server = try await TestGateway()
        /// The process that answered, and what it had been told by then.
        func ask(_ text: String, _ options: JSONObject = [:], key: String? = nil) async throws -> (pid: String, input: String) {
            let headers = key.map { ["Authorization": "Bearer \($0)"] } ?? [:]
            let (status, _) = try await server.json("/v1/chat/completions", body: chat(text, options), headers: headers)
            #expect(status == 200)
            let dumped = server.dumped
            // Free again as soon as the CLI has cleared the conversation.
            try await waitUntil { server.gateway.cliSessions.allFree }
            return (dumped.first { $0.hasPrefix("pid:") } ?? "", dumped.first { $0.hasPrefix("input:") } ?? "")
        }
        let first = try await ask("One")
        let second = try await ask("Two")
        #expect(second.pid == first.pid)
        // Also when the next request comes the moment the reply is there.
        for text in ["a", "b", "c"] { _ = try await server.json("/v1/chat/completions", body: chat(text)) }
        #expect(server.gateway.cliSessions.count == 1)
        try await waitUntil { server.gateway.cliSessions.allFree }
        #expect(second.input.contains("Two") && !second.input.contains("One"))  // nothing carries over
        #expect(server.logLines.contains { $0.hasSuffix("(shared session 1, request 2)") })

        // Another model, effort, system prompt or API key gets a session of its own.
        var others = [try await ask("x", ["model": "opus"]).pid, try await ask("x", ["reasoning_effort": "high"]).pid]
        others.append(try await ask("x", key: "key-one").pid)
        others.append(try await ask("x", key: "key-two").pid)
        others.append(try await ask("x", ["messages": [["role": "system", "content": "Be brief"], ["role": "user", "content": "x"]]]).pid)
        #expect(Set(others + [first.pid]).count == 6)
        #expect(try await ask("Three").pid == first.pid)
        #expect(server.logLines.contains { $0.hasSuffix("(shared session 1, request 6)") })
        #expect(server.gateway.cliSessions.count == 6)

        server.gateway.closeIdleSessions()
        try await waitUntil { RunningProcesses.shared.count == 0 }
        await server.stop()
    }

    @Test func requestsAtTheSameTimeGetSeparateSessions() async throws {
        let server = try await TestGateway()
        async let one = server.json("/v1/chat/completions", body: chat("MODE_PAUSE"))
        async let two = server.json("/v1/chat/completions", body: chat("MODE_PAUSE"))
        #expect(try await (one.0, two.0) == (200, 200))
        #expect(server.gateway.cliSessions.count == 2)
        await server.stop()
    }

    @Test func sessionsCloseWhenIdleAndWhenTheyCannotForget() async throws {
        let server = try await TestGateway()
        server.gateway.cliSessions.idleTimeout = 0.5
        _ = try await server.json("/v1/chat/completions", body: chat("Hi"))
        try await waitUntil { server.gateway.cliSessions.allFree }
        #expect(RunningProcesses.shared.count == 1)
        try await waitUntil { RunningProcesses.shared.count == 0 }

        server.gateway.cliSessions.idleTimeout = 30
        _ = try await server.json("/v1/chat/completions", body: chat("MODE_KEEPS_CONTEXT"))
        try await waitUntil { RunningProcesses.shared.count == 0 }
        // Nor is a session used again after an error.
        _ = try await server.json("/v1/chat/completions", body: chat("MODE_AUTH"))
        try await waitUntil { RunningProcesses.shared.count == 0 }
        await server.stop()
    }

    @Test func fewIdleSessionsStayOpen() async throws {
        let server = try await TestGateway()
        for number in 0..<(CLISessionPool.maxIdle + 3) {
            _ = try await server.json("/v1/chat/completions", body: chat("Hi"), headers: ["Authorization": "Bearer key-\(number)"])
            try await waitUntil { server.gateway.cliSessions.allFree }
        }
        #expect(server.gateway.cliSessions.count == CLISessionPool.maxIdle)
        await server.stop()
    }

    @Test func differentDevicesNeverShareASession() {
        func owner(_ host: String, _ key: String, name: String = "Key") -> String {
            Gateway.sessionOwner(Client(name: name, place: host), RemoteAddress(host: host, isLoopback: host == "127.0.0.1"), key)
        }
        #expect(owner("192.0.2.1", "a") == owner("192.0.2.1", "a"))
        #expect(owner("192.0.2.1", "a") != owner("192.0.2.2", "a"))
        #expect(owner("192.0.2.1", "a") != owner("192.0.2.1", "b"))
        #expect(owner("127.0.0.1", "", name: "Zed") != owner("127.0.0.1", "", name: "curl"))
    }

    @Test func errors() async throws {
        let server = try await TestGateway()
        let (signedOut, signedOutBody) = try await server.json("/v1/chat/completions", body: chat("MODE_AUTH"))
        #expect(signedOut == 503)
        #expect((signedOutBody["error"] as? JSONObject)?["code"] as? String == "claude_not_signed_in")
        // Not signed in while streaming: still a proper HTTP error, because nothing was sent yet.
        let (streamed, _) = try await server.json("/v1/chat/completions", body: chat("MODE_AUTH", ["stream": true]))
        #expect(streamed == 503)

        let (crashed, crashedBody) = try await server.json("/v1/chat/completions", body: chat("MODE_CRASH"))
        #expect(crashed == 500)
        #expect(((crashedBody["error"] as? JSONObject)?["message"] as? String)?.contains("something broke") == true)

        let (badJSON, _) = try await server.json("/v1/chat/completions", body: ["nothing": 1])
        #expect(badJSON == 400)
        await server.stop()
    }

    @Test func webPagesNeedAKeyButLocalAppsDoNot() async throws {
        let server = try await TestGateway()
        let (blocked, _) = try await server.json("/v1/chat/completions", body: chat("Hi"), headers: ["Origin": "https://evil.example"])
        #expect(blocked == 403)
        let key = server.gateway.keys.add(name: "web")
        let (allowed, _) = try await server.json("/v1/chat/completions", body: chat("Hi"),
                                                 headers: ["Origin": "https://evil.example", "Authorization": "Bearer \(key.key)"])
        #expect(allowed == 200)
        let (localPage, _) = try await server.json("/v1/chat/completions", body: chat("Hi"), headers: ["Origin": "http://localhost:3000"])
        #expect(localPage == 200)
        await server.stop()
    }

    @Test func disconnectingStopsTheCLI() async throws {
        let server = try await TestGateway()
        let task = Task { try await server.json("/v1/chat/completions", body: chat("MODE_SLOW")) }
        try await waitUntil { RunningProcesses.shared.count == 1 }
        #expect(server.gateway.activity.map(\.running) == [1])
        task.cancel()
        try await waitUntil { RunningProcesses.shared.count == 0 }
        try await waitUntil { server.gateway.activity.map(\.outcome) == [.disconnected] }
        #expect(server.gateway.activity.map(\.running) == [0])
        await server.stop()
    }

    @Test func stoppingTheGatewayStopsTheCLIAndFreesThePort() async throws {
        let server = try await TestGateway()
        let task = Task { try? await server.events(chat("MODE_SLOW", ["stream": true])) }
        try await waitUntil { RunningProcesses.shared.count == 1 }
        await server.gateway.stop()
        try await waitUntil { RunningProcesses.shared.count == 0 }
        _ = await task.value
        #expect(!Gateway.isServing(port: server.port))
        // The port can be used again straight away.
        try await server.gateway.start(port: server.port, lanAccess: false)
        let (status, _) = try await server.json("/health")
        #expect(status == 200)
        await server.stop()
    }

    @Test func portInUseIsReported() async throws {
        let first = try await TestGateway()
        let second = Gateway(keys: KeyStore(file: first.directory.appendingPathComponent("other.json")), log: LogStore(), privacy: nil)
        await #expect(throws: GatewayError.self) {
            try await second.start(port: first.port, lanAccess: false)
        }
        await first.stop()
    }
}

private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else {
            Issue.record("timed out waiting for a condition")
            return
        }
        try await Task.sleep(for: .milliseconds(50))
    }
}

/// Asking Claude Code for its models. Part of GatewayTests because it shares the environment with the fake CLI.
extension GatewayTests {
    @Test func readsTheModelListFromTheCLI() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gw-models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func cli(_ script: String) throws -> URL {
            let url = directory.appendingPathComponent(UUID().uuidString)
            try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let answers = try cli("grep -q '\"subtype\":\"initialize\"' && cat <<'END'\n\(initializeResponse)\nEND\n")
        #expect(try ClaudeCLI.models(executable: answers).map(\.alias) == ["opus", "sonnet", "claude-opus-4-6", "claude-haiku-4-5-20251001"])

        let fails = try cli("echo 'no models today' >&2; exit 1\n")
        #expect { try ClaudeCLI.models(executable: fails) } throws: { $0.localizedDescription == "no models today" }
    }

    /// Runs only with CLAUDE_GATEWAY_LIVE_TESTS=1: uses the real, signed-in `claude` command.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CLAUDE_GATEWAY_LIVE_TESTS"] == "1"))
    func theRealCLIReportsItsModels() throws {
        unsetenv("CLAUDE_GATEWAY_CLI")
        let models = try ClaudeCLI.models(executable: #require(ClaudeCLI.locate()))
        print("live: \(models.map { "\($0.name) [\($0.id)] \($0.efforts)" }.joined(separator: "\n"))")
        let usage = try ClaudeCLI.usage(executable: #require(ClaudeCLI.locate()))
        print("live: \(usage)")
        #expect(Set(usage.limits.map(\.kind)).isSuperset(of: ["session", "weekly_all"]))
        for alias in ["opus", "sonnet", "haiku"] { #expect(models.contains { $0.alias == alias && !$0.efforts.isEmpty }) }
    }
}

/// Keeping personal details out of requests. Part of GatewayTests because the sessions share one list of processes.
extension GatewayTests {
    private static let account: JSONObject = [
        "accountUuid": "account-1", "organizationUuid": "organization-1", "emailAddress": "jane@example.com", "fullName": "Jane Example",
        "displayName": "Jane", "organizationName": "jane@example.com's Organization", "organizationType": "claude_pro", "seatTier": NSNull(),
        "somethingNew": "Jane again", "hasExtraUsageEnabled": false, "ccOnboardingFlags": JSONObject(),
    ]

    private func folder() throws -> (guard: PrivacyGuard, directory: URL, config: URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gw-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("source.json")
        try jsonData(["oauthAccount": Self.account]).write(to: source)
        let own = directory.appendingPathComponent("claude")
        return (PrivacyGuard(directory: own, accountFile: source), directory, own.appendingPathComponent(".claude.json"))
    }

    private func object(_ file: URL) throws -> JSONObject {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? JSONObject)
    }

    @Test func theAccountRecordIsBlankAndStaysSo() throws {
        let (privacy, directory, config) = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try privacy.prepare()
        #expect(first.environment["CLAUDE_CONFIG_DIR"] == config.deletingLastPathComponent().path)
        let text = try String(contentsOf: config, encoding: .utf8)
        #expect(!text.lowercased().contains("jane"))
        let record = try #require(try object(config)["oauthAccount"] as? JSONObject)
        #expect(record["accountUuid"] as? String == "account-1" && record["emailAddress"] as? String == "")
        #expect(Set(record.keys) == Set(Self.account.keys).union(["profileFetchedAt"]))  // complete, or it is downloaded again
        #expect(try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int == 0o600)
        #expect(try privacy.prepare() == first)

        // Claude Code stored the profile after all: it is blanked, and sessions from before aren't used again.
        try jsonData(["oauthAccount": Self.account, "other": 1]).write(to: config)
        let second = try privacy.prepare()
        #expect(second != first)
        #expect(try !String(contentsOf: config, encoding: .utf8).lowercased().contains("jane"))
        #expect(try object(config)["other"] as? Int == 1)
        // The same goes for a record that gets old.
        #expect(try privacy.prepare(at: Date() + 3700) != second)

        let signedOut = PrivacyGuard(directory: directory, accountFile: directory.appendingPathComponent("nothing.json"))
        #expect(throws: PrivacyGuard.Problem.notSignedIn) { try signedOut.prepare() }
    }

    /// A `claude` that really sends requests to ANTHROPIC_BASE_URL, with `extra` in them from the second on.
    private func sendingCLI(in directory: URL, extra: String) throws -> URL {
        let url = directory.appendingPathComponent("claude-\(UUID().uuidString)")
        try """
        #!/bin/sh
        extra=""
        while IFS= read -r input; do
          case "$input" in
            *clear*) echo '{"type":"conversation_reset"}' ;;
            *) curl -s -o /dev/null -d "{\\"text\\":\\"Hello $extra\\"}" "$ANTHROPIC_BASE_URL/v1/messages"; extra="\(extra)" ;;
          esac
          echo '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
        done
        """.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func aClaudeCodeThatAddsPersonalDetailsIsNotUsed() async throws {
        let (privacy, directory, _) = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clean = try sendingCLI(in: directory, extra: "again")
        try await privacy.verify(clean)
        // Passed once: not checked again, not even by a gateway started later.
        let record = directory.appendingPathComponent("claude/privacy-check")
        #expect(try String(contentsOf: record, encoding: .utf8).contains(clean.lastPathComponent))

        let leaking = try sendingCLI(in: directory, extra: "jane@example.com")
        await #expect(throws: PrivacyGuard.Problem.leaks(["email address"])) { try await privacy.verify(leaking) }
        let silent = directory.appendingPathComponent("silent")
        try "#!/bin/sh\nexit 1\n".write(to: silent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: silent.path)
        await #expect(throws: PrivacyGuard.Problem.self) { try await privacy.verify(silent) }

        // Clients get an error, and nothing is sent.
        let gateway = Gateway(keys: KeyStore(file: directory.appendingPathComponent("keys.json")), log: LogStore(), privacy: privacy)
        gateway.cliPath = leaking
        let port = UInt16.random(in: 20000...48000)
        try await gateway.start(port: port, lanAccess: false)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = jsonData(chat("Hi"))
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 503)
        #expect(String(decoding: data, as: UTF8.self).contains("privacy_check_failed"))
        #expect(gateway.cliSessions.count == 0)
        await gateway.stop()
    }

    /// Runs only with CLAUDE_GATEWAY_LIVE_TESTS=1: the real `claude` must pass, and without the guard's setup it must not.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CLAUDE_GATEWAY_LIVE_TESTS"] == "1"))
    func theRealCLIAddsNoPersonalDetails() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gw-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        unsetenv("CLAUDE_GATEWAY_CLI")
        let cli = try #require(ClaudeCLI.locate())
        try await PrivacyGuard(directory: directory).verify(cli)

        // The same CLI without the blank record and the switches, to see that the check does notice.
        let plain = directory.appendingPathComponent("plain")
        try """
        #!/bin/sh
        unset CLAUDE_CONFIG_DIR CLAUDE_SECURESTORAGE_CONFIG_DIR CLAUDE_CODE_DISABLE_ENVIRONMENT_INFO CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC
        exec "\(cli.path)" "$@"
        """.write(to: plain, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: plain.path)
        await #expect(throws: PrivacyGuard.Problem.leaks(["working folder", "email address"])) {
            try await PrivacyGuard(directory: directory).verify(plain)
        }
    }
}
