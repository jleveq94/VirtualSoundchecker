import AppKit
import SoundcheckKit
import SwiftUI

/// Pushes levels straight into the visible meters. SwiftUI never sees them: redrawing 64 rows
/// 20 times a second would waste the processor time and graphics memory that recording needs spare.
@MainActor protocol LevelDisplay: AnyObject { func show(_ l: Levels) }

@MainActor final class MeterHub {
    static let shared = MeterHub()
    private let views = NSHashTable<NSView>.weakObjects()
    func add(_ v: NSView & LevelDisplay) { views.add(v) }
    func update(_ l: Levels) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for v in views.allObjects where v.window != nil { (v as? LevelDisplay)?.show(l) }
        CATransaction.commit()
    }
}

/// One bar with a peak line that holds for a moment.
@MainActor final class LevelBar {
    let root = CALayer()
    private let bar = CAGradientLayer(), reveal = CALayer(), line = CALayer(), clip = CALayer()
    private let vertical: Bool
    private var fraction = 0.0, held = 0.0, heldAt = 0.0
    private(set) var clipped = false
    private(set) var decibels = -100.0

    init(vertical: Bool) {
        self.vertical = vertical
        root.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        root.cornerRadius = vertical ? 1 : 2
        root.masksToBounds = true
        bar.colors = [Theme.greenNS, Theme.greenNS, Theme.amberNS, Theme.redNS].map(\.cgColor)
        bar.locations = [0, 0.66, 0.85, 1]
        bar.startPoint = CGPoint(x: 0, y: vertical ? 0 : 0.5)
        bar.endPoint = vertical ? CGPoint(x: 0, y: 1) : CGPoint(x: 1, y: 0.5)
        reveal.backgroundColor = NSColor.black.cgColor
        bar.mask = reveal
        clip.backgroundColor = Theme.redNS.cgColor
        clip.isHidden = true
        [bar, line, clip].forEach { root.addSublayer($0) }
    }

    func layout(_ r: CGRect) {
        root.frame = r
        bar.frame = root.bounds
        clip.frame = vertical ? CGRect(x: 0, y: r.height - 4, width: r.width, height: 4) : CGRect(x: r.width - 6, y: 0, width: 6, height: r.height)
        apply()
    }

    private func apply() {
        let b = root.bounds
        reveal.frame = vertical ? CGRect(x: 0, y: 0, width: b.width, height: b.height * fraction) : CGRect(x: 0, y: 0, width: b.width * fraction, height: b.height)
        line.frame = vertical ? CGRect(x: 0, y: max(0, b.height * held - 1.5), width: b.width, height: 1.5) : CGRect(x: max(0, b.width * held - 1.5), y: 0, width: 1.5, height: b.height)
        line.backgroundColor = (held > 0.95 ? Theme.redNS : held > 0.8 ? Theme.amberNS : Theme.greenNS).cgColor
        line.isHidden = held <= 0.01
        clip.isHidden = !clipped
    }

    func show(_ peak: Float, clipped c: Bool) {
        decibels = peak > 0.00001 ? 20 * log10(Double(peak)) : -100
        let f = max(0, min(1, (decibels + 60) / 60)), now = CACurrentMediaTime()
        var h = held
        if f >= held { h = f; heldAt = now } else if now - heldAt > 1.5 { h = f; heldAt = now }
        guard f != fraction || c != clipped || h != held else { return }
        fraction = f; held = h; clipped = c
        apply()
    }
    var spoken: String { decibels <= -60 ? "No signal" : "\(Int(decibels)) dB" + (clipped ? ", clipped" : "") }
}

private extension Levels {
    func level(_ i: Int, playback p: Bool) -> (Float, Bool) {
        let source = p ? playback : inputs
        return (source.indices.contains(i) ? source[i] : 0, !p && clipped.indices.contains(i) && clipped[i])
    }
}

final class MeterNSView: NSView, LevelDisplay {
    var index = 0
    var playback = false
    private let bar = LevelBar(vertical: false)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(bar.root)
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel("Level")
        MeterHub.shared.add(self)
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bar.layout(bounds)
        CATransaction.commit()
    }
    func show(_ l: Levels) {
        let v = l.level(index, playback: playback)
        bar.show(v.0, clipped: v.1)
        let tip = v.1 ? "This input clipped" : nil
        if toolTip != tip { toolTip = tip }
    }
    override func accessibilityValue() -> Any? { bar.spoken }
}

struct MeterView: NSViewRepresentable {
    let index: Int
    let playback: Bool
    func makeNSView(context: Context) -> MeterNSView { let v = MeterNSView(); updateNSView(v, context: context); return v }
    func updateNSView(_ v: MeterNSView, context: Context) { v.index = index; v.playback = playback }
}

// MARK: Meter bridge

struct BridgeItem: Equatable { var index: Int; var name: String; var color: NSColor }

/// Every channel at once, always sized to fit the window.
final class BridgeNSView: NSView, LevelDisplay, NSViewToolTipOwner {
    private var items: [BridgeItem] = []
    private var playback = false
    private var bars: [LevelBar] = [], tabs: [CALayer] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Meter bridge")
        MeterHub.shared.add(self)
    }
    required init?(coder: NSCoder) { nil }

    func set(_ new: [BridgeItem], playback p: Bool) {
        guard new != items || p != playback else { return }
        if new.count != items.count {
            (bars.map(\.root) + tabs).forEach { $0.removeFromSuperlayer() }
            bars = new.map { _ in LevelBar(vertical: true) }
            tabs = new.map { _ in CALayer() }
            (bars.map(\.root) + tabs).forEach { layer?.addSublayer($0) }
        }
        items = new; playback = p
        needsLayout = true
        needsDisplay = true
    }

    private func column(_ i: Int) -> CGRect {
        let pitch = min(30, bounds.width / CGFloat(max(1, items.count)))
        return CGRect(x: (CGFloat(i) * pitch).rounded(), y: 0, width: max(2, ((CGFloat(i + 1) * pitch).rounded() - (CGFloat(i) * pitch).rounded()) - (pitch > 7 ? 2 : 1)), height: bounds.height)
    }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        removeAllToolTips()
        for i in items.indices {
            let c = column(i)
            let w = min(12, c.width)
            bars[i].layout(CGRect(x: (c.midX - w / 2).rounded(), y: 5, width: w, height: max(0, bounds.height - 19)))
            tabs[i].frame = CGRect(x: c.minX, y: 0, width: c.width, height: 3)
            tabs[i].backgroundColor = items[i].color.cgColor
            addToolTip(c, owner: self, userData: nil)
        }
        CATransaction.commit()
        needsDisplay = true
    }
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        items.indices.first { column($0).insetBy(dx: -1, dy: 0).contains(point) }.map { items[$0].name } ?? ""
    }
    override func draw(_ dirty: NSRect) {
        guard !items.isEmpty else { return }
        let w = column(0).width, every = w >= 14 ? 1 : w >= 7 ? 2 : 4
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium), .foregroundColor: Theme.dimNS]
        for i in items.indices where i == 0 || (i + 1) % every == 0 {
            let s = "\(i + 1)" as NSString, size = s.size(withAttributes: a)
            s.draw(at: CGPoint(x: column(i).midX - size.width / 2, y: bounds.height - 12), withAttributes: a)
        }
    }
    func show(_ l: Levels) {
        for (i, b) in bars.enumerated() { let v = l.level(items[i].index, playback: playback); b.show(v.0, clipped: v.1) }
    }
    override func accessibilityValue() -> Any? { "\(bars.filter { $0.decibels > -60 }.count) of \(bars.count) channels have signal" }
}

struct BridgeView: NSViewRepresentable {
    let items: [BridgeItem]
    let playback: Bool
    func makeNSView(context: Context) -> BridgeNSView { BridgeNSView() }
    func updateNSView(_ v: BridgeNSView, context: Context) { v.set(items, playback: playback) }
}
