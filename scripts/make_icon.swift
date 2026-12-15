#!/usr/bin/env swift
// Generates AppIcon.icns for StudioRec (no external assets needed).
// Usage: swift scripts/make_icon.swift <output.icns>
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: px, height: px)
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let s = CGFloat(px) / 1024
    ctx.cgContext.scaleBy(x: s, y: s)

    // macOS icon grid: 824pt body centred in a 1024pt canvas.
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)

    // soft shadow
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.shadowBlurRadius = 24
    shadow.set()
    NSColor.black.setFill()
    squircle.fill()
    NSGraphicsContext.restoreGraphicsState()

    // background gradient: deep indigo to near-black violet
    squircle.addClip()
    NSGradient(colors: [NSColor(red: 0.20, green: 0.17, blue: 0.42, alpha: 1),
                        NSColor(red: 0.07, green: 0.06, blue: 0.17, alpha: 1),
                        NSColor(red: 0.03, green: 0.03, blue: 0.08, alpha: 1)])!
        .draw(in: body, angle: -90)

    // soft coloured glow behind the mark
    NSGradient(colors: [NSColor(red: 1.0, green: 0.25, blue: 0.30, alpha: 0.38), NSColor(red: 1.0, green: 0.25, blue: 0.30, alpha: 0)])!
        .draw(fromCenter: NSPoint(x: 512, y: 512), radius: 0, toCenter: NSPoint(x: 512, y: 512), radius: 430, options: [])

    // top highlight
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.18), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: 100, y: 560, width: 824, height: 364), angle: -90)

    // record ring + red core
    let c = NSPoint(x: 512, y: 512)
    // Tiny sizes (Finder list, 16/32 px) drop the waveform and use a bolder ring + core so the
    // mark stays crisp instead of turning into grey noise.
    let tiny = px <= 32
    let ringR: CGFloat = tiny ? 280 : 270
    let ring = NSBezierPath(ovalIn: NSRect(x: c.x - ringR, y: c.y - ringR, width: ringR * 2, height: ringR * 2))
    ring.lineWidth = tiny ? 72 : 40
    NSColor(red: 0.93, green: 0.92, blue: 1.0, alpha: 0.95).setStroke()
    ring.stroke()

    let coreR: CGFloat = tiny ? 150 : 170
    let core = NSBezierPath(ovalIn: NSRect(x: c.x - coreR, y: c.y - coreR, width: coreR * 2, height: coreR * 2))
    NSGradient(colors: [NSColor(red: 1.0, green: 0.36, blue: 0.32, alpha: 1),
                        NSColor(red: 0.84, green: 0.10, blue: 0.14, alpha: 1)])!
        .draw(in: core, angle: -90)

    // waveform bars under the core (audio = studio)
    let heights: [CGFloat] = [46, 86, 130, 86, 46]
    for (i, h) in heights.enumerated() where !tiny {
        let x = c.x - 100 + CGFloat(i) * 50 - 9
        let bar = NSBezierPath(roundedRect: NSRect(x: x, y: c.y - h / 2, width: 18, height: h), xRadius: 9, yRadius: 9)
        NSColor.white.withAlphaComponent(0.95).setFill()
        bar.fill()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = NSTemporaryDirectory() + "StudioRec-\(UUID().uuidString).iconset"
try fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(base)x\(base).png"))
    try render(base * 2).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset, "-o", out]
try p.run()
p.waitUntilExit()
try? fm.removeItem(atPath: iconset)
exit(p.terminationStatus)
