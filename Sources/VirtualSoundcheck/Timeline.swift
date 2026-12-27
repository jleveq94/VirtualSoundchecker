import AppKit
import SoundcheckKit
import SwiftUI

/// What part of the recording is on screen. Shared by the ruler and every track lane.
@MainActor final class TimelineModel: ObservableObject {
    @Published var start = 0.0
    /// Seconds across the visible width. nil shows the whole recording.
    @Published var zoom: Double?
    @Published private(set) var length = 0.0
    @Published private(set) var recording = false
    var follow = true

    var span: Double {
        if let zoom { return zoom }
        guard recording else { return max(length, 1) }
        // While recording, the view grows in steps instead of creeping.
        var s = 60.0
        while s < length { s *= 2 }
        return s
    }

    func update(length l: Double, recording r: Bool) {
        if r != recording { recording = r; start = 0; zoom = nil; follow = true }
        if abs(l - length) > 0.4 || !r && l != length { length = l }
    }

    /// Turns the page when the playhead runs off the edge.
    func keepVisible(_ position: Double) {
        guard follow, zoom != nil else { return }
        if position > start + span * 0.98 || position < start { start = max(0, position - span * 0.05) }
    }

    func pan(by seconds: Double) {
        guard zoom != nil else { return }
        follow = false
        start = min(max(0, start + seconds), max(0, length - span * 0.5))
    }

    func scale(by factor: Double, around t: Double) {
        let old = span, new = min(max(5, old * factor), max(length, 10))
        if new >= max(length, 10) { fit(); return }
        start = max(0, t - (t - start) * new / old)
        zoom = new
    }
    static func step(width: CGFloat, span: Double) -> Double {
        let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200]
        return steps.first { width * $0 / span >= 75 } ?? 14400
    }
    /// Zooms around the playhead when it is on screen, otherwise around the middle.
    func zoom(in closer: Bool) {
        let p = PlayheadHub.shared.position
        scale(by: closer ? 0.5 : 2, around: p >= start && p <= start + span ? p : start + span / 2)
    }
    func fit() { zoom = nil; start = 0; follow = true }
}

/// Shared geometry, playhead and mouse handling. Drawn by Core Graphics, not SwiftUI, for the same
/// reason as the meters.
class TimeNSView: NSView {
    weak var timeline: TimelineModel?
    var start = 0.0, span = 60.0
    var loop: ClosedRange<Double>?
    var onSeek: ((Double) -> Void)?
    private let head = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        head.backgroundColor = PlayheadHub.shared.color.cgColor
        head.zPosition = 10
        layer?.addSublayer(head)
        PlayheadHub.shared.add(self)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    func x(_ t: Double) -> CGFloat { bounds.width * (t - start) / span }
    func time(_ e: NSEvent) -> Double { max(0, start + convert(e.locationInWindow, from: nil).x / max(bounds.width, 1) * span) }
    func tintPlayhead(_ c: NSColor) { head.backgroundColor = c.cgColor }
    func movePlayhead(_ t: Double) { head.frame = CGRect(x: x(t).rounded(), y: 0, width: 1.5, height: bounds.height) }

    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); needsDisplay = true; movePlayhead(PlayheadHub.shared.position) }

    /// Clicking the timeline ends any typing, so the single-key shortcuts work again.
    func takeFocus() { window?.makeFirstResponder(nil) }
    override func mouseDown(with e: NSEvent) { takeFocus(); onSeek?(time(e)) }
    override func scrollWheel(with e: NSEvent) {
        if e.modifierFlags.contains(.command) { timeline?.scale(by: exp(-e.scrollingDeltaY * 0.02), around: time(e)) }
        else if abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) { timeline?.pan(by: -e.scrollingDeltaX / max(bounds.width, 1) * span) }
        else { super.scrollWheel(with: e) }
    }
    override func magnify(with e: NSEvent) { timeline?.scale(by: 1 / max(0.2, 1 + e.magnification), around: time(e)) }
}

@MainActor final class PlayheadHub {
    static let shared = PlayheadHub()
    private let views = NSHashTable<TimeNSView>.weakObjects()
    private(set) var position = 0.0
    var color = NSColor.white {
        didSet { if color != oldValue { views.allObjects.forEach { $0.tintPlayhead(color) } } }
    }
    func add(_ v: TimeNSView) { views.add(v) }
    func update(_ t: Double) {
        guard t != position else { return }
        position = t
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for v in views.allObjects where v.window != nil { v.movePlayhead(t) }
        CATransaction.commit()
    }
}

// MARK: Track lane

final class LaneNSView: TimeNSView {
    struct Look: Equatable {
        var bins = Data(), binSeconds = 0.2, color = NSColor.systemTeal, dimmed = false, recording = false
        var markers: [Marker] = [], length = 0.0, boost = 1.0, start = 0.0, span = 60.0, loop: ClosedRange<Double>?
    }
    var look = Look()

    override func draw(_ dirty: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        c.setFillColor(Theme.laneNS.cgColor)
        c.fill(bounds)
        c.setFillColor(Theme.lineNS.withAlphaComponent(0.5).cgColor)
        let step = TimelineModel.step(width: bounds.width, span: span)
        var t = (start / step).rounded(.up) * step
        while t < start + span { c.fill(CGRect(x: x(t).rounded(), y: 0, width: 1, height: bounds.height)); t += step }
        let bins = look.bins, binSeconds = look.binSeconds
        // The recorded stretch, drawn as one block in the track's colour.
        let from = max(-6, x(0)), to = min(bounds.width + 6, x(look.recording ? Double(bins.count) * binSeconds : look.length))
        if !bins.isEmpty, to > from {
            let block = CGRect(x: from, y: 1.5, width: to - from, height: bounds.height - 3)
            let shape = CGPath(roundedRect: block, cornerWidth: min(4, block.width / 2), cornerHeight: min(4, block.height / 2), transform: nil)
            c.addPath(shape)
            c.setFillColor((look.recording ? Theme.redNS : look.color).withAlphaComponent(look.dimmed ? 0.08 : look.recording ? 0.26 : 0.2).cgColor)
            c.fillPath()
            c.addPath(shape)
            c.setStrokeColor((look.recording ? Theme.redNS : look.color).withAlphaComponent(look.dimmed ? 0.15 : 0.5).cgColor)
            c.strokePath()
        }
        let middle = bounds.midY, half = bounds.height / 2 - 4
        c.setFillColor(look.color.withAlphaComponent(look.dimmed ? 0.25 : 0.95).cgColor)
        let base = bins.startIndex, perPixel = span / Double(max(bounds.width, 1)) / binSeconds
        for px in 0..<Int(bounds.width) {
            let first = Int(start / binSeconds + Double(px) * perPixel)
            guard first < bins.count else { break }
            let last = min(bins.count - 1, max(first, Int(start / binSeconds + Double(px + 1) * perPixel) - 1))
            var peak: UInt8 = 0
            for b in first...last { peak = max(peak, bins[base + b]) }
            let h = min(half, max(0.5, CGFloat(peak) / 255 * half * look.boost))
            c.fill(CGRect(x: CGFloat(px), y: middle - h, width: 1, height: h * 2))
        }
        for m in look.markers {
            c.setFillColor(Theme.marker(m.color).withAlphaComponent(0.6).cgColor)
            c.fill(CGRect(x: x(m.seconds).rounded(), y: 0, width: 1, height: bounds.height))
        }
        if let l = look.loop {
            c.setFillColor(Theme.accentNS.withAlphaComponent(0.13).cgColor)
            c.fill(CGRect(x: x(l.lowerBound), y: 0, width: x(l.upperBound) - x(l.lowerBound), height: bounds.height))
        }
    }
}

struct LaneView: NSViewRepresentable {
    @ObservedObject var timeline: TimelineModel
    var look: LaneNSView.Look
    let onSeek: (Double) -> Void

    func makeNSView(context: Context) -> LaneNSView { LaneNSView() }
    func updateNSView(_ v: LaneNSView, context: Context) {
        v.timeline = timeline; v.onSeek = onSeek
        var new = look
        new.start = timeline.start; new.span = timeline.span; new.length = timeline.length
        guard new != v.look else { return }
        v.look = new; v.start = new.start; v.span = new.span
        v.needsDisplay = true
        v.movePlayhead(PlayheadHub.shared.position)
    }
}

// MARK: Ruler

final class RulerNSView: TimeNSView {
    var markers: [Marker] = []
    var canMove = false
    var onAdd: ((Double) -> Void)?, onRename: ((Marker) -> Void)?, onDelete: ((Marker) -> Void)?, onMove: ((Marker, Double) -> Void)?
    var onLoop: ((Double, Double) -> Void)?
    private var sweep: (from: Double, to: Double, moved: Bool)?
    private var dragging: (marker: Marker, from: CGFloat, moved: Bool)?
    static let flagHeight: CGFloat = 20
    private let font = NSFont.systemFont(ofSize: 11, weight: .medium)

    private func flag(_ m: Marker) -> CGRect {
        let w = min(150, (m.name as NSString).size(withAttributes: [.font: font]).width + 12)
        return CGRect(x: x(m.seconds), y: 1, width: w, height: Self.flagHeight - 2)
    }
    /// The last drawn is on top, so it is also the first to be hit.
    private func hit(_ e: NSEvent) -> Marker? {
        let p = convert(e.locationInWindow, from: nil)
        return markers.last { flag($0).contains(p) }
    }

    override func draw(_ dirty: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        c.setFillColor(Theme.backNS.cgColor)
        c.fill(CGRect(x: 0, y: 0, width: bounds.width, height: Self.flagHeight))
        c.setFillColor(Theme.panelNS.cgColor)
        c.fill(CGRect(x: 0, y: Self.flagHeight, width: bounds.width, height: bounds.height - Self.flagHeight))
        let shown = sweep.flatMap { $0.moved ? min($0.from, $0.to)...max($0.from, $0.to) : nil } ?? loop
        if let l = shown {
            c.setFillColor(Theme.accentNS.withAlphaComponent(0.55).cgColor)
            c.fill(CGRect(x: x(l.lowerBound), y: Self.flagHeight, width: x(l.upperBound) - x(l.lowerBound), height: bounds.height - Self.flagHeight))
        }
        let step = TimelineModel.step(width: bounds.width, span: span)
        var t = (start / step).rounded(.up) * step
        while t < start + span {
            c.setFillColor(NSColor(white: 1, alpha: 0.25).cgColor)
            c.fill(CGRect(x: x(t).rounded(), y: bounds.height - 6, width: 1, height: 6))
            (clock(t) as NSString).draw(at: CGPoint(x: x(t) + 4, y: Self.flagHeight + 3),
                withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: Theme.dimNS])
            t += step
        }
        for m in markers {
            let r = flag(m)
            Theme.marker(m.color).setFill()
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
            let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
            (m.name as NSString).draw(in: r.insetBy(dx: 6, dy: 1.5), withAttributes: [.font: font, .foregroundColor: NSColor.black, .paragraphStyle: style])
        }
    }

    override func mouseDown(with e: NSEvent) {
        takeFocus()
        if let m = hit(e) {
            if e.clickCount == 2 { dragging = nil; onRename?(m) } else { dragging = (m, convert(e.locationInWindow, from: nil).x, false) }
        } else if convert(e.locationInWindow, from: nil).y < Self.flagHeight, e.clickCount == 2 { onAdd?(time(e)) }
        else { let t = time(e); sweep = (t, t, false) }      // a click seeks, a drag sets the loop
    }
    override func mouseDragged(with e: NSEvent) {
        if var s = sweep, canMove {
            s.to = time(e)
            if abs(x(s.to) - x(s.from)) > 4 { s.moved = true }
            sweep = s
            needsDisplay = true
            return
        }
        guard var d = dragging, canMove else { return }
        let dx = convert(e.locationInWindow, from: nil).x - d.from
        guard d.moved || abs(dx) > 3 else { return }
        d.moved = true
        dragging = d
        if let i = markers.firstIndex(where: { $0.id == d.marker.id }) {
            markers[i].seconds = max(0, d.marker.seconds + dx / max(bounds.width, 1) * span)
            needsDisplay = true
        }
    }
    override func mouseUp(with e: NSEvent) {
        if let s = sweep {
            sweep = nil
            needsDisplay = true
            if s.moved { onLoop?(min(s.from, s.to), max(s.from, s.to)) } else { onSeek?(s.from) }
            return
        }
        guard let d = dragging else { return }
        dragging = nil
        if d.moved, let m = markers.first(where: { $0.id == d.marker.id }) { onMove?(d.marker, m.seconds) } else { onSeek?(d.marker.seconds) }
    }
    var isDragging: Bool { dragging?.moved == true }

    override func menu(for e: NSEvent) -> NSMenu? {
        guard let m = hit(e) else { return nil }
        let menu = NSMenu()
        for (title, action) in [("Rename…", #selector(rename(_:))), ("Delete Marker", #selector(remove(_:)))] {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            i.target = self; i.representedObject = m.id
        }
        return menu
    }
    private func marker(_ s: Any?) -> Marker? { markers.first { $0.id == (s as? NSMenuItem)?.representedObject as? UUID } }
    @objc private func rename(_ s: Any?) { if let m = marker(s) { onRename?(m) } }
    @objc private func remove(_ s: Any?) { if let m = marker(s) { onDelete?(m) } }
}

struct RulerView: NSViewRepresentable {
    @ObservedObject var timeline: TimelineModel
    let markers: [Marker]
    let canMove: Bool
    let loop: ClosedRange<Double>?
    let onLoop: (Double, Double) -> Void
    let onSeek: (Double) -> Void, onAdd: (Double) -> Void
    let onRename: (Marker) -> Void, onDelete: (Marker) -> Void, onMove: (Marker, Double) -> Void

    func makeNSView(context: Context) -> RulerNSView { RulerNSView() }
    func updateNSView(_ v: RulerNSView, context: Context) {
        v.timeline = timeline; v.onSeek = onSeek; v.onAdd = onAdd; v.onRename = onRename; v.onDelete = onDelete; v.onMove = onMove
        v.onLoop = onLoop; v.loop = loop
        v.canMove = canMove; v.start = timeline.start; v.span = timeline.span
        if !v.isDragging { v.markers = markers }
        v.needsDisplay = true
        v.movePlayhead(PlayheadHub.shared.position)
    }
}
