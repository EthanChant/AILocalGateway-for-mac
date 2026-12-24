import Darwin
import Foundation

/// Who sent a request, as well as the gateway can tell.
public struct Client: Hashable, Identifiable, Sendable {
    /// The app's name for apps on this Mac, the API key's name for network devices.
    public var name: String
    /// "This Mac" or the device's IP address.
    public var place: String
    /// What the client says about itself. Shown as extra detail only, since clients can send anything.
    public var userAgent: String?

    public var id: String { "\(name)\n\(place)" }

    public init(name: String, place: String, userAgent: String? = nil) {
        self.name = name
        self.place = place
        self.userAgent = userAgent
    }

    static func identify(_ request: HTTPRequest, serverPort: UInt16, keyName: String?) -> Client {
        let agent = request.header("user-agent")
        // "Zed/1.2 (macOS)" -> "Zed". Browsers all call themselves Mozilla, which says nothing.
        let product = agent?.split(whereSeparator: { $0 == "/" || $0 == " " }).first.map(String.init)
        let agentName = product == "Mozilla" ? nil : product
        guard request.remote.isLoopback else {
            return Client(name: keyName ?? agentName ?? "Unknown device", place: request.remote.host, userAgent: agent)
        }
        let path = request.remote.port.flatMap { LocalApp.path(clientPort: $0, serverPort: serverPort) }
        return Client(name: path.map(LocalApp.name(forPath:)) ?? agentName ?? "Unknown app", place: "This Mac", userAgent: agent)
    }
}

/// Finds the program on this Mac at the other end of a loopback connection.
enum LocalApp {
    /// The executable that owns the client side of the connection, or nil if it can't be seen
    /// (it belongs to another user of this Mac, or has gone). Takes a few milliseconds at most.
    static func path(clientPort: UInt16, serverPort: UInt16) -> String? {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let pidCount = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        for pid in pids.prefix(max(0, Int(pidCount))) where pid > 0 {
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { continue }
            var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride)
            let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, size)
            guard used > 0 else { continue }
            for file in files.prefix(Int(used) / MemoryLayout<proc_fdinfo>.stride) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let wanted = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, wanted) == wanted,
                      info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                let socket = info.psi.soi_proto.pri_tcp.tcpsi_ini
                guard UInt16(truncatingIfNeeded: socket.insi_lport).byteSwapped == clientPort,
                      UInt16(truncatingIfNeeded: socket.insi_fport).byteSwapped == serverPort else { continue }
                var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
                return proc_pidpath(pid, &path, UInt32(path.count)) > 0 ? String(cString: path) : nil
            }
        }
        return nil
    }

    /// "/Applications/Zed.app/Contents/MacOS/zed" -> "Zed", "/usr/bin/curl" -> "curl".
    static func name(forPath path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        // Safari and other apps with web views share one system process for their connections.
        if parts.last?.hasPrefix("com.apple.WebKit") == true { return "Safari or a web view" }
        // The outermost bundle: browsers and Electron apps connect from a helper app inside their own.
        if let bundle = parts.first(where: { $0.hasSuffix(".app") }) { return String(bundle.dropLast(4)) }
        return parts.last ?? path
    }
}

/// What one client has been running on one model and effort. A client that uses two models has two of these,
/// and so has one that asks for a model in some requests and leaves it to the default in others.
public struct ClientActivity: Equatable, Identifiable, Sendable {
    public enum Outcome: Equatable, Sendable { case done, failed, disconnected }

    public var client: Client
    public var model: String
    /// Nil if the model has no effort setting.
    public var effort: String?
    /// Whether the client asked for the model and the effort, or the gateway filled them in.
    public var modelSource = ModelCatalog.Source.client
    public var effortSource = ModelCatalog.Source.client
    /// The name the newest request asked for, if there is no such model and it got the default.
    public var unknownModel: String?
    /// Requests being answered now.
    public var running = 0
    public var requests = 0
    /// When the newest request started.
    public var lastStarted: Date
    /// How the last finished request ended, and how long it took.
    public var outcome: Outcome?
    public var duration: TimeInterval = 0

    public var id: String { "\(client.id)\n\(model)\n\(effort ?? "")\n\(modelSource) \(effortSource)" }

    /// One entry per client, whatever it ran on, for when every client gets the same model.
    public static func byClient(_ activity: [ClientActivity]) -> [ClientActivity] {
        var merged: [ClientActivity] = []
        for item in activity {
            guard let index = merged.firstIndex(where: { $0.client.id == item.client.id }) else {
                merged.append(item)
                continue
            }
            var newest = merged[index].lastStarted >= item.lastStarted ? merged[index] : item
            newest.running = merged[index].running + item.running
            newest.requests = merged[index].requests + item.requests
            merged[index] = newest
        }
        return merged
    }
}

/// Keeps the recent activity of every client, in memory only.
final class ActivityStore: @unchecked Sendable {
    /// Clients that have been quiet for longer than this are dropped.
    static let keep: TimeInterval = 3600
    private let lock = NSLock()
    private var items: [String: ClientActivity] = [:]

    /// Note a new request. Pass the returned id to `end`.
    func begin(client: Client, choice: ModelCatalog.Choice, unknownModel: String? = nil, at date: Date = Date()) -> String {
        lock.withLock {
            let new = ClientActivity(client: client, model: choice.model.name, effort: choice.effort,
                                     modelSource: choice.modelSource, effortSource: choice.effortSource, lastStarted: date)
            var item = items[new.id] ?? new
            item.client = client
            item.unknownModel = unknownModel
            item.running += 1
            item.requests += 1
            item.lastStarted = date
            items[new.id] = item
            return new.id
        }
    }

    func end(_ id: String, _ outcome: ClientActivity.Outcome, duration: TimeInterval) {
        lock.withLock {
            items[id]?.running -= 1
            items[id]?.outcome = outcome
            items[id]?.duration = duration
        }
    }

    /// The newest first.
    func recent(at date: Date = Date()) -> [ClientActivity] {
        lock.withLock {
            items = items.filter { $0.value.running > 0 || date.timeIntervalSince($0.value.lastStarted) < Self.keep }
            return items.values.sorted { ($1.lastStarted, $0.id) < ($0.lastStarted, $1.id) }
        }
    }
}
