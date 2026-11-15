import AppKit
import Foundation
import GatewayCore

/// What the app knows about the Claude Code CLI on this Mac and who is signed in to it.
struct ClaudeInstallation: Equatable {
    enum Account: Equatable {
        case checking
        /// `claude auth status` gave no readable answer.
        case unknown
        case signedOut
        /// `subscription` is true for a claude.ai sign-in (Pro or Max), which is what the gateway is meant to use.
        case signedIn(email: String?, method: String, subscription: Bool)
    }

    var path: URL?
    var version: String?
    var account = Account.checking

    var isInstalled: Bool { path != nil }
    var isSignedIn: Bool {
        if case .signedIn = account { return true }
        return false
    }

    /// Look for the CLI and ask it for its version and sign-in. Blocks, so call it off the main thread.
    static func inspect() -> ClaudeInstallation {
        guard let path = ClaudeCLI.locate() else { return ClaudeInstallation(path: nil, version: nil, account: .unknown) }
        let version = (try? ClaudeCLI.runToEnd(path, ["--version"]))?.stdout
        var account = Account.unknown
        if let output = try? ClaudeCLI.runToEnd(path, ["auth", "status"]).stdout,
           let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end,  // skip any notice around the JSON
           let status = (try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8))) as? [String: Any],
           let loggedIn = status["loggedIn"] as? Bool {
            let method = status["authMethod"] as? String ?? ""
            account = loggedIn
                ? .signedIn(email: status["email"] as? String, method: method, subscription: method == "claude.ai")
                : .signedOut
        }
        return ClaudeInstallation(path: path, version: version?.isEmpty == false ? version : nil, account: account)
    }

    /// Anthropic's official installer for macOS.
    static let installCommand = "curl -fsSL https://claude.ai/install.sh | bash"

    /// Run Anthropic's installer in a Terminal window, where the user can follow it.
    static func openInstaller() throws {
        try runInTerminal(name: "Install Claude Code", script: """
            echo "Installing Claude Code with Anthropic's installer:"
            echo "  \(installCommand)"
            echo
            \(installCommand)
            echo
            echo "Finished. You can close this window and return to Claude Gateway."
            """)
    }

    /// Run `claude auth login` in a Terminal window. It opens the browser and may ask for a code.
    static func openSignIn(cli: URL) throws {
        try runInTerminal(name: "Sign in to Claude", script: """
            \(shellQuoted(cli.path)) auth login --claudeai
            echo
            echo "Finished. You can close this window and return to Claude Gateway."
            """)
    }

    /// Signs Claude Code out on this Mac. Blocks.
    static func signOut(cli: URL) {
        _ = try? ClaudeCLI.runToEnd(cli, ["auth", "logout"])
    }

    private static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runInTerminal(name: String, script: String) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeGateway-scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(name).command")
        // API credentials in the shell's environment would make the CLI skip the subscription sign-in.
        let text = "#!/bin/zsh\nunset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN\nclear\n\(script)\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        NSWorkspace.shared.open(file)
    }
}

/// IPv4 addresses of this Mac on its local networks.
func lanAddresses() -> [String] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let first else { return [] }
    defer { freeifaddrs(first) }
    var addresses: [String] = []
    for interface in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let flags = Int32(interface.pointee.ifa_flags)
        guard let address = interface.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
              flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            let text = String(cString: host)
            if !text.hasPrefix("169.254.") { addresses.append(text) }  // skip self-assigned addresses
        }
    }
    return addresses.sorted()
}
