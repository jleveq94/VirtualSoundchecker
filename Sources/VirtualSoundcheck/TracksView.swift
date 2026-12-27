import AppKit
import SoundcheckKit
import SwiftUI

/// The main window: track controls on the left, the timeline on the right.
struct TracksView: View {
    /// A track is a channel of today's patch, a track of the open recording, or usually both.
    private struct Row: Identifiable {
        var id: UUID
        var name: String
        var config: Int?
        var saved: Int?
    }
    @EnvironmentObject var model: AppModel
    @StateObject private var timeline = TimelineModel()
    @State private var showSessions = false
    @State private var renaming: Marker?
    @State private var newName = ""
    let openSetup: () -> Void
    private let headerWidth: CGFloat = 330

    private var s: Snapshot { model.snapshot }
    private var markers: [Marker] { s.take?.markers ?? s.playback?.markers ?? [] }
    private var length: Double { s.playback?.length ?? s.take?.destinations.map(\.seconds).max() ?? 0 }

    private var rows: [Row] {
        let saved: [PlaybackStatus.Track] = s.playback?.tracks ?? []
        var out: [Row] = model.config.channels.enumerated().map { i, c in
            Row(id: c.id, name: c.name, config: i, saved: saved.first { $0.channelID == c.id }?.id)
        }
        let known = Set(model.config.channels.map(\.id))
        out += saved.filter { !known.contains($0.channelID) }.map { Row(id: $0.channelID, name: $0.name, config: nil, saved: $0.id) }
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(.horizontal, 12).padding(.bottom, 8)
            Divider()
            if rows.isEmpty { empty } else { tracks }
        }
        .onChange(of: s) { new in
            timeline.update(length: new.playback?.length ?? new.take?.destinations.map(\.seconds).max() ?? 0, recording: new.take != nil)
            if new.phase == .playing || new.phase == .recording { timeline.keepVisible(PlayheadHub.shared.position) }
        }
        .onAppear { timeline.update(length: length, recording: s.take != nil) }
        .alert("Rename marker", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let m = renaming { model.engine.renameMarker(m.id, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "slider.horizontal.3").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Choose your console and add its channels to begin").font(.title3)
            Button("Open Setup", action: openSetup).controlSize(.large).keyboardShortcut(.defaultAction)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button { showSessions = true } label: { Label(s.playback?.title ?? "Open Recording", systemImage: "folder").lineLimit(1) }
                .disabled(model.isRecording)
                .popover(isPresented: $showSessions, arrowEdge: .bottom) { SessionList { showSessions = false } }
            transport
            if !model.isRecording {     // while recording, the header has this button
                Button { model.marker() } label: { Label("Marker", systemImage: "bookmark") }
                    .disabled(s.playback == nil).help("Adds a marker here (M)")
            }
            Spacer()
            if !s.muted.isEmpty || !s.soloed.isEmpty { Button("Clear M/S") { model.engine.clearSoloAndMute() }.help("Turns off every mute and solo") }
            Button(allArmed ? "Disarm All" : "Arm All") { let on = !allArmed; for i in model.config.channels.indices { model.config.channels[i].armed = on } }
                .disabled(model.isRecording || model.config.channels.isEmpty)
            Button { timeline.scale(by: 2, around: centre) } label: { Image(systemName: "minus.magnifyingglass") }.accessibilityLabel("Zoom out")
            Button { timeline.scale(by: 0.5, around: centre) } label: { Image(systemName: "plus.magnifyingglass") }.accessibilityLabel("Zoom in")
            Button("Fit") { timeline.fit() }.help("Shows the whole recording")
        }
    }
    private var allArmed: Bool { model.config.channels.allSatisfy(\.armed) }
    private var centre: Double {
        let p = PlayheadHub.shared.position
        return p >= timeline.start && p <= timeline.start + timeline.span ? p : timeline.start + timeline.span / 2
    }

    private var transport: some View {
        let playing: Bool = s.phase == .playing
        let loop = Binding<Bool>(get: { s.playback?.loop ?? false }, set: { _ in model.toggleLoop() })
        return HStack(spacing: 6) {
            Button { timeline.follow = true; model.engine.jumpMarker(forward: false) } label: { Image(systemName: "backward.end.fill") }
                .help("Previous marker (left arrow)").accessibilityLabel("Previous marker")
            Button { timeline.follow = true; model.playPause() } label: { Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 26) }
                .help("Play or pause (space)").accessibilityLabel(playing ? "Pause" : "Play")
            Button { timeline.follow = true; model.engine.jumpMarker(forward: true) } label: { Image(systemName: "forward.end.fill") }
                .help("Next marker (right arrow)").accessibilityLabel("Next marker")
            Toggle(isOn: loop) { Image(systemName: "repeat") }.toggleStyle(.button)
                .help("Loops between the markers around the playhead (L)").accessibilityLabel("Loop")
            if let p = s.playback { Text(verbatim: "\(clock(p.position)) / \(clock(p.length))").monospacedDigit().padding(.leading, 4) }
        }.disabled(s.playback == nil)
    }

    // MARK: Tracks

    private var tracks: some View {
        let wave = model.waveform
        let times = markers.map(\.seconds)
        let solo: Bool = !s.soloed.isEmpty
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack { Text("\(model.config.channels.filter(\.armed).count) armed").font(.caption).foregroundStyle(.secondary); Spacer() }
                    .padding(.leading, 12).frame(width: headerWidth)
                RulerView(timeline: timeline, markers: markers, canMove: s.playback != nil, onSeek: seek,
                          onAdd: { model.addMarker(at: $0) }, onRename: { newName = $0.name; renaming = $0 },
                          onDelete: { model.engine.deleteMarker($0.id) }, onMove: { model.engine.moveMarker($0.id, to: $1) })
            }.frame(height: 40)
            Divider()
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                        HStack(spacing: 0) {
                            header(r, hue: hue(i)).frame(width: headerWidth)
                            LaneView(timeline: timeline, bins: wave?.channels[r.id] ?? Data(), binSeconds: wave?.binSeconds ?? 0.2, markers: times, hue: hue(i),
                                     dimmed: s.playback != nil && (s.muted.contains(r.id) || solo && !s.soloed.contains(r.id)), onSeek: seek)
                        }.frame(height: 46)
                    }
                }
            }.scrollIndicators(.never)      // a visible scroller would narrow the lanes and misalign the ruler
        }
    }
    private func hue(_ i: Int) -> Double { (0.52 + Double(i / 4) * 0.13).truncatingRemainder(dividingBy: 1) }
    private func seek(_ t: Double) { if s.playback != nil { timeline.follow = true; model.engine.seek(to: t) } }

    private func header(_ r: Row, hue: Double) -> some View {
        let armed: Bool = r.config.map { model.config.channels[$0].armed } ?? false
        let muted: Bool = s.muted.contains(r.id), soloed: Bool = s.soloed.contains(r.id)
        return HStack(spacing: 7) {
            Rectangle().fill(Color(hue: hue, saturation: 0.55, brightness: 0.9)).frame(width: 4)
            VStack(alignment: .leading, spacing: 5) {
                Text(r.name).fontWeight(.medium).lineLimit(1)
                MeterView(index: (s.phase == .playing ? r.saved : r.config) ?? -1, playback: s.phase == .playing).frame(height: 7)
            }
            TrackButton(letter: "R", name: "Record \(r.name)", on: armed, color: .red) {
                if !model.isRecording, let i = r.config, model.config.channels.indices.contains(i) { model.config.channels[i].armed.toggle() }
            }.disabled(r.config == nil).allowsHitTesting(!model.isRecording).help("Arm: include this track when recording")
            TrackButton(letter: "S", name: "Solo \(r.name)", on: soloed, color: .yellow) {
                model.engine.setSolo(!soloed, channel: r.id, only: NSEvent.modifierFlags.contains(.command))
            }.help("Solo in playback. Command-click for only this track. Recording is not affected.")
            TrackButton(letter: "M", name: "Mute \(r.name)", on: muted, color: .orange) { model.engine.setMuted(!muted, channel: r.id) }
                .help("Mute in playback. Recording is not affected.")
        }.padding(.trailing, 8).background(Color.white.opacity(0.05))
    }
}

struct TrackButton: View {
    let letter: String, name: String, on: Bool, color: Color
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(letter).font(.system(size: 12, weight: .bold)).foregroundStyle(on ? (color == .red ? Color.white : Color.black) : Color.secondary)
                .frame(width: 26, height: 26).background(on ? color : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(name).accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct SessionList: View {
    @EnvironmentObject var model: AppModel
    let close: () -> Void
    private var finished: [SavedSession] { model.sessions.filter { $0.info.status != .recording } }

    var body: some View {
        Group {
            if finished.isEmpty { Text("Your recordings will appear here").foregroundStyle(.secondary).padding(30) }
            else { ScrollView { LazyVStack(spacing: 3) { ForEach(finished) { row($0) } }.padding(10) }.frame(height: 360) }
        }.frame(width: 360).onAppear { model.refreshSessions() }
    }

    private func row(_ s: SavedSession) -> some View {
        let on: Bool = model.snapshot.playback?.folder.path == s.folder.path
        let fill: Color = on ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.05)
        return Button { model.load(s); close() } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(s.info.title).fontWeight(.medium).lineLimit(1)
                    Spacer()
                    Text(clock(s.info.duration)).monospacedDigit().foregroundStyle(.secondary)
                }
                Text(caption(s)).font(.caption).foregroundStyle(.secondary)
            }
            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([s.folder]) } }
    }

    private func caption(_ s: SavedSession) -> String {
        var t = "\(s.info.startDate.formatted(date: .abbreviated, time: .shortened)), \(s.info.tracks.count) tracks"
        if s.info.role == .backup { t += ", backup copy" }
        if s.info.status == .recovered { t += ", recovered" }
        if s.info.status == .incomplete { t += ", cut short" }
        return t
    }
}
