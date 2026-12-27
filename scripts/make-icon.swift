// Draws the app icon: swift make-icon.swift <output.iconset>
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (size, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let px = size * scale, s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Laid out on a 1024 grid, matching the "App icon" page of the Canva logo file.
    let u = s / 1024
    func fill(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ hex: UInt32) {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: x * u, y: y * u, width: w * u, height: h * u), xRadius: r * u, yRadius: r * u).fill()
    }
    fill(100, 100, 824, 824, 185, 0x3A414E)
    fill(106, 106, 812, 812, 179, 0x1E222A)
    // A record bar, then levels that narrow into a play button.
    for (i, h) in [484, 374, 264, 154].enumerated() {
        fill(312 + 121 * CGFloat(i), 512 - CGFloat(h) / 2, 77, CGFloat(h), 38.5, i == 0 ? 0xF2453D : 0xF2F4F7)
    }
    let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
    try! rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
}
