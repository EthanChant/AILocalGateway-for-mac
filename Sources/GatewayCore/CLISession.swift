import Foundation

/// One running `claude` process that answers requests one after another.
///
/// Starting the CLI takes about half a second, so it stays open for a while after each reply. Clients send the
/// whole conversation with every request, so nothing may carry over: the conversation is cleared after each reply,
/// and the session takes another request only once the CLI has confirmed that. If it doesn't, the session closes.
final class CLISession: @unchecked Sendable {
    /// What a session can be used for. A request may only use one that was started in exactly the same way
    /// (the arguments include the model, the effort and the system prompt) and for the same client.
    struct Key: Hashable, Sendable {
        var client: String
        var executable: URL
        var arguments: [String]
        var setup = PrivacyGuard.Setup()
    }

    private enum Phase { case idle, answering, clearing, closed }

    /// How long the CLI may take to end its turn and clear the conversation. Normally some milliseconds.
    private static let clearTimeout: TimeInterval = 5

    let number: Int
    let key: Key
    private let idleTimeout: TimeInterval
    private let process = Process()
    private let input = Pipe()
    private let writes = DispatchQueue(label: "claude-session-input")
    /// Everything below is guarded by this.
    private let lock = NSLock()
    private var phase = Phase.idle
    private var state = StreamState()
    private var reader: AsyncThrowingStream<CLIEvent, Error>.Continuation?
    private var replied = false
    private var requests = 0
    private var idleSince = Date()
    private var timer: DispatchWorkItem?
    private var timerID = 0

    init(number: Int, key: Key, idleTimeout: TimeInterval) {
        self.number = number
        self.key = key
        self.idleTimeout = idleTimeout
    }

    var isClosed: Bool { lock.withLock { phase == .closed } }
    /// When it last became free, or nil if it is busy or closed.
    var freeSince: Date? { lock.withLock { phase == .idle ? idleSince : nil } }

    /// The client has its reply, and the session is only clearing the conversation.
    var isAlmostFree: Bool { lock.withLock { phase == .clearing || phase == .answering && replied } }

    /// Reserve the session for a request. Returns the request's number in it, or nil if it isn't free.
    func claim() -> Int? {
        lock.withLock {
            guard phase == .idle else { return nil }
            phase = .answering
            state = StreamState()
            replied = false
            requests += 1
            setTimer(ClaudeCLI.timeout)
            return requests
        }
    }

    func launch() throws {
        let output = Pipe(), errors = Pipe()
        process.executableURL = key.executable
        process.arguments = key.arguments
        process.environment = ClaudeCLI.environment().merging(key.setup.environment) { _, new in new }
        process.currentDirectoryURL = ClaudeCLI.workingDirectory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // Writing to a CLI that has just ended must fail, not kill the app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let finished = DispatchGroup()  // stdout closed, stderr closed, process exited
        for _ in 0..<3 { finished.enter() }
        let lines = LineBuffer()
        output.fileHandleForReading.readabilityHandler = { [self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                finished.leave()
                return
            }
            for line in lines.lines(adding: data) { receive(line) }
        }
        errors.fileHandleForReading.readabilityHandler = { [self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                finished.leave()
                return
            }
            lock.withLock { state }.addErrorOutput(data)
        }
        process.terminationHandler = { process in
            RunningProcesses.shared.remove(process)
            finished.leave()
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            for _ in 0..<3 { finished.leave() }
            close()
            throw CLIError.launchFailed(error.localizedDescription)
        }
        RunningProcesses.shared.add(process)
        if !process.isRunning { RunningProcesses.shared.remove(process) }  // it may have exited already
        finished.notify(queue: .global()) { [self] in
            let detail = lock.withLock { state }.errorOutput
            close(CLIError.failed(detail.isEmpty ? "exit code \(process.terminationStatus)" : detail))
        }
    }

    /// Send a claimed request and yield the reply's events.
    /// Ending the stream early (or cancelling the task that reads it) closes the session, which stops the CLI.
    func ask(_ message: Data) -> AsyncThrowingStream<CLIEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] reason in
                if case .cancelled = reason { self?.close() }
            }
            let isOpen = lock.withLock {
                guard phase == .answering else { return false }
                reader = continuation
                return true
            }
            guard isOpen else {
                let detail = lock.withLock { state }.errorOutput
                continuation.finish(throwing: CLIError.failed(detail.isEmpty ? "it ended before the request" : detail))
                return
            }
            write(message)
        }
    }

    /// Stop the CLI. A request it is still answering ends with `error`.
    func close(_ error: CLIError? = nil) {
        let reader = lock.withLock { () -> AsyncThrowingStream<CLIEvent, Error>.Continuation? in
            phase = .closed
            timer?.cancel()
            timer = nil
            defer { self.reader = nil }
            return self.reader
        }
        reader?.finish(throwing: error)
        if process.isRunning { process.terminate() }
    }

    // MARK: The CLI's output

    private func receive(_ line: Data) {
        let (phase, state) = lock.withLock { (self.phase, self.state) }
        switch phase {
        case .answering:
            if let event = state.event(fromLine: line) {
                let reader = lock.withLock { self.reader }
                reader?.yield(event)
                if case .finished(let result) = event {
                    // The client has its reply; the rest is between the CLI and us.
                    lock.withLock {
                        self.reader = nil
                        replied = true
                        if self.phase == .answering { setTimer(Self.clearTimeout) }
                    }
                    reader?.finish()
                    // After an error (signed out, limit reached) start afresh next time.
                    if result.isError { return close() }
                }
            }
            if state.turnEnded { clear() }
        case .clearing:
            switch state.clearing(line) {
            case .cleared: becomeIdle()
            case .failed: close()
            case nil: break
            }
        case .idle, .closed:
            break
        }
    }

    private func clear() {
        let proceed = lock.withLock {
            guard phase == .answering else { return false }
            phase = .clearing
            setTimer(Self.clearTimeout)
            return true
        }
        if proceed { write(PromptBuilder.userMessage("/clear")) }
    }

    private func becomeIdle() {
        lock.withLock {
            guard phase == .clearing else { return }
            phase = .idle
            idleSince = Date()
            setTimer(idleTimeout)
        }
    }

    private func write(_ data: Data) {
        let handle = input.fileHandleForWriting
        writes.async { try? handle.write(contentsOf: data) }  // fails harmlessly if the CLI has ended
    }

    /// Close the session unless it gets to its next phase in time. Call with the lock held.
    private func setTimer(_ interval: TimeInterval) {
        timer?.cancel()
        timerID += 1
        let item = DispatchWorkItem { [weak self, timerID] in self?.timeUp(timerID) }
        timer = item
        // Wall-clock time, so that a session doesn't outlive a Mac's sleep.
        DispatchQueue.global().asyncAfter(wallDeadline: .now() + interval, execute: item)
    }

    private func timeUp(_ id: Int) {
        let isDue = lock.withLock {
            // A request may have claimed the session at this very moment, which set a new timer.
            guard id == timerID, phase != .closed else { return false }
            phase = .closed
            return true
        }
        if isDue { close(.timedOut) }
    }
}

/// The open sessions. Each client has its own, and more than one while it sends several requests at a time.
final class CLISessionPool: @unchecked Sendable {
    /// Each open session is a process with some 160 MB of memory, so don't let idle ones pile up.
    static let maxIdle = 6

    private let lock = NSLock()
    private var sessions: [CLISession] = []
    private var started = 0
    private var idleTimeoutValue: TimeInterval = 30

    /// How long a session stays open after its last reply.
    var idleTimeout: TimeInterval {
        get { lock.withLock { idleTimeoutValue } }
        set { lock.withLock { idleTimeoutValue = newValue } }
    }

    /// Sessions that are open, whether busy or not.
    var count: Int { lock.withLock { sessions.filter { !$0.isClosed }.count } }

    var allFree: Bool { lock.withLock { sessions.allSatisfy { $0.isClosed || $0.freeSince != nil } } }

    /// A session for one request: a free one with the same key, or else a new one.
    /// Many clients send their next request the moment they have a reply. Clearing takes less time than starting
    /// another CLI, so wait a little for a session that is doing that.
    func session(for key: CLISession.Key) async throws -> (session: CLISession, request: Int) {
        let deadline = Date().addingTimeInterval(0.3)
        while Date() < deadline {
            let (isFree, isAlmostFree) = lock.withLock {
                let own = sessions.filter { $0.key == key }
                return (own.contains { $0.freeSince != nil }, own.contains(where: \.isAlmostFree))
            }
            if isFree || !isAlmostFree { break }
            try? await Task.sleep(for: .milliseconds(5))
            if Task.isCancelled { break }
        }
        return try freeOrNew(key)
    }

    private func freeOrNew(_ key: CLISession.Key) throws -> (session: CLISession, request: Int) {
        let (session, request, isNew, surplus) = lock.withLock { () -> (CLISession, Int, Bool, [CLISession]) in
            sessions.removeAll { $0.isClosed }
            for session in sessions where session.key == key {
                if let request = session.claim() { return (session, request, false, []) }
            }
            started += 1
            let session = CLISession(number: started, key: key, idleTimeout: idleTimeoutValue)
            let request = session.claim() ?? 1
            let idle = sessions.compactMap { session in session.freeSince.map { (session, $0) } }.sorted { $0.1 < $1.1 }
            sessions.append(session)
            return (session, request, true, idle.prefix(max(0, idle.count - Self.maxIdle + 1)).map(\.0))
        }
        for session in surplus where session.claim() != nil { session.close() }
        if isNew { try session.launch() }
        return (session, request)
    }

    /// Close every session nobody is using, for example because the account changed.
    func closeIdle() {
        for session in lock.withLock({ sessions }) where session.claim() != nil { session.close() }
    }
}

/// Cuts a pipe's bytes into lines.
final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    /// Add bytes and return the complete lines now available.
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
}
