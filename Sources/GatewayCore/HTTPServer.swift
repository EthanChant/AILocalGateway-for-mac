import Foundation
import Network

public enum HTTPServerError: LocalizedError {
    case invalidPort
    case stopped

    public var errorDescription: String? {
        switch self {
        case .invalidPort: return "Invalid port"
        case .stopped: return "The server was stopped while starting"
        }
    }
}

/// A minimal HTTP/1.1 server on Network.framework. One serial queue owns all connection state;
/// request handlers run as Swift tasks and are cancelled when their client disconnects.
public final class HTTPServer: @unchecked Sendable {
    public typealias Handler = @Sendable (HTTPRequest, ResponseWriter) async -> Void

    private let queue = DispatchQueue(label: "claude-gateway.http")
    private let handler: Handler
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    /// Called if the listener fails after it started.
    public var onFailure: (@Sendable (Error) -> Void)?

    public init(handler: @escaping Handler) {
        self.handler = handler
    }

    /// Start listening. Returns once the port is bound, or throws if it can't be.
    public func start(port: UInt16, loopbackOnly: Bool) async throws {
        guard port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else { throw HTTPServerError.invalidPort }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if loopbackOnly { parameters.requiredInterfaceType = .loopback }
        let listener = try NWListener(using: parameters, on: nwPort)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let start = StartState()  // only touched on `queue`
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if !start.done {
                        start.done = true
                        continuation.resume()
                    }
                case .failed(let error), .waiting(let error):
                    listener.cancel()
                    if self?.listener === listener { self?.listener = nil }
                    if start.done {
                        self?.onFailure?(error)
                    } else {
                        start.done = true
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    if !start.done {
                        start.done = true
                        continuation.resume(throwing: HTTPServerError.stopped)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            queue.async {
                self.listener = listener
                listener.start(queue: self.queue)
            }
        }
    }

    /// Stop listening and drop every open connection (which cancels their handlers).
    public func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                for connection in Array(self.connections.values) { connection.close() }
                self.connections.removeAll()
                guard let listener = self.listener else {
                    continuation.resume()
                    return
                }
                self.listener = nil
                listener.stateUpdateHandler = { state in
                    if case .cancelled = state { continuation.resume() }
                }
                listener.cancel()
            }
        }
    }

    private func accept(_ nwConnection: NWConnection) {
        let connection = HTTPConnection(connection: nwConnection, queue: queue, handler: handler) { [weak self] closed in
            self?.connections[ObjectIdentifier(closed)] = nil
        }
        connections[ObjectIdentifier(connection)] = connection
        connection.start()
    }
}

/// Whether `start` has already returned or thrown.
private final class StartState: @unchecked Sendable {
    var done = false
}

/// One client connection. All methods run on the server's queue.
final class HTTPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let handler: HTTPServer.Handler
    private let onClose: (HTTPConnection) -> Void
    private var buffer = Data()
    private var remote = RemoteAddress(host: "unknown", isLoopback: false)
    private var busy = false  // a request is being handled
    private var closed = false
    private var sentContinue = false
    private var task: Task<Void, Never>?

    init(connection: NWConnection, queue: DispatchQueue, handler: @escaping HTTPServer.Handler,
         onClose: @escaping (HTTPConnection) -> Void) {
        self.connection = connection
        self.queue = queue
        self.handler = handler
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.remote = RemoteAddress(endpoint: self.connection.currentPath?.remoteEndpoint ?? self.connection.endpoint)
                self.receive()
            case .failed, .cancelled:
                self.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func close() {
        guard !closed else { return }
        closed = true
        task?.cancel()  // the client is gone: stop the Claude CLI working for it
        task = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose(self)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if error != nil || isComplete {
                self.close()
                return
            }
            if self.buffer.count > HTTPParser.maxBodyBytes + 2 * HTTPParser.maxHeadBytes {
                self.close()
                return
            }
            self.processBuffer()
            self.receive()  // keep reading while a request runs, so a disconnect is noticed at once
        }
    }

    private func processBuffer() {
        guard !busy, !closed, !buffer.isEmpty else { return }
        switch HTTPParser.parse(buffer, remote: remote) {
        case .incomplete(let wantsContinue):
            if wantsContinue && !sentContinue {
                sentContinue = true
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            }
        case .invalid(let status, let message):
            busy = true
            let body = Data(message.utf8)
            let head = "HTTP/1.1 \(status) \(httpStatusText(status))\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { [weak self] _ in
                self?.close()
            })
        case .request(let request, let consumed):
            buffer = Data(buffer.dropFirst(consumed))
            busy = true
            sentContinue = false
            let writer = ResponseWriter(connection: connection, request: request)
            let handler = self.handler
            task = Task { [weak self] in
                await handler(request, writer)
                if !writer.hasResponded {
                    await writer.respond(status: 500, contentType: "text/plain", body: Data("No response".utf8))
                }
                await writer.end()
                let keepAlive = writer.keepAlive
                guard let self else { return }
                self.queue.async { self.requestDone(keepAlive: keepAlive) }
            }
        }
    }

    private func requestDone(keepAlive: Bool) {
        guard !closed else { return }
        busy = false
        task = nil
        if keepAlive {
            processBuffer()  // a pipelined request may already be waiting
        } else {
            // Close after everything queued has been sent.
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.close()
            })
        }
    }
}
