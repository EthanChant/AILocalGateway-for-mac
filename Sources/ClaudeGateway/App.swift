import AppKit
import SwiftUI

/// Claude Gateway: a menu bar app. `--hidden` starts it without opening the window.
@main
enum Main {
    @MainActor
    static func main() {
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        NSApplication.shared.run()
    }
}

/// View-local state. This is SwiftUI's `State` property wrapper under another name: in the macOS 27 SDK
/// `@State` resolves to a macro whose compiler plugin ships only with Xcode, and this project builds
/// with just the Command Line Tools.
typealias Local<Value> = SwiftUI.State<Value>
