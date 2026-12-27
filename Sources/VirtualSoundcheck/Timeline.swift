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
    func fit() { zoom = nil; start = 0; follow = true }
}

/// Shared geometry, playhead and mouse handling. Drawn by Core Graphics, not SwiftUI, for the same
/// reason as the meters.
class TimeNSView: NSView {
    weak var timeline: TimelineModel?
    var start = 0.0, span = 60.0
    var onSeek: ((Double) -> Void)?
    private let head = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        head.backgroundColor = NSColor.white.cgColor
        head.zPosition = 10
        layer?.addSublayer(head)
        PlayheadHub.shared.add(self)
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    func x(_ t: Double) -> CGFloat { bounds.width * (t - start) / span }
    func time(_ e: NSEvent) -> Double { max(0, start + convert(e.locationInWindow, from: nil).x / max(bounds.width, 1) * span) }
    func movePlayhead(_ t: Double) { head.frame = CGRect(x: x(t).rounded(), y: 0, width: 1.5, height: bounds.height) }

    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); needsDisplay = true; movePlayhead(PlayheadHub.shared.position) }

    override func mouseDown(with e: NSEvent) { onSeek?(time(e)) }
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
    var bins = Data(), binSeconds = 0.2, color = NSColor.systemTeal, dimmed = false
    var markers: [Double] = []

    override func draw(_ dirty: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        c.setFillColor(NSColor(white: 1, alpha: 0.035).cgColor)
        c.fill(bounds)
        let middle = bounds.midY, half = bounds.height / 2 - 3
        c.setFillColor(color.withAlphaComponent(dimmed ? 0.25 : 0.85).cgColor)
        let base = bins.startIndex, perPixel = span / Double(max(bounds.width, 1)) / binSeconds
        for px in 0..<Int(bounds.width) {
            let first = Int(start / binSeconds + Double(px) * perPixel)
            guard first < bins.count else { break }
            let last = min(bins.count - 1, max(first, Int(start / binSeconds + Double(px + 1) * perPixel) - 1))
            var peak: UInt8 = 0
            for b in first...last { peak = max(peak, bins[base + b]) }
            let h = max(0.5, CGFloat(peak) / 255 * half)
            c.fill(CGRect(x: CGFloat(px), y: middle - h, width: 1, height: h * 2))
        }
        c.setFillColor(NSColor.systemYellow.withAlphaComponent(0.55).cgColor)
        for m in markers { c.fill(CGRect(x: x(m).rounded(), y: 0, width: 1, height: bounds.height)) }
    }
}

struct LaneView: NSViewRepresentable {
    @ObservedObject var timeline: TimelineModel
    let bins: Data
    let binSeconds: Double
    let markers: [Double]
    let hue: Double
    let dimmed: Bool
    let onSeek: (Double) -> Void

    func makeNSView(context: Context) -> LaneNSView { LaneNSView() }
    func updateNSView(_ v: LaneNSView, context: Context) {
        let changed = v.bins != bins || v.start != timeline.start || v.span != timeline.span || v.markers != markers || v.dimmed != dimmed || v.binSeconds != binSeconds
        v.timeline = timeline; v.onSeek = onSeek
        v.color = NSColor(hue: hue, saturation: 0.55, brightness: 0.9, alpha: 1)
        guard changed else { return }
        v.bins = bins; v.binSeconds = binSeconds; v.start = timeline.start; v.span = timeline.span; v.markers = markers; v.dimmed = dimmed
        v.needsDisplay = true
        v.movePlayhead(PlayheadHub.shared.position)
    }
}

// MARK: Ruler

final class RulerNSView: TimeNSView {
    var markers: [Marker] = []
    var canMove = false
    var onAdd: ((Double) -> Void)?, onRename: ((Marker) -> Void)?, onDelete: ((Marker) -> Void)?, onMove: ((Marker, Double) -> Void)?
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
        c.setFillColor(NSColor(white: 1, alpha: 0.05).cgColor)
        c.fill(CGRect(x: 0, y: 0, width: bounds.width, height: Self.flagHeight))
        let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200]
        let step = steps.first { bounds.width * $0 / span >= 75 } ?? 14400
        var t = (start / step).rounded(.up) * step
        while t < start + span {
            c.setFillColor(NSColor(white: 1, alpha: 0.25).cgColor)
            c.fill(CGRect(x: x(t).rounded(), y: bounds.height - 6, width: 1, height: 6))
            (clock(t) as NSString).draw(at: CGPoint(x: x(t) + 4, y: Self.flagHeight + 3),
                withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor])
            t += step
        }
        for m in markers {
            let r = flag(m)
            NSColor.systemYellow.setFill()
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
            let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
            (m.name as NSString).draw(in: r.insetBy(dx: 6, dy: 1.5), withAttributes: [.font: font, .foregroundColor: NSColor.black, .paragraphStyle: style])
        }
    }

    override func mouseDown(with e: NSEvent) {
        if let m = hit(e) {
            if e.clickCount == 2 { dragging = nil; onRename?(m) } else { dragging = (m, convert(e.locationInWindow, from: nil).x, false) }
        } else if convert(e.locationInWindow, from: nil).y < Self.flagHeight, e.clickCount == 2 { onAdd?(time(e)) }
        else { onSeek?(time(e)) }
    }
    override func mouseDragged(with e: NSEvent) {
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
    let onSeek: (Double) -> Void, onAdd: (Double) -> Void
    let onRename: (Marker) -> Void, onDelete: (Marker) -> Void, onMove: (Marker, Double) -> Void

    func makeNSView(context: Context) -> RulerNSView { RulerNSView() }
    func updateNSView(_ v: RulerNSView, context: Context) {
        v.timeline = timeline; v.onSeek = onSeek; v.onAdd = onAdd; v.onRename = onRename; v.onDelete = onDelete; v.onMove = onMove
        v.canMove = canMove; v.start = timeline.start; v.span = timeline.span
        if !v.isDragging { v.markers = markers }
        v.needsDisplay = true
        v.movePlayhead(PlayheadHub.shared.position)
    }
}
