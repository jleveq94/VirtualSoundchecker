import AppKit
import SoundcheckKit
import SwiftUI

/// One place for every colour and shared control, so the whole app reads as a single instrument.
enum Theme {
    static func ns(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
    // Neutral greys, so the only colours on screen are the ones that carry meaning. Red belongs to recording.
    static let backNS = ns(0x0C0D0E), laneNS = ns(0x131415), panelNS = ns(0x1A1B1D), raisedNS = ns(0x292B2E), lineNS = ns(0x2E3033)
    static let dimNS = ns(0x92959B), accentNS = ns(0x4A9EFF), redNS = ns(0xE5433B), greenNS = ns(0x4DB87C), amberNS = ns(0xE3B04B)
    static let lane = Color(nsColor: laneNS)
    static let back = Color(nsColor: backNS), panel = Color(nsColor: panelNS), raised = Color(nsColor: raisedNS), line = Color(nsColor: lineNS)
    static let text = Color(nsColor: ns(0xEDEEF0)), dim = Color(nsColor: dimNS)
    static let accent = Color(nsColor: accentNS), red = Color(nsColor: redNS), green = Color(nsColor: greenNS), amber = Color(nsColor: amberNS)

    /// Shared by tracks and markers.
    static let palette: [(name: String, color: NSColor)] = [
        ("Red", ns(0xD26A63)), ("Orange", ns(0xD08C5B)), ("Yellow", ns(0xDDB953)), ("Lime", ns(0x9CB266)),
        ("Green", ns(0x67AC84)), ("Teal", ns(0x55A69D)), ("Sky", ns(0x629FC2)), ("Blue", ns(0x6F8FCB)),
        ("Violet", ns(0x8D85CC)), ("Purple", ns(0xA57DBF)), ("Pink", ns(0xC67EA2)), ("Grey", ns(0x8D9299)),
    ]
    /// Unless chosen, the colour says what kind of source this is.
    static func track(_ chosen: Int?, name: String) -> NSColor {
        if let chosen, palette.indices.contains(chosen) { return palette[chosen].color }
        switch Instrument(name: name) {
        case .drums: return palette[7].color
        case .bass: return palette[1].color
        case .guitar: return palette[4].color
        case .keys: return palette[8].color
        case .vocals: return palette[10].color
        case .speech: return palette[5].color
        case .ambience: return palette[3].color
        case .tracks, .other: return palette[11].color
        }
    }
    static func marker(_ chosen: Int?) -> NSColor {
        if let chosen, palette.indices.contains(chosen) { return palette[chosen].color }
        return palette[2].color
    }
}

/// A flat button that brightens under the pointer. `bare` ones have no fill until then.
struct PanelButton: ButtonStyle {
    var on = false
    var tint = Theme.accent
    var width: CGFloat?
    var bare = false
    func makeBody(configuration c: Configuration) -> some View { Face(style: self, configuration: c) }

    private struct Face: View {
        let style: PanelButton, configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false
        var body: some View {
            let rest: Double = style.bare ? 0 : 0.07
            let lift: Double = configuration.isPressed ? 0.18 : hover && enabled ? 0.12 : rest
            return configuration.label
                .font(.system(size: 12, weight: .medium)).lineLimit(1)
                .foregroundStyle(style.on ? Color.black.opacity(0.85) : Theme.text)
                .padding(.horizontal, style.width == nil ? 10 : 0)
                .frame(width: style.width, height: style.bare ? 20 : 24)
                .background(style.on ? style.tint : Color.white.opacity(lift), in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.35)
                .onHover { hover = $0 }
        }
    }
}

/// A menu dressed like the buttons beside it.
struct PanelMenu<Content: View>: View {
    let title: String
    var on = false
    var tint = Theme.accent
    @ViewBuilder let content: () -> Content
    var body: some View {
        Menu(content: content) { Text(title).lineLimit(1) }
            .menuStyle(.borderlessButton).tint(on ? tint : Theme.text).font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 9).frame(height: 24)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}

extension View {
    /// The shape of every place to type or choose.
    func well() -> some View {
        textFieldStyle(.plain).font(.system(size: 12)).padding(.horizontal, 8).frame(height: 24)
            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 4))
    }
}

struct Hairline: View {
    var vertical = false
    var body: some View { Rectangle().fill(Theme.line).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1) }
}

/// The logo's mark: a record bar, then levels that narrow into a play button.
struct Mark: View {
    var size: CGFloat = 64
    var body: some View {
        HStack(spacing: size * 0.09) {
            ForEach(0..<4, id: \.self) { (i: Int) in
                Capsule().fill(i == 0 ? Theme.red : Theme.text).frame(width: size * 0.16, height: size * (1 - 0.227 * CGFloat(i)))
            }
        }.frame(height: size).accessibilityHidden(true)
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
