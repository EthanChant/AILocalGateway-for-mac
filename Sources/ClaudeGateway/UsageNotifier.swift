import AppKit
import GatewayCore
import UserNotifications

/// Shows usage alerts as system notifications. macOS draws the banner itself, in its own colours, so each level
/// is told apart by a coloured picture.
@MainActor
final class UsageNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// Called when the user clicks a notification.
    var onOpen: (() -> Void)?
    /// Notifications need an app bundle; a bare development build has none, and asking for the center would crash.
    private let center = Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()

    override init() {
        super.init()
        center?.delegate = self
    }

    /// Ask for permission. macOS asks the user only the first time. Returns false if notifications are off.
    func requestPermission() async -> Bool {
        guard let center else { return false }
        return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func show(_ alert: UsageAlert) async throws {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        if alert.isWarning { content.sound = .default }
        if let picture = Self.picture(for: alert) {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString).png")
            try? picture.write(to: file)
            // macOS moves the file into its own store.
            if let attachment = try? UNNotificationAttachment(identifier: "level", url: file) { content.attachments = [attachment] }
        }
        center.removeAllDeliveredNotifications()  // the new numbers replace the old ones
        try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private static let problemID = "usage-problem"

    /// Tell the user that the usage can't be checked, so no alerts will come.
    func showProblem() async throws {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "Can't check your Claude usage"
        content.body = "Usage notifications are paused until a check works again."
        try await center.add(UNNotificationRequest(identifier: Self.problemID, content: content, trigger: nil))
    }

    func removeProblem() { center?.removeDeliveredNotifications(withIdentifiers: [Self.problemID]) }

    static func color(forLevel level: Int) -> NSColor {
        switch level {
        case ..<50: return NSColor(srgbRed: 0.20, green: 0.66, blue: 0.33, alpha: 1)  // green
        case ..<75: return NSColor(srgbRed: 0.55, green: 0.38, blue: 0.24, alpha: 1)  // brown
        case ..<90: return NSColor(srgbRed: 0.96, green: 0.52, blue: 0.07, alpha: 1)  // orange
        case ..<95: return NSColor(srgbRed: 0.55, green: 0.05, blue: 0.07, alpha: 1)  // dark red
        default: return NSColor(srgbRed: 1.00, green: 0.13, blue: 0.13, alpha: 1)  // bright red
        }
    }

    /// A tile in the level's colour with the percentage, and a warning sign from 90%.
    static func picture(for alert: UsageAlert) -> Data? {
        let side = 256
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        let area = NSRect(x: 0, y: 0, width: side, height: side)
        color(forLevel: alert.level).setFill()
        NSBezierPath(roundedRect: area, xRadius: 56, yRadius: 56).fill()

        let text = NSAttributedString(string: "\(alert.percent)%", attributes: [
            .font: NSFont.systemFont(ofSize: alert.percent >= 100 ? 84 : 100, weight: .bold), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        var textBottom = area.midY - size.height / 2
        let style = NSImage.SymbolConfiguration(pointSize: 84, weight: .bold).applying(.init(paletteColors: [color(forLevel: alert.level), .white]))
        if alert.isWarning, let sign = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(style) {
            textBottom = 22
            sign.draw(in: NSRect(x: area.midX - sign.size.width / 2, y: 136, width: sign.size.width, height: sign.size.height))
        }
        text.draw(at: NSPoint(x: area.midX - size.width / 2, y: textBottom))
        context.flushGraphics()
        return bitmap.representation(using: .png, properties: [:])
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Show the banner even while the app's own window is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        completionHandler()
        Task { @MainActor in self.onOpen?() }
    }
}
