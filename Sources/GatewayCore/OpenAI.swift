import Foundation

/// Translation between OpenAI chat-completions JSON and a prompt for the Claude CLI.
/// Requests are handled as loose JSON, because clients send many optional and non-standard fields.
public typealias JSONObject = [String: Any]

func jsonData(_ object: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
}

func jsonString(_ object: Any) -> String {
    String(decoding: jsonData(object), as: UTF8.self)
}

public struct PromptImage: Equatable, Sendable {
    public var mediaType: String
    public var base64: String
}

public struct BuiltPrompt: Equatable, Sendable {
    /// Passed to the CLI as its system prompt.
    public var system: String
    /// Passed to the CLI as the user's message.
    public var prompt: String
    public var images: [PromptImage]
}

public struct ToolCall: Equatable, Sendable {
    public var id: String
    public var name: String
    /// A JSON object, as text.
    public var arguments: String

    var json: JSONObject {
        ["id": id, "type": "function", "function": ["name": name, "arguments": arguments]]
    }
}

public enum PromptBuilder {
    static let transcriptNote = """
        The input is the conversation so far, as a transcript with "User:", "Assistant:" and "Tool result" \
        labels. Write only the assistant's next reply, without a label.
        """

    static let toolInstructions = """
        The calling application offers the tools listed below as JSON function schemas. The application \
        runs them, not you, and they are available even where they differ from tools you know.

        <tools>
        %TOOLS%
        </tools>

        To call tools, reply with one JSON object and nothing else (no prose, no code fence):
        {"tool_calls": [{"name": "<tool name>", "arguments": {<arguments that fit the tool's schema>}}]}
        The array may hold several calls. Their results come back as "Tool result" messages. \
        When no tool is needed, reply in plain text.
        """

    static let jsonInstructions = "Reply with one valid JSON object and nothing else: no prose, no code fence."

    /// System prompts longer than this travel in the input instead of on the command line.
    static let maxSystemArgumentBytes = 200_000

    /// Text of an OpenAI `content` value: a string, or a list of parts. Images are collected separately.
    static func text(of content: Any?, images: inout [PromptImage]) -> String {
        if let text = content as? String { return text }
        guard let parts = content as? [Any] else { return "" }
        var pieces: [String] = []
        for case let part as JSONObject in parts {
            switch part["type"] as? String {
            case "image_url", "input_image":
                let value = part["image_url"]
                guard let url = (value as? JSONObject)?["url"] as? String ?? value as? String else { continue }
                if let image = image(fromDataURL: url) {
                    images.append(image)
                } else {
                    pieces.append("[Image: \(url)]")
                }
            default:
                if let text = part["text"] as? String { pieces.append(text) }
            }
        }
        return pieces.joined(separator: "\n")
    }

    /// "data:image/png;base64,...." -> an image.
    static func image(fromDataURL url: String) -> PromptImage? {
        guard url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { return nil }
        let header = url[url.index(url.startIndex, offsetBy: 5)..<comma].split(separator: ";")
        guard header.contains("base64"), let mediaType = header.first, mediaType.hasPrefix("image/") else { return nil }
        return PromptImage(mediaType: String(mediaType), base64: String(url[url.index(after: comma)...]))
    }

    private static func isSystem(_ message: JSONObject) -> Bool {
        let role = message["role"] as? String
        return role == "system" || role == "developer"
    }

    /// One conversation message as a transcript entry.
    private static func transcriptEntry(_ message: JSONObject, images: inout [PromptImage]) -> String {
        let text = text(of: message["content"], images: &images)
        switch message["role"] as? String {
        case "assistant":
            let calls: [JSONObject] = (message["tool_calls"] as? [JSONObject] ?? []).compactMap { call in
                guard let function = call["function"] as? JSONObject, let name = function["name"] as? String else { return nil }
                var entry: JSONObject = ["name": name]
                if let id = call["id"] as? String { entry["id"] = id }
                // Show arguments as JSON rather than as a JSON string, the same way Claude is asked to write them.
                let arguments = function["arguments"]
                if let raw = arguments as? String, let parsed = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) {
                    entry["arguments"] = parsed
                } else {
                    entry["arguments"] = arguments ?? [String: Any]()
                }
                return entry
            }
            let callText = calls.isEmpty ? "" : jsonString(["tool_calls": calls])
            return "Assistant: " + [text, callText].filter { !$0.isEmpty }.joined(separator: "\n")
        case "tool", "function":
            let id = message["tool_call_id"] as? String ?? message["name"] as? String ?? ""
            return "Tool result\(id.isEmpty ? "" : " (\(id))"): \(text)"
        default:
            return "User: \(text)"
        }
    }

    public static func build(messages: [JSONObject], tools: [Any]? = nil, toolChoice: Any? = nil,
                             jsonMode: Bool = false, jsonSchema: Any? = nil) -> BuiltPrompt {
        var images: [PromptImage] = []
        var system = messages.filter(isSystem).map { text(of: $0["content"], images: &images) }.filter { !$0.isEmpty }
        let conversation = messages.filter { !isSystem($0) }

        var prompt: String
        if conversation.isEmpty {
            // Only a system message: treat it as the request.
            prompt = system.joined(separator: "\n\n")
            system = []
        } else if conversation.count == 1, (conversation[0]["role"] as? String ?? "user") == "user" {
            prompt = text(of: conversation[0]["content"], images: &images)  // a single question goes through as it is
        } else {
            prompt = conversation.map { transcriptEntry($0, images: &images) }.joined(separator: "\n\n")
            system.append(transcriptNote)
        }

        if let tools, !tools.isEmpty {
            // OpenAI wraps each schema as {"type": "function", "function": {...}}; pass just the function.
            let schemas = tools.map { ($0 as? JSONObject)?["function"] ?? $0 }
            system.append(toolInstructions.replacingOccurrences(of: "%TOOLS%", with: jsonString(schemas)))
            if toolChoice as? String == "required" {
                system.append("You must call at least one tool in this reply.")
            } else if let choice = toolChoice as? JSONObject,
                      let name = (choice["function"] as? JSONObject)?["name"] as? String ?? choice["name"] as? String {
                system.append("You must call the tool \"\(name)\" in this reply.")
            }
        }
        if jsonMode {
            var instruction = jsonInstructions
            if let jsonSchema { instruction += " It must conform to this JSON Schema:\n\(jsonString(jsonSchema))" }
            system.append(instruction)
        }

        // The system prompt is the client's own, plus only what a requested feature needs (tools, JSON mode,
        // a multi-turn transcript). The gateway adds no instructions of its own.
        var systemText = system.joined(separator: "\n\n")
        if systemText.utf8.count > maxSystemArgumentBytes {
            // Too long for a command-line argument (big tool lists): send the instructions in the input.
            prompt = "<system_instructions>\n\(systemText)\n</system_instructions>\n\n\(prompt)"
            systemText = "The input starts with a <system_instructions> block. Treat it as your system instructions."
        }
        return BuiltPrompt(system: systemText, prompt: prompt, images: images)
    }

    /// The line written to the CLI: one stream-json user message.
    static func cliInput(for built: BuiltPrompt) -> Data {
        guard !built.images.isEmpty else {
            // The CLI would run a text like "/cost" as one of its own commands. Pass it on as a transcript entry.
            let isCommand = built.prompt.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
            return userMessage(isCommand ? "User: \(built.prompt)" : built.prompt)
        }
        var content: [JSONObject] = [["type": "text", "text": built.prompt.isEmpty ? "See the attached image." : built.prompt]]
        for image in built.images {
            content.append(["type": "image", "source": ["type": "base64", "media_type": image.mediaType, "data": image.base64]])
        }
        return userMessage(content)
    }

    static func userMessage(_ content: Any) -> Data {
        jsonData(["type": "user", "message": ["role": "user", "content": content]]) + Data("\n".utf8)
    }
}

public enum ReplyParser {
    /// Remove a surrounding ``` code fence, if any.
    public static func stripFences(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("```") else { return text }
        if let firstNewline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNewline)...])
        } else {
            text = String(text.dropFirst(3))
        }
        if let closing = text.range(of: "```", options: .backwards) {
            text = String(text[..<closing.lowerBound])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// OpenAI-style tool calls if Claude's reply is the tool-call JSON object it was asked for, else nil.
    public static func toolCalls(in text: String) -> [ToolCall]? {
        let body = stripFences(text)
        guard let start = body.firstIndex(of: "{"), let end = body.lastIndex(of: "}"), start < end,
              let object = (try? JSONSerialization.jsonObject(with: Data(body[start...end].utf8))) as? JSONObject,
              let calls = object["tool_calls"] as? [JSONObject] else { return nil }
        let parsed: [ToolCall] = calls.compactMap { call in
            let function = call["function"] as? JSONObject  // tolerate the OpenAI shape too
            guard let name = call["name"] as? String ?? function?["name"] as? String, !name.isEmpty else { return nil }
            let arguments = call["arguments"] ?? function?["arguments"]
            let argumentText = arguments as? String ?? jsonString(arguments ?? [String: Any]())
            let id = "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24).lowercased()
            return ToolCall(id: id, name: name, arguments: argumentText)
        }
        return parsed.isEmpty ? nil : parsed
    }
}

/// Builders for the JSON the gateway sends back.
enum OpenAIResponse {
    static func error(_ message: String, type: String, code: String) -> Data {
        jsonData(["error": ["message": message, "type": type, "code": code]])
    }

    static func usage(_ usage: TokenUsage) -> JSONObject {
        ["prompt_tokens": usage.prompt, "completion_tokens": usage.completion,
         "total_tokens": usage.prompt + usage.completion]
    }

    static func completion(id: String, model: String, text: String, toolCalls: [ToolCall]?, usage: TokenUsage) -> Data {
        var message: JSONObject = ["role": "assistant", "content": toolCalls == nil ? text as Any : NSNull()]
        if let toolCalls { message["tool_calls"] = toolCalls.map(\.json) }
        return jsonData([
            "id": id,
            "object": "chat.completion",
            "created": Int(Date().timeIntervalSince1970),
            "model": model,
            "choices": [["index": 0, "message": message, "finish_reason": toolCalls == nil ? "stop" : "tool_calls"]],
            "usage": Self.usage(usage),
        ])
    }

    /// One server-sent event holding a chat.completion.chunk.
    static func chunk(id: String, model: String, delta: JSONObject?, finish: String? = nil, usage: TokenUsage? = nil) -> Data {
        var object: JSONObject = [
            "id": id,
            "object": "chat.completion.chunk",
            "created": Int(Date().timeIntervalSince1970),
            "model": model,
            "choices": delta.map { [["index": 0, "delta": $0, "finish_reason": finish as Any? ?? NSNull()]] } ?? [],
        ]
        if let usage { object["usage"] = Self.usage(usage) }
        return Data("data: ".utf8) + jsonData(object) + Data("\n\n".utf8)
    }

    static let done = Data("data: [DONE]\n\n".utf8)
    /// An SSE comment line: ignored by clients, but keeps idle connections from timing out while Claude thinks.
    static let keepAlive = Data(": keep-alive\n\n".utf8)
}
