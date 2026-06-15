// Renders the Reviewer 2 app icon (1024×1024 PNG) headlessly with AppKit.
// Motif: a dark squircle with a black "island" capsule broadcasting signal
// arcs upward (ties to the menu-bar antenna glyph) and a glowing status dot.
// Usage: swift scripts/render-icon.swift <out.png>
import AppKit
import Foundation

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let S: CGFloat = 1024

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
    fatalError("rep")
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let accent = NSColor(srgbRed: 0.18, green: 0.82, blue: 0.36, alpha: 1)   // status green

// Background squircle with a dark vertical gradient.
let inset = S * 0.05
let bgRect = NSRect(x: inset, y: inset, width: S - 2 * inset, height: S - 2 * inset)
let corner = bgRect.width * 0.2237
let bg = NSBezierPath(roundedRect: bgRect, xRadius: corner, yRadius: corner)
bg.addClip()
NSGradient(colors: [
    NSColor(srgbRed: 0.17, green: 0.17, blue: 0.19, alpha: 1),
    NSColor(srgbRed: 0.02, green: 0.02, blue: 0.03, alpha: 1),
])?.draw(in: bgRect, angle: -90)

// The island capsule, lower-centre.
let capW = S * 0.50, capH = S * 0.165
let capRect = NSRect(x: (S - capW) / 2, y: S * 0.24, width: capW, height: capH)
let cap = NSBezierPath(roundedRect: capRect, xRadius: capH / 2, yRadius: capH / 2)
NSColor(srgbRed: 0.04, green: 0.04, blue: 0.05, alpha: 1).setFill()
cap.fill()
NSColor(white: 1, alpha: 0.08).setStroke()
cap.lineWidth = S * 0.004
cap.stroke()

let center = NSPoint(x: S / 2, y: capRect.midY)

// Signal arcs broadcasting upward (radio-wave motif).
for (i, r) in [S * 0.17, S * 0.25, S * 0.33].enumerated() {
    let p = NSBezierPath()
    p.appendArc(withCenter: center, radius: r, startAngle: 32, endAngle: 148)
    accent.withAlphaComponent(0.55 - CGFloat(i) * 0.16).setStroke()
    p.lineWidth = S * 0.013
    p.lineCapStyle = .round
    p.stroke()
}

// Glowing status dot on the island.
let dotR = S * 0.052
if let glow = NSGradient(colors: [accent.withAlphaComponent(0.6), accent.withAlphaComponent(0)]) {
    glow.draw(fromCenter: center, radius: 0, toCenter: center, radius: dotR * 2.6, options: [])
}
accent.setFill()
NSBezierPath(ovalIn: NSRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2)).fill()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png") }
try! png.write(to: URL(fileURLWithPath: outPath))
print("wrote \(outPath)")
