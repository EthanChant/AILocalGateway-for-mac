import Foundation
import Security
import os

// MARK: - API keys

/// A key that a device on the network must send as `Authorization: Bearer <key>`.
public struct APIKey: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var key: String
    public var created: Date

    /// The key with its middle hidden, for display.
    public var masked: String {
        key.count > 14 ? "\(key.prefix(10))••••••••\(key.suffix(4))" : key
    }
}

/// API keys for network devices, kept in a file only the user can read. Changes apply at once.
public final class KeyStore: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    private var stored: [APIKey] = []

    public init(file: URL) {
        self.file = file
        if let data = try? Data(contentsOf: file), let keys = try? Self.decoder.decode([APIKey].self, from: data) {
            stored = keys
        }
    }

    public var keys: [APIKey] { lock.withLock { stored } }

    /// A new random key value.
    public func generateValue() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return "sk-gw-\(token)"
    }

    @discardableResult
    public func add(name: String) -> APIKey {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let key = APIKey(id: UUID(), name: trimmed.isEmpty ? "Key" : trimmed, key: generateValue(), created: Date())
        lock.withLock {
            stored.append(key)
            save()
        }
        return key
    }

    public enum EditError: LocalizedError, Equatable {
        case notFound
        case tooShort
        case hasSpaces
        case duplicate

        public var errorDescription: String? {
            switch self {
            case .notFound: return "That key no longer exists."
            case .tooShort: return "A key needs at least \(KeyStore.minimumKeyLength) characters."
            case .hasSpaces: return "A key can't contain spaces or line breaks."
            case .duplicate: return "Another key already has this value."
            }
        }
    }

    /// Short keys are easy to guess from the network.
    public static let minimumKeyLength = 16

    /// Change a key's name and value. The old value stops working at once.
    @discardableResult
    public func update(id: UUID, name: String, key: String) throws -> APIKey {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        guard value.count >= Self.minimumKeyLength else { throw EditError.tooShort }
        guard !value.contains(where: \.isWhitespace) else { throw EditError.hasSpaces }
        return try lock.withLock {
            guard let index = stored.firstIndex(where: { $0.id == id }) else { throw EditError.notFound }
            guard !stored.contains(where: { $0.id != id && $0.key == value }) else { throw EditError.duplicate }
            stored[index].name = trimmedName.isEmpty ? "Key" : trimmedName
            stored[index].key = value
            save()
            return stored[index]
        }
    }

    public func remove(id: UUID) {
        lock.withLock {
            stored.removeAll { $0.id == id }
            save()
        }
    }

    public func isValid(_ candidate: String) -> Bool { key(matching: candidate) != nil }

    /// The key with this value, if there is one. Compares in constant time.
    public func key(matching candidate: String) -> APIKey? {
        let sent = Array(candidate.utf8)
        return lock.withLock {
            var match: APIKey?
            for key in stored {
                let expected = Array(key.key.utf8)
                var difference = UInt8(sent.count == expected.count ? 0 : 1)
                for index in 0..<min(sent.count, expected.count) { difference |= sent[index] ^ expected[index] }
                if difference == 0 { match = key }
            }
            return match
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(stored).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            Logger(subsystem: "ClaudeGateway", category: "keys").error("Could not save API keys: \(error.localizedDescription)")
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

// MARK: - Log

public struct LogEntry: Sendable {
    public enum Level: String, Sendable { case info = "INFO", warning = "WARN", error = "ERROR" }
    public var number: Int
    public var date: Date
    public var level: Level
    public var message: String
}

/// The gateway's log: the most recent lines in memory for the Log view, mirrored to the system log.
public final class LogStore: @unchecked Sendable {
    public static let capacity = 5000
    private let lock = NSLock()
    private var entries: [LogEntry] = []
    private var nextNumber = 0
    private let system = Logger(subsystem: "ClaudeGateway", category: "gateway")

    public init() {}

    public func info(_ message: String) { add(.info, message) }
    public func warning(_ message: String) { add(.warning, message) }
    public func error(_ message: String) { add(.error, message) }

    private func add(_ level: LogEntry.Level, _ message: String) {
        switch level {
        case .info: system.info("\(message, privacy: .public)")
        case .warning: system.warning("\(message, privacy: .public)")
        case .error: system.error("\(message, privacy: .public)")
        }
        lock.withLock {
            entries.append(LogEntry(number: nextNumber, date: Date(), level: level, message: message))
            nextNumber += 1
            if entries.count > Self.capacity + 500 { entries.removeFirst(entries.count - Self.capacity) }
        }
    }

    /// Entries numbered `number` or higher: what a view hasn't shown yet.
    public func entries(from number: Int) -> [LogEntry] {
        lock.withLock {
            guard let first = entries.first, number > first.number else { return entries }
            return Array(entries.dropFirst(number - first.number))
        }
    }

    public func clear() {
        lock.withLock { entries.removeAll() }
    }
}

// MARK: - Sessions

/// Optional per-`session_id` memory for clients that send only the newest turn.
final class SessionStore: @unchecked Sendable {
    static let maxMessages = 20
    static let maxSessions = 200
    private let lock = NSLock()
    private var sessions: [String: [[String: Any]]] = [:]
    private var order: [String] = []  // least recently used first

    func messages(for id: String) -> [[String: Any]] {
        lock.withLock { sessions[id] ?? [] }
    }

    func store(_ messages: [[String: Any]], for id: String) {
        lock.withLock {
            sessions[id] = Array(messages.suffix(Self.maxMessages))
            order.removeAll { $0 == id }
            order.append(id)
            while order.count > Self.maxSessions { sessions[order.removeFirst()] = nil }
        }
    }
}
