import AppKit
// Снимок значка строки меню в светлом и тёмном виде: design/icons/status-preview.sh <out.png>
let scale: CGFloat = 2, rowH: CGFloat = 24, width: CGFloat = 360
let rows: [(String, NSAppearance.Name, NSColor)] = [("светлая", .aqua, NSColor(white: 0.93, alpha: 1)), ("тёмная", .darkAqua, NSColor(white: 0.13, alpha: 1))]
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(rowH * 2 * scale), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: width, height: rowH * 2)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
func put(_ image: NSImage, x: CGFloat, y: CGFloat, ink: NSColor) {
    let rect = NSRect(x: x, y: y + (rowH - image.size.height) / 2, width: image.size.width, height: image.size.height)
    if image.isTemplate {
        let tinted = NSImage(size: image.size, flipped: false) { r in
            image.draw(in: r); ink.set(); r.fill(using: .sourceAtop); return true
        }
        tinted.draw(in: rect)
    } else { image.draw(in: rect) }
}
func symbol(_ name: String) -> NSImage {
    let i = NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(.init(pointSize: 14, weight: .regular))!
    i.isTemplate = true; return i
}
for (n, (label, name, bg)) in rows.enumerated() {
    let y = rowH * CGFloat(1 - n)
    let appearance = NSAppearance(named: name)!
    appearance.performAsCurrentDrawingAppearance {
        bg.setFill(); NSRect(x: 0, y: y, width: width, height: rowH).fill()
        let ink = NSColor.labelColor.usingColorSpace(.deviceRGB)!
        (label as NSString).draw(at: NSPoint(x: 8, y: y + 5), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        put(symbol("mic"), x: 80, y: y, ink: ink.withAlphaComponent(0.45))
        put(StatusIcon.idle(), x: 120, y: y, ink: ink)
        put(StatusIcon.recording(), x: 160, y: y, ink: ink)
        var x: CGFloat = 230
        for s in ["wifi", "battery.75percent", "magnifyingglass"] { let i = symbol(s); put(i, x: x, y: y, ink: ink); x += i.size.width + 14 }
    }
}
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
