import AppKit
import SoundcheckKit
import SwiftUI

/// One place for every colour and shared control, so the whole app reads as a single instrument.
enum Theme {
    static func ns(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
    static let backNS = ns(0x131519), laneNS = ns(0x191C21), panelNS = ns(0x1F2228), raisedNS = ns(0x2C313A), lineNS = ns(0x343A45)
    static let dimNS = ns(0x99A1AF), accentNS = ns(0x4A9EFF), redNS = ns(0xF2453D), greenNS = ns(0x45D483), amberNS = ns(0xF6BC41)
    static let lane = Color(nsColor: laneNS)
    static let back = Color(nsColor: backNS), panel = Color(nsColor: panelNS), raised = Color(nsColor: raisedNS), line = Color(nsColor: lineNS)
    static let text = Color(nsColor: ns(0xEEF0F4)), dim = Color(nsColor: dimNS)
    static let accent = Color(nsColor: accentNS), red = Color(nsColor: redNS), green = Color(nsColor: greenNS), amber = Color(nsColor: amberNS)

    /// Shared by tracks and markers.
    static let palette: [(name: String, color: NSColor)] = [
        ("Red", ns(0xE8615A)), ("Orange", ns(0xEE8F47)), ("Yellow", ns(0xF0C94A)), ("Lime", ns(0xA9CF54)),
        ("Green", ns(0x56C07A)), ("Teal", ns(0x43BDB1)), ("Sky", ns(0x4DB3E6)), ("Blue", ns(0x5B8DEF)),
        ("Violet", ns(0x8E7BEF)), ("Purple", ns(0xB673E0)), ("Pink", ns(0xE673B4)), ("Grey", ns(0x98A2B3)),
    ]
    private static let order = [7, 5, 1, 9, 4, 10, 6, 2, 0, 8, 3]
    /// Unless chosen, colour changes every four tracks: enough to find your place in a long list.
    static func track(_ chosen: Int?, row: Int) -> NSColor {
        if let chosen, palette.indices.contains(chosen) { return palette[chosen].color }
        return palette[order[row / 4 % order.count]].color
    }
    static func marker(_ chosen: Int?) -> NSColor {
        if let chosen, palette.indices.contains(chosen) { return palette[chosen].color }
        return palette[2].color
    }
}

/// A flat panel button that lights up when on.
struct PanelButton: ButtonStyle {
    var on = false
    var tint = Theme.accent
    var width: CGFloat?
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        let fill: Color = on ? tint : Theme.raised
        return c.label
            .font(.system(size: 12, weight: .medium)).lineLimit(1)
            .foregroundStyle(on ? Color.black.opacity(0.85) : Theme.text)
            .padding(.horizontal, width == nil ? 10 : 0)
            .frame(width: width, height: 26)
            .background(fill.opacity(c.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.white.opacity(0.07)))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.4)
    }
}

/// A menu dressed like the buttons beside it.
struct PanelMenu<Content: View>: View {
    let title: String, icon: String
    var on = false
    var tint = Theme.accent
    @ViewBuilder let content: () -> Content
    var body: some View {
        Menu(content: content) { Label(title, systemImage: icon).lineLimit(1) }
            .menuStyle(.borderlessButton).tint(on ? tint : Theme.text).font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 9).frame(height: 26)
            .background(on ? tint.opacity(0.3) : Theme.raised, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? tint.opacity(0.8) : Color.white.opacity(0.07)))
            .frame(maxWidth: 210).fixedSize(horizontal: false, vertical: true)
    }
}

struct Readout: View {
    let label: String, value: String
    var color = Theme.text
    var body: some View {
        HStack(spacing: 5) {
            Text(label).foregroundStyle(Theme.dim)
            Text(value).monospacedDigit().foregroundStyle(color)
        }.font(.system(size: 11, weight: .medium)).fixedSize().accessibilityElement(children: .combine)
    }
}

/// Swallows the mouse while the window is locked. AppKit, because the timeline underneath is too.
struct Shield: NSViewRepresentable {
    final class Catcher: NSView {
        override func mouseDown(with e: NSEvent) { NSSound.beep() }
        override func rightMouseDown(with e: NSEvent) {}
        override func scrollWheel(with e: NSEvent) {}
        override func magnify(with e: NSEvent) {}
        override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    }
    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ v: Catcher, context: Context) {}
}
