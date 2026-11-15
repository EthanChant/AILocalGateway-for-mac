// Draws the app icon and writes it as a 1024-pixel PNG: swift Scripts/make-icon.swift <output.png>
// build-app.sh turns the PNG into Resources/AppIcon.icns when that file is missing.
import AppKit

let size = 1024
let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

// The standard macOS icon shape: a rounded square with a margin around it.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
NSGradient(colors: [
    NSColor(red: 0.16, green: 0.20, blue: 0.42, alpha: 1),
    NSColor(red: 0.10, green: 0.52, blue: 0.60, alpha: 1),
])!.draw(in: shape, angle: 60)

// Two arrows: requests in, replies out.
let symbol = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: nil)!
    .withSymbolConfiguration(.init(pointSize: 400, weight: .semibold))!
let tinted = NSImage(size: symbol.size, flipped: false) { rect in
    symbol.draw(in: rect)
    NSColor.white.set()
    rect.fill(using: .sourceAtop)
    return true
}
let width = 500.0, height = width * tinted.size.height / tinted.size.width
tinted.draw(in: NSRect(x: (1024 - width) / 2, y: (1024 - height) / 2, width: width, height: height))

NSGraphicsContext.current?.flushGraphics()
try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
