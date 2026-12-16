// Renders the app icon (1024×1024 PNG): an archive box on a warm gradient, with a small clock.
import AppKit

let out = CommandLine.arguments[1]
let size = 1024.0
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let rect = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: 100, dy: 100)
let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.20, alpha: 1),
                    NSColor(calibratedRed: 0.93, green: 0.33, blue: 0.20, alpha: 1)])!.draw(in: path, angle: -90)
func symbol(_ name: String, _ pt: CGFloat, _ color: NSColor) -> NSImage {
    let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: .semibold).applying(.init(paletteColors: [color]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
}
let box = symbol("archivebox.fill", 430, .white)
box.draw(in: NSRect(x: (size - box.size.width) / 2, y: (size - box.size.height) / 2 + 10, width: box.size.width, height: box.size.height))
let clock = symbol("clock.badge.checkmark.fill", 170, NSColor(white: 1, alpha: 0.92))
clock.draw(in: NSRect(x: rect.maxX - clock.size.width - 40, y: rect.minY + 40, width: clock.size.width, height: clock.size.height))
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
