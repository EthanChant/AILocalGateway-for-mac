import Foundation
import Network

/// Who sent a request. Requests over the loopback interface come from this Mac and need no API key.
public struct RemoteAddress: Sendable, CustomStringConvertible {
    public let host: String
    public let isLoopback: Bool
    public let port: UInt16?

    public init(host: String, isLoopback: Bool, port: UInt16? = nil) {
        self.host = host
        self.port = port
        self.isLoopback = isLoopback
    }

    init(endpoint: NWEndpoint?) {
        guard case let .hostPort(host, port)? = endpoint else {
            self.init(host: "unknown", isLoopback: false)
            return
        }
        switch host {
        case .ipv4(let address):
            self.init(host: "\(address)", isLoopback: address.isLoopback, port: port.rawValue)
        case .ipv6(let address):
            let mapped = address.asIPv4
            self.init(host: "\(address)", isLoopback: address.isLoopback || (mapped?.isLoopback ?? false), port: port.rawValue)
        default:
            self.init(host: "\(host)", isLoopback: false, port: port.rawValue)
        }
    }

    public var description: String { host }
}

public struct HTTPRequest: Sendable {
    public var method: String
    /// Path without the query string.
    public var path: String
    public var version: String
    /// Header names are lowercased.
    public var headers: [String: String]
    public var body: Data
    public var remote: RemoteAddress

    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    var keepAlive: Bool {
        let connection = headers["connection"]?.lowercased() ?? ""
        return version == "HTTP/1.0" ? connection.contains("keep-alive") : !connection.contains("close")
    }
}

enum HTTPParse {
    /// More bytes are needed. `wantsContinue` is true when the head is complete and asks for "100 Continue".
    case incomplete(wantsContinue: Bool)
    case request(HTTPRequest, consumed: Int)
    case invalid(status: Int, message: String)
}

/// A small HTTP/1.1 request parser: request line, headers, and a Content-Length or chunked body.
enum HTTPParser {
    static let maxHeadBytes = 64 * 1024
    static let maxBodyBytes = 64 * 1024 * 1024  // room for base64 images
    private static let headEnd = Data("\r\n\r\n".utf8)
    private static let lineEnd = Data("\r\n".utf8)

    static func parse(_ input: Data, remote: RemoteAddress) -> HTTPParse {
        let buffer = input.startIndex == 0 ? input : Data(input)
        guard let headRange = buffer.range(of: headEnd) else {
            return buffer.count > maxHeadBytes
                ? .invalid(status: 431, message: "Request header too large")
                : .incomplete(wantsContinue: false)
        }
        guard headRange.lowerBound <= maxHeadBytes else {
            return .invalid(status: 431, message: "Request header too large")
        }
        var lines = String(decoding: buffer[..<headRange.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else {
            return .invalid(status: 400, message: "Malformed request line")
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        let target = requestLine[1]
        let path = target.firstIndex(of: "?").map { String(target[..<$0]) } ?? String(target)
        let wantsContinue = headers["expect"]?.lowercased().contains("100-continue") == true

        let bodyStart = headRange.upperBound
        var body = Data()
        var consumed = bodyStart
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            switch decodeChunked(buffer, from: bodyStart) {
            case .incomplete: return .incomplete(wantsContinue: wantsContinue)
            case .invalid(let status, let message): return .invalid(status: status, message: message)
            case .done(let data, let end):
                body = data
                consumed = end
            }
        } else if let lengthText = headers["content-length"] {
            guard let length = Int(lengthText), length >= 0 else {
                return .invalid(status: 400, message: "Invalid Content-Length")
            }
            guard length <= maxBodyBytes else {
                return .invalid(status: 413, message: "Request body too large")
            }
            guard buffer.count - bodyStart >= length else { return .incomplete(wantsContinue: wantsContinue) }
            body = buffer.subdata(in: bodyStart..<bodyStart + length)
            consumed = bodyStart + length
        }
        let request = HTTPRequest(
            method: requestLine[0].uppercased(), path: path, version: String(requestLine[2]),
            headers: headers, body: body, remote: remote
        )
        return .request(request, consumed: consumed)
    }

    private enum Chunked {
        case incomplete
        case invalid(status: Int, message: String)
        case done(Data, end: Int)
    }

    private static func decodeChunked(_ buffer: Data, from start: Int) -> Chunked {
        var position = start
        var body = Data()
        while true {
            guard let sizeLine = buffer.range(of: lineEnd, in: position..<buffer.count) else {
                return buffer.count - position > 1024 ? .invalid(status: 400, message: "Malformed chunk") : .incomplete
            }
            let sizeText = String(decoding: buffer[position..<sizeLine.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard let size = Int(sizeText, radix: 16), size >= 0 else {
                return .invalid(status: 400, message: "Malformed chunk size")
            }
            position = sizeLine.upperBound
            if size == 0 {
                // Optional trailers, then an empty line.
                while true {
                    guard let line = buffer.range(of: lineEnd, in: position..<buffer.count) else { return .incomplete }
                    let isEmpty = line.lowerBound == position
                    position = line.upperBound
                    if isEmpty { return .done(body, end: position) }
                }
            }
            guard body.count + size <= maxBodyBytes else {
                return .invalid(status: 413, message: "Request body too large")
            }
            guard buffer.count - position >= size + 2 else { return .incomplete }
            body.append(buffer[position..<position + size])
            position += size + 2
        }
    }
}

func httpStatusText(_ status: Int) -> String {
    switch status {
    case 100: return "Continue"
    case 200: return "OK"
    case 204: return "No Content"
    case 400: return "Bad Request"
    case 401: return "Unauthorized"
    case 403: return "Forbidden"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 413: return "Payload Too Large"
    case 429: return "Too Many Requests"
    case 431: return "Request Header Fields Too Large"
    case 500: return "Internal Server Error"
    case 503: return "Service Unavailable"
    case 504: return "Gateway Timeout"
    default: return "Status"
    }
}

/// Writes one response on a connection: either a complete body, or a stream of chunks (used for SSE).
public final class ResponseWriter: @unchecked Sendable {
    private enum State { case idle, streaming, done }

    private let connection: NWConnection
    private let chunked: Bool
    private let lock = NSLock()
    private var state = State.idle
    private var keepAliveValue: Bool

    init(connection: NWConnection, request: HTTPRequest) {
        self.connection = connection
        self.chunked = request.version != "HTTP/1.0"
        self.keepAliveValue = request.keepAlive
    }

    var keepAlive: Bool { lock.withLock { keepAliveValue } }
    /// True once a response has been started.
    public var hasResponded: Bool { lock.withLock { state != .idle } }

    /// Send a complete response.
    public func respond(status: Int, contentType: String = "application/json", body: Data) async {
        let head: Data? = lock.withLock {
            guard state == .idle else { return nil }
            state = .done
            if status >= 400 && status != 404 && status != 401 { keepAliveValue = false }
            return Data("""
                HTTP/1.1 \(status) \(httpStatusText(status))\r
                Content-Type: \(contentType)\r
                Content-Length: \(body.count)\r
                Connection: \(keepAliveValue ? "keep-alive" : "close")\r
                \r\n
                """.utf8)
        }
        guard let head else { return }
        try? await send(head + body)
    }

    /// Start a streamed response. Follow with `write` calls and one `end`.
    public func beginStream(contentType: String = "text/event-stream") async throws {
        let head: Data? = lock.withLock {
            guard state == .idle else { return nil }
            state = .streaming
            if !chunked { keepAliveValue = false }
            return Data("""
                HTTP/1.1 200 OK\r
                Content-Type: \(contentType)\r
                Cache-Control: no-cache\r
                X-Accel-Buffering: no\r
                \(chunked ? "Transfer-Encoding: chunked" : "Connection: close")\r
                \r\n
                """.utf8)
        }
        guard let head else { return }
        try await send(head)
    }

    /// Send one piece of a streamed response. Does nothing once the stream has ended.
    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // The lock keeps frames whole and in order when the keep-alive ping and the reply write at once.
            lock.lock()
            guard state == .streaming else {
                lock.unlock()
                continuation.resume()
                return
            }
            var frame = Data()
            if chunked {
                frame.append(Data("\(String(data.count, radix: 16))\r\n".utf8))
                frame.append(data)
                frame.append(Data("\r\n".utf8))
            } else {
                frame = data
            }
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
            lock.unlock()
        }
    }

    public func end() async {
        let terminator: Data? = lock.withLock {
            guard state == .streaming else { return nil }
            state = .done
            return chunked ? Data("0\r\n\r\n".utf8) : Data()
        }
        if let terminator, !terminator.isEmpty { try? await send(terminator) }
    }

    private func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}
