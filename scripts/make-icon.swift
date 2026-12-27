// Draws the app icon: swift make-icon.swift <output.iconset>
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (size, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let px = size * scale, s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let plate = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    NSColor(red: 0.11, green: 0.12, blue: 0.15, alpha: 1).setFill()
    NSBezierPath(roundedRect: plate, xRadius: s * 0.18, yRadius: s * 0.18).fill()
    for (i, h) in [0.22, 0.38, 0.52, 0.34, 0.44].enumerated() {
        (i == 2 ? NSColor(red: 0.95, green: 0.26, blue: 0.24, alpha: 1) : NSColor(white: 0.88, alpha: 1)).setFill()
        let w = s * 0.075, x = s * (0.215 + 0.124 * CGFloat(i)), height = s * CGFloat(h)
        NSBezierPath(roundedRect: NSRect(x: x, y: (s - height) / 2, width: w, height: height), xRadius: w / 2, yRadius: w / 2).fill()
    }
    let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
    try! rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
}
