import AppKit

// Renders a 1024px BLUESECC icon: dark tile, neon globe, wordmark.
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let rect = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: 80, dy: 80)
let tile = NSBezierPath(roundedRect: rect, xRadius: 190, yRadius: 190)
NSGradient(colors: [NSColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 1),
                    NSColor(red: 0.01, green: 0.03, blue: 0.09, alpha: 1)])!.draw(in: tile, angle: -90)
NSColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.9).setStroke()
tile.lineWidth = 10; tile.stroke()

// scanlines
NSColor(white: 0, alpha: 0.25).setFill()
var y = rect.minY
while y < rect.maxY { NSRect(x: rect.minX, y: y, width: rect.width, height: 3).fill(); y += 9 }

let green = NSColor(red: 0.49, green: 0.83, blue: 0.99, alpha: 1)   // cyan #7DD3FC
let cfg = NSImage.SymbolConfiguration(pointSize: 420, weight: .light)
    .applying(.init(paletteColors: [green]))
if let globe = NSImage(systemSymbolName: "globe.americas", accessibilityDescription: nil)?
    .withSymbolConfiguration(cfg) {
    let s = globe.size
    let shadow = NSShadow(); shadow.shadowColor = green.withAlphaComponent(0.8); shadow.shadowBlurRadius = 40
    shadow.set()
    globe.draw(in: NSRect(x: (size - s.width) / 2, y: 330, width: s.width, height: s.height))
}
let para = NSMutableParagraphStyle(); para.alignment = .center
let attrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.monospacedSystemFont(ofSize: 96, weight: .heavy),
    .foregroundColor: green, .paragraphStyle: para, .kern: 4,
]
("BLUESECC" as NSString).draw(in: NSRect(x: 0, y: 160, width: size, height: 130), withAttributes: attrs)
img.unlockFocus()

let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
