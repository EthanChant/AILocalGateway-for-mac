// swift-tools-version: 6.0
import PackageDescription

// No third-party packages: Foundation, Network, AppKit and SwiftUI only.
let package = Package(
    name: "ClaudeGateway",
    platforms: [.macOS(.v14)],
    targets: [
        // The gateway itself: HTTP server, OpenAI translation, Claude CLI runner. No UI.
        .target(name: "GatewayCore"),
        // The menu bar app.
        .executableTarget(
            name: "ClaudeGateway",
            dependencies: ["GatewayCore"]
        ),
        .testTarget(
            name: "GatewayCoreTests",
            dependencies: ["GatewayCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
