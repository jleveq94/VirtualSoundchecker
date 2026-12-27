import AppKit
import SoundcheckKit
import SwiftUI

/// Pushes levels straight into the visible meters. SwiftUI never sees them: redrawing 64 rows
/// 20 times a second would waste the processor time and graphics memory that recording needs spare.
@MainActor final class MeterHub {
    static let shared = MeterHub()
    private let views = NSHashTable<MeterNSView>.weakObjects()
    func add(_ v: MeterNSView) { views.add(v) }
    func update(_ l: Levels) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for v in views.allObjects where v.window != nil { v.show(l) }
        CATransaction.commit()
    }
}

final class MeterNSView: NSView {
    var index = 0
    var playback = false
    private let track = CALayer(), bar = CAGradientLayer(), reveal = CALayer(), dot = CALayer()
    private var fraction = -1.0
    private var clipped = false
    private var decibels = -100.0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        track.backgroundColor = NSColor(white: 1, alpha: 0.08).cgColor
        track.cornerRadius = 3
        bar.colors = [NSColor.systemGreen, .systemGreen, .systemYellow, .systemOrange, .systemRed].map(\.cgColor)
        bar.locations = [0, 0.68, 0.8, 0.92, 1]
        bar.startPoint = CGPoint(x: 0, y: 0.5)
        bar.endPoint = CGPoint(x: 1, y: 0.5)
        bar.cornerRadius = 3
        reveal.backgroundColor = NSColor.black.cgColor
        bar.mask = reveal
        dot.cornerRadius = 4.5
        [track, bar, dot].forEach { layer?.addSublayer($0) }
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
        let room = playback ? 0.0 : 15.0
        track.frame = CGRect(x: 0, y: 0, width: max(0, bounds.width - room), height: bounds.height)
        bar.frame = track.frame
        dot.frame = CGRect(x: bounds.width - 9, y: (bounds.height - 9) / 2, width: 9, height: 9)
        dot.isHidden = playback
        apply()
        CATransaction.commit()
    }

    private func apply() {
        reveal.frame = CGRect(x: 0, y: 0, width: bar.bounds.width * max(0, fraction), height: bar.bounds.height)
        dot.backgroundColor = clipped ? NSColor.systemRed.cgColor : NSColor(white: 1, alpha: 0.1).cgColor
    }

    func show(_ l: Levels) {
        let source = playback ? l.playback : l.inputs
        let v = source.indices.contains(index) ? source[index] : 0
        decibels = v > 0.00001 ? 20 * log10(Double(v)) : -100
        let f = max(0, min(1, (decibels + 60) / 60))
        let c = !playback && l.clipped.indices.contains(index) && l.clipped[index]
        guard f != fraction || c != clipped else { return }
        fraction = f
        clipped = c
        toolTip = c ? "This input clipped" : nil
        apply()
    }

    override func accessibilityValue() -> Any? { decibels <= -60 ? "No signal" : "\(Int(decibels)) dB" + (clipped ? ", clipped" : "") }
}

struct MeterView: NSViewRepresentable {
    let index: Int
    let playback: Bool
    func makeNSView(context: Context) -> MeterNSView { let v = MeterNSView(); updateNSView(v, context: context); return v }
    func updateNSView(_ v: MeterNSView, context: Context) { v.index = index; v.playback = playback }
}
