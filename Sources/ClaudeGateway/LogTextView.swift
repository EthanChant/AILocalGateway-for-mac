import AppKit
import GatewayCore
import SwiftUI

/// The live log. An NSTextView, because it stays fast with thousands of coloured, selectable lines.
struct LogTextView: NSViewRepresentable {
    let log: LogStore
    /// Changes when the log is cleared.
    let generation: Int
    let follow: Bool

    func makeCoordinator() -> Coordinator { Coordinator(log: log) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.isEditable = false
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        scrollView.drawsBackground = false
        context.coordinator.attach(to: textView, generation: generation)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.follow = follow
        if context.coordinator.generation != generation { context.coordinator.reset(generation: generation) }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        private let log: LogStore
        private weak var textView: NSTextView?
        private var timer: Timer?
        private var nextNumber = 0
        private var lineLengths: [Int] = []  // to trim the oldest lines without rescanning the text
        var follow = true
        var generation = 0

        private let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        private let timeFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            return formatter
        }()

        init(log: LogStore) {
            self.log = log
        }

        func attach(to textView: NSTextView, generation: Int) {
            self.textView = textView
            self.generation = generation
            appendNewEntries()
            // Poll only while the Log pane is on screen; nothing runs when it is hidden.
            timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.appendNewEntries() }
            }
        }

        func detach() {
            timer?.invalidate()
            timer = nil
        }

        func reset(generation: Int) {
            self.generation = generation
            textView?.textStorage?.setAttributedString(NSAttributedString())
            lineLengths.removeAll()
        }

        private func appendNewEntries() {
            guard let textView, let storage = textView.textStorage else { return }
            let entries = log.entries(from: nextNumber)
            guard let last = entries.last else { return }
            nextNumber = last.number + 1

            let addition = NSMutableAttributedString()
            for entry in entries {
                let line = attributed(entry)
                lineLengths.append(line.length)
                addition.append(line)
            }
            storage.beginEditing()
            storage.append(addition)
            if lineLengths.count > LogStore.capacity {
                let extra = lineLengths.count - LogStore.capacity
                storage.deleteCharacters(in: NSRange(location: 0, length: lineLengths.prefix(extra).reduce(0, +)))
                lineLengths.removeFirst(extra)
            }
            storage.endEditing()
            if follow { textView.scrollToEndOfDocument(nil) }
        }

        private func attributed(_ entry: LogEntry) -> NSAttributedString {
            let levelColor: NSColor
            switch entry.level {
            case .info: levelColor = .systemBlue
            case .warning: levelColor = .systemOrange
            case .error: levelColor = .systemRed
            }
            let line = NSMutableAttributedString()
            func add(_ text: String, _ color: NSColor) {
                line.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
            }
            add(timeFormatter.string(from: entry.date) + "  ", .secondaryLabelColor)
            add(entry.level.rawValue.padding(toLength: 6, withPad: " ", startingAt: 0), levelColor)
            add(entry.message + "\n", entry.level == .error ? .systemRed : .labelColor)
            return line
        }
    }
}
