// Draws the MacXplorer app icon and writes Resources/AppIcon.icns.
// Usage (from the project folder): swift Resources/Icon/make-icon.swift
import AppKit

let size: CGFloat = 1024

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func drawIcon(in ctx: CGContext) {
    // macOS icon grid: an 824 pt tile centred on a 1024 canvas, with a soft drop shadow.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x000000, 0.35)
    shadow.shadowBlurRadius = 28
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.set()
    color(0x1C3FAA).setFill()
    tilePath.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Background: deep blue at the top to teal at the bottom.
    NSGradient(colors: [color(0x2F5BE0), color(0x1592C9), color(0x12B3B8)],
               atLocations: [0, 0.6, 1], colorSpace: .sRGB)!
        .draw(in: tilePath, angle: -90)

    // Subtle top highlight.
    NSGraphicsContext.saveGraphicsState()
    tilePath.addClip()
    NSGradient(colors: [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)])!
        .draw(in: CGRect(x: tile.minX, y: tile.midY, width: tile.width, height: tile.height / 2), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Folder: back panel with tab.
    let back = NSBezierPath()
    let fx: CGFloat = 230, fy: CGFloat = 270, fw: CGFloat = 564, fh: CGFloat = 420
    back.move(to: NSPoint(x: fx, y: fy + 30))
    back.line(to: NSPoint(x: fx, y: fy + fh - 30))
    back.curve(to: NSPoint(x: fx + 30, y: fy + fh), controlPoint1: NSPoint(x: fx, y: fy + fh - 12), controlPoint2: NSPoint(x: fx + 12, y: fy + fh))
    back.line(to: NSPoint(x: fx + 190, y: fy + fh))
    back.curve(to: NSPoint(x: fx + 230, y: fy + fh - 34), controlPoint1: NSPoint(x: fx + 210, y: fy + fh), controlPoint2: NSPoint(x: fx + 216, y: fy + fh - 34))
    back.line(to: NSPoint(x: fx + fw - 30, y: fy + fh - 34))
    back.curve(to: NSPoint(x: fx + fw, y: fy + fh - 64), controlPoint1: NSPoint(x: fx + fw - 12, y: fy + fh - 34), controlPoint2: NSPoint(x: fx + fw, y: fy + fh - 46))
    back.line(to: NSPoint(x: fx + fw, y: fy + 30))
    back.close()
    NSGradient(colors: [color(0xC9DDF7), color(0xA9C6EE)])!.draw(in: back, angle: -90)

    // Folder: front panel, with its own shadow.
    let front = NSBezierPath(roundedRect: CGRect(x: fx, y: fy, width: fw, height: fh - 90), xRadius: 34, yRadius: 34)
    NSGraphicsContext.saveGraphicsState()
    let fs = NSShadow()
    fs.shadowColor = color(0x0B2A6B, 0.35)
    fs.shadowBlurRadius = 18
    fs.shadowOffset = NSSize(width: 0, height: -6)
    fs.set()
    color(0xFFFFFF).setFill()
    front.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [color(0xFFFFFF), color(0xE3EEFB)])!.draw(in: front, angle: -90)

    // Magnifying glass over the lower right of the folder.
    let cx: CGFloat = 640, cy: CGFloat = 400, r: CGFloat = 118
    let handle = NSBezierPath()
    handle.move(to: NSPoint(x: cx + r * 0.78, y: cy - r * 0.78))   // starts under the ring, outside the lens
    handle.line(to: NSPoint(x: cx + r * 1.62, y: cy - r * 1.62))
    handle.lineWidth = 58
    handle.lineCapStyle = .round

    NSGraphicsContext.saveGraphicsState()
    let gs = NSShadow()
    gs.shadowColor = color(0x000000, 0.35)
    gs.shadowBlurRadius = 20
    gs.shadowOffset = NSSize(width: 0, height: -8)
    gs.set()
    color(0x1B2B4F).setStroke()
    handle.stroke()
    let ring = NSBezierPath(ovalIn: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
    ring.lineWidth = 40
    ring.stroke()
    NSGraphicsContext.restoreGraphicsState()

    // Lens: tinted glass with a highlight.
    let lens = NSBezierPath(ovalIn: CGRect(x: cx - r + 20, y: cy - r + 20, width: 2 * (r - 20), height: 2 * (r - 20)))
    NSGradient(colors: [color(0x9BE7F0, 0.85), color(0x3FA9E0, 0.75)])!.draw(in: lens, angle: -60)
    let shine = NSBezierPath()
    shine.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: r - 48, startAngle: 105, endAngle: 165)
    shine.lineWidth = 16
    shine.lineCapStyle = .round
    color(0xFFFFFF, 0.8).setStroke()
    shine.stroke()
}

func png(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    let g = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = g
    drawIcon(in: g.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let root = URL(fileURLWithPath: fm.currentDirectoryPath)
let iconset = fm.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try png(base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try png(1024).write(to: root.appendingPathComponent("Resources/Icon/AppIcon-1024.png"))

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", root.appendingPathComponent("Resources/AppIcon.icns").path]
try p.run()
p.waitUntilExit()
try? fm.removeItem(at: iconset)
print(p.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")
