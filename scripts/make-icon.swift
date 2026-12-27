// Draws the app icon: swift make-icon.swift <output.iconset>
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (size, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let px = size * scale, s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Laid out on a 1024 grid, matching docs/logo/app-icon.svg. AppKit draws from the bottom up, hence the flip.
    let u = s / 1024
    func color(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(x: x * u, y: (1024 - y - h) * u, width: w * u, height: h * u), xRadius: r * u, yRadius: r * u)
    }
    color(0x44474D).setFill()
    box(100, 100, 824, 824, 185).fill()
    let plate = NSGradient(starting: color(0x2B2D31), ending: color(0x111214))!
    plate.draw(in: box(106, 106, 812, 812, 179), angle: -90)
    // Three console faders. Their caps trace a check mark, and the lowest is the red of a record button.
    let k: CGFloat = 0.92, o: CGFloat = 512 * (1 - 0.92)
    for (i, (x, y)) in [(300, 520), (512, 668), (724, 344)].map({ (CGFloat($0.0), CGFloat($0.1)) }).enumerated() {
        color(0x494B50).setFill()
        box(o + (x - 15) * k, o + 220 * k, 30 * k, 584 * k, 15 * k).fill()
        color(i == 1 ? 0xFF4B33 : 0xF5F5F3).setFill()
        box(o + (x - 80) * k, o + (y - 98) * k, 160 * k, 196 * k, 34 * k).fill()
        guard px > 32 else { continue }                  // the line across the cap only blurs at the smallest sizes
        color(0x17181A).setFill()
        box(o + (x - 80) * k, o + (y - 9) * k, 160 * k, 18 * k, 0).fill()
    }
    let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
    try! rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
}
