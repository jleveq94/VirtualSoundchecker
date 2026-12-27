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
        var color: NSColor
    }
    enum Height: String, CaseIterable { case small = "Small", medium = "Medium", large = "Large", fit = "Fit to window" }

    @EnvironmentObject var model: AppModel
    @ObservedObject var timeline: TimelineModel
    @AppStorage("trackHeight") private var height = Height.medium
    @AppStorage("showBridge") private var showBridge = true
    @AppStorage("showMarkers") private var showMarkers = true
    @AppStorage("waveBoost") private var boost = 1.0
    @State private var showSessions = false
    @State private var showExport = false
    @State private var renamingMarker: Marker?
    @State private var newName = ""
    let openSetup: () -> Void
    private let headerWidth: CGFloat = 310

    private var s: Snapshot { model.snapshot }
    private var markers: [Marker] { s.take?.markers ?? s.playback?.markers ?? [] }
    private var loop: ClosedRange<Double>? { s.playback.flatMap { $0.loop && $0.loopEnd > $0.loopStart ? $0.loopStart...$0.loopEnd : nil } }

    private var rows: [Row] {
        let saved: [PlaybackStatus.Track] = s.playback?.tracks ?? []
        var out: [Row] = model.config.channels.enumerated().map { i, c in
            Row(id: c.id, name: c.name, config: i, saved: saved.first { $0.channelID == c.id }?.id, color: Theme.track(c.color, row: i))
        }
        let known = Set(model.config.channels.map(\.id))
        for t in saved where !known.contains(t.channelID) {
            out.append(Row(id: t.channelID, name: t.name, config: nil, saved: t.id, color: Theme.track(nil, row: out.count)))
        }
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(.horizontal, 12).frame(height: 42).background(Theme.panel)
            if rows.isEmpty { empty } else {
                if showBridge { bridge }
                HStack(spacing: 0) {
                    tracks
                    if showMarkers { MarkerPanel(markers: markers, live: s.take != nil).frame(width: 264) }
                }
            }
        }
        .onChange(of: s) { refresh($0) }
        .onAppear { refresh(s) }
        .alert("Rename marker", isPresented: Binding(get: { renamingMarker != nil }, set: { if !$0 { renamingMarker = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let m = renamingMarker { model.engine.renameMarker(m.id, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func refresh(_ new: Snapshot) {
        timeline.update(length: new.playback?.length ?? new.take?.destinations.map(\.seconds).max() ?? 0, recording: new.take != nil)
        if new.phase == .playing || new.phase == .recording { timeline.keepVisible(PlayheadHub.shared.position) }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "slider.horizontal.3").font(.system(size: 44)).foregroundStyle(Theme.dim)
            Text("Choose your console and add its channels to begin").font(.title3)
            Button("Open Setup", action: openSetup).controlSize(.large).keyboardShortcut(.defaultAction)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button { showSessions = true } label: { Label(short(s.playback?.title ?? "Open Recording"), systemImage: "folder.fill").lineLimit(1) }
                .buttonStyle(PanelButton()).disabled(model.isRecording)
                .popover(isPresented: $showSessions, arrowEdge: .bottom) { SessionList { showSessions = false } }
            OutputMenu()
            if model.config.stereoMix { masterFader }
            exportButton
            Spacer(minLength: 4)
            if !s.muted.isEmpty || !s.soloed.isEmpty {
                Button("Clear M/S") { model.engine.clearSoloAndMute() }.buttonStyle(PanelButton(on: true, tint: Theme.amber)).help("Turns off every mute and solo")
            }
            Button(allArmed ? "Disarm All" : "Arm All") { let on = !allArmed; for i in model.config.channels.indices { model.config.channels[i].armed = on } }
                .buttonStyle(PanelButton()).disabled(model.isRecording || model.config.channels.isEmpty)
            viewControls
        }
    }
    private var allArmed: Bool { model.config.channels.allSatisfy(\.armed) }

    private var masterFader: some View {
        HStack(spacing: 6) {
            Slider(value: $model.config.mixLevel, in: Channel.silence...6).controlSize(.mini).frame(width: 70).accessibilityLabel("Stereo mix level")
            Text(decibels(model.config.mixLevel)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.dim).frame(width: 48, alignment: .leading)
                .onTapGesture(count: 2) { model.config.mixLevel = 0 }.help("Double-click for 0 dB")
        }
    }

    @ViewBuilder private var exportButton: some View {
        if let e = s.export {
            HStack(spacing: 8) {
                ProgressView(value: e.fraction).frame(width: 90)
                Text("\(Int(e.fraction * 100))%").font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.dim)
                Button("Cancel") { model.engine.cancelExport() }.buttonStyle(PanelButton())
            }
        } else {
            Button { showExport = true } label: { Label("Export", systemImage: "square.and.arrow.up") }
                .buttonStyle(PanelButton()).disabled(s.playback == nil)
                .popover(isPresented: $showExport, arrowEdge: .bottom) { ExportPanel(hasLoop: loop != nil, songs: markers.count) { showExport = false } }
        }
    }

    private func loopReadout(_ l: ClosedRange<Double>) -> some View {
        HStack(spacing: 10) {
            Readout(label: "In", value: clock(l.lowerBound), color: Theme.accent)
            Readout(label: "Out", value: clock(l.upperBound), color: Theme.accent)
            Readout(label: "Len", value: clock(l.upperBound - l.lowerBound), color: Theme.accent)
        }
    }

    private var viewControls: some View {
        HStack(spacing: 4) {
            Menu {
                Picker("Track height", selection: $height) { ForEach(Height.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.inline)
                Picker("Waveform size", selection: $boost) {
                    ForEach([1.0, 1.5, 2.0, 3.0], id: \.self) { (b: Double) in Text(verbatim: String(format: "%g×", b)).tag(b) }
                }.pickerStyle(.inline)
            } label: { Label("View", systemImage: "rectangle.split.1x2") }
                .menuStyle(.borderlessButton).tint(Theme.text).font(.system(size: 12, weight: .medium)).fixedSize().padding(.horizontal, 6)
            icon("chart.bar.fill", "Meter bridge", on: showBridge) { showBridge.toggle() }
            icon("list.bullet", "Marker list", on: showMarkers) { showMarkers.toggle() }
            icon("minus.magnifyingglass", "Zoom out (G)") { timeline.zoom(in: false) }
            icon("plus.magnifyingglass", "Zoom in (H)") { timeline.zoom(in: true) }
            icon("arrow.left.and.right", "Show the whole recording (E)") { timeline.fit() }
        }
    }
    private func icon(_ name: String, _ help: String, on: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).foregroundStyle(on ? Theme.accent : Theme.text) }
            .buttonStyle(PanelButton(width: 30)).help(help).accessibilityLabel(help).accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Tracks

    private var bridge: some View {
        let playing: Bool = s.phase == .playing
        let items: [BridgeItem] = rows.compactMap { r in (playing ? r.saved : r.config).map { BridgeItem(index: $0, name: r.name, color: r.color) } }
        return BridgeView(items: items, playback: playing).frame(height: 62).padding(.horizontal, 12).padding(.vertical, 6).background(Theme.back)
    }

    private var tracks: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Group { if let l = loop { loopReadout(l) } else { Text(armedText).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.dim) } }
                    .padding(.leading, 12).frame(width: headerWidth, alignment: .leading).frame(maxHeight: .infinity).background(Theme.panel)
                RulerView(timeline: timeline, markers: markers, canMove: s.playback != nil, loop: loop, onLoop: { model.setLoop($0, $1) }, onSeek: { model.seek($0) },
                          onAdd: { model.addMarker(at: $0) }, onRename: { newName = $0.name; renamingMarker = $0 },
                          onDelete: { model.engine.deleteMarker($0.id) }, onMove: { model.engine.moveMarker($0.id, to: $1) })
            }.frame(height: 40)
            GeometryReader { g in lanes(rowHeight(g.size.height)) }
        }
    }
    private var armedText: String {
        let n = model.config.channels.filter(model.config.records).count
        return model.config.recordEverything ? "All \(n) channels will record" : "\(n) of \(model.config.channels.count) armed"
    }
    private func rowHeight(_ room: CGFloat) -> CGFloat {
        switch height {
        case .small: 32
        case .medium: model.config.stereoMix ? 66 : 48
        case .large: 92
        case .fit: max(24, min(120, (room / CGFloat(max(1, rows.count))).rounded(.down) - 1))
        }
    }

    private func lanes(_ h: CGFloat) -> some View {
        let solo: Bool = !s.soloed.isEmpty
        return ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(rows) { r in
                    HStack(spacing: 0) {
                        TrackHeader(id: r.id, name: r.name, config: r.config, saved: r.saved, color: r.color, height: h).frame(width: headerWidth)
                        LaneView(timeline: timeline, look: look(r, solo: solo)) { model.seek($0) }
                    }.frame(height: h)
                }
            }
        }.scrollIndicators(.never)      // a visible scroller would narrow the lanes and misalign the ruler
    }
    private func look(_ r: Row, solo: Bool) -> LaneNSView.Look {
        let wave = model.waveform
        var l = LaneNSView.Look()
        l.bins = wave?.channels[r.id] ?? Data()
        l.binSeconds = wave?.binSeconds ?? 0.2
        l.color = r.color
        l.recording = s.take != nil
        l.dimmed = s.playback != nil && (s.muted.contains(r.id) || solo && !s.soloed.contains(r.id))
        l.markers = markers
        l.boost = boost
        l.loop = loop
        return l
    }
}

/// Keeps toolbars in place whatever things are called.
func short(_ s: String) -> String { s.count > 20 ? String(s.prefix(19)) + "…" : s }
func decibels(_ v: Double) -> String { v <= Channel.silence ? "Off" : String(format: "%+.1f dB", v) }

// MARK: Track header

struct TrackHeader: View {
    @EnvironmentObject var model: AppModel
    let id: UUID, name: String, config: Int?, saved: Int?, color: NSColor, height: CGFloat
    @State private var editing = false
    @State private var text = ""
    @State private var target = false
    @FocusState private var focused: Bool

    private var s: Snapshot { model.snapshot }
    private var channel: Channel? { config.flatMap { model.config.channels.indices.contains($0) ? model.config.channels[$0] : nil } }
    private var playing: Bool { s.phase == .playing }

    var body: some View {
        HStack(spacing: 8) {
            Text(channel?.input.map(String.init) ?? "–").font(.system(size: 11, weight: .bold).monospacedDigit())
                .foregroundStyle(Color.black.opacity(0.75)).frame(width: 30).frame(maxHeight: .infinity).background(Color(nsColor: color))
                .help("Console input. Drag to reorder.").draggable(id.uuidString)
            VStack(alignment: .leading, spacing: height < 40 ? 3 : 5) {
                HStack(spacing: 5) {
                    title
                    Spacer(minLength: 2)
                    buttons
                }
                MeterView(index: (playing ? saved : config) ?? -1, playback: playing).frame(height: height < 40 ? 4 : 6)
                if model.config.stereoMix, height >= 60, let c = channel { fader(c) }
            }
        }
        .padding(.trailing, 8)
        .background(Theme.panel)
        .overlay(alignment: .top) { if target { Rectangle().fill(Theme.accent).frame(height: 2) } }
        .dropDestination(for: String.self) { items, _ in
            guard let from = items.first.flatMap({ UUID(uuidString: $0) }) else { return false }
            model.move(from, to: id)
            return true
        } isTargeted: { target = $0 }
        .contextMenu { menu }
    }

    @ViewBuilder private var title: some View {
        if editing {
            TextField("Name", text: $text).textFieldStyle(.plain).font(.system(size: 12, weight: .semibold)).focused($focused)
                .onSubmit(commit).onChange(of: focused) { if !$0 { commit() } }.onExitCommand { editing = false }
        } else {
            Text(name).font(.system(size: 12, weight: .semibold)).lineLimit(1).help(name).onTapGesture(count: 2) { rename() }
        }
    }
    private func rename() { guard config != nil, !model.isRecording else { return }; text = name; editing = true; focused = true }
    private func commit() {
        guard editing else { return }
        editing = false
        let t = text.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { model.edit(id) { $0.name = t } }
    }

    private var buttons: some View {
        let armed: Bool = channel.map(model.config.records) ?? false
        let muted: Bool = s.muted.contains(id), soloed: Bool = s.soloed.contains(id)
        return HStack(spacing: 3) {
            TrackButton(letter: "R", name: "Record \(name)", on: armed, color: Theme.red, height: height) {
                if !model.isRecording, !model.config.recordEverything { model.edit(id) { $0.armed.toggle() } }
            }.disabled(config == nil).allowsHitTesting(!model.isRecording)
                .help(model.config.recordEverything ? "“Record every channel” is on in Settings" : "Arm: include this track when recording")
            TrackButton(letter: "S", name: "Solo \(name)", on: soloed, color: Theme.amber, height: height) {
                model.engine.setSolo(!soloed, channel: id, only: NSEvent.modifierFlags.contains(.command))
            }.help("Solo in playback. Command-click for only this track. Recording is not affected.")
            TrackButton(letter: "M", name: "Mute \(name)", on: muted, color: Theme.accent, height: height) { model.engine.setMuted(!muted, channel: id) }
                .help("Mute in playback. Recording is not affected.")
        }
    }

    private func fader(_ c: Channel) -> some View {
        HStack(spacing: 6) {
            Slider(value: bind(\.level, 0), in: Channel.silence...6).controlSize(.mini).accessibilityLabel("Level of \(name)")
            Text(decibels(c.level)).frame(width: 46, alignment: .trailing).onTapGesture(count: 2) { model.edit(id) { $0.level = 0 } }.help("Double-click for 0 dB")
            Slider(value: bind(\.pan, 0), in: -1...1).controlSize(.mini).frame(width: 52).accessibilityLabel("Pan of \(name)")
            Text(pan(c.pan)).frame(width: 26, alignment: .leading).onTapGesture(count: 2) { model.edit(id) { $0.pan = 0 } }.help("Double-click for centre")
        }.font(.system(size: 10).monospacedDigit()).foregroundStyle(Theme.dim)
    }
    private func pan(_ p: Double) -> String { abs(p) < 0.02 ? "C" : p < 0 ? "L\(Int(-p * 100))" : "R\(Int(p * 100))" }
    private func bind(_ k: WritableKeyPath<Channel, Double>, _ fallback: Double) -> Binding<Double> {
        Binding(get: { channel?[keyPath: k] ?? fallback }, set: { v in model.edit(id) { $0[keyPath: k] = v } })
    }

    @ViewBuilder private var menu: some View {
        if let i = config {
            let list = model.config.channels
            Button("Rename") { rename() }.disabled(model.isRecording)
            Menu("Colour") {
                Button("Automatic") { model.edit(id) { $0.color = nil } }
                Divider()
                ForEach(Theme.palette.indices, id: \.self) { n in Button(Theme.palette[n].name) { model.edit(id) { $0.color = n } } }
            }
            Divider()
            Button("Move Up") { model.move(id, to: list[i - 1].id) }.disabled(i == 0 || model.isRecording)
            Button("Move Down") { model.move(id, to: list[i + 1].id) }.disabled(i + 1 >= list.count || model.isRecording)
        }
    }
}

struct TrackButton: View {
    let letter: String, name: String, on: Bool, color: Color
    var height: CGFloat = 48
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(letter).font(.system(size: 11, weight: .bold)).foregroundStyle(on ? Color.black.opacity(0.85) : Theme.dim)
                .frame(width: 24, height: height < 40 ? 17 : 21).background(on ? color : Theme.raised, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(name).accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: Output

/// Where playback goes: each track back to its console channel, or everything to one stereo pair.
struct OutputMenu: View {
    @EnvironmentObject var model: AppModel
    private var players: [AudioDevice] { model.snapshot.devices.filter { $0.outputs > 1 } }

    var body: some View {
        PanelMenu(title: title, icon: model.config.stereoMix ? "headphones" : "arrow.triangle.branch", on: model.config.stereoMix, tint: Theme.amber) {
            Button { model.config.stereoMix = false } label: { row("Each track to its console channel", on: !model.config.stereoMix) }
            Section("Stereo mix, for listening") {
                ForEach(players) { d in
                    if d.outputs < 4 { Button { choose(d, 1) } label: { row(d.name, on: chosen(d, 1)) } }
                    else {
                        Menu(d.name) {
                            ForEach(Array(stride(from: 1, to: d.outputs, by: 2)), id: \.self) { (n: Int) in
                                Button { choose(d, n) } label: { row("Outputs \(n) and \(n + 1)", on: chosen(d, n)) }
                            }
                        }
                    }
                }
            }
        }.help("Where playback goes. Changing it pauses playback.")
    }
    private var title: String {
        guard model.config.stereoMix else { return "To console" }
        let name = players.first { $0.uid == model.config.mixDeviceUID }?.name ?? "not connected"
        return "Stereo mix: \(short(name))"
    }
    @ViewBuilder private func row(_ t: String, on: Bool) -> some View { if on { Label(t, systemImage: "checkmark") } else { Text(t) } }
    private func chosen(_ d: AudioDevice, _ n: Int) -> Bool { model.config.stereoMix && model.config.mixDeviceUID == d.uid && model.config.mixOutput == n }
    private func choose(_ d: AudioDevice, _ n: Int) {
        var c = model.config
        c.stereoMix = true; c.mixDeviceUID = d.uid; c.mixOutput = n
        model.config = c
    }
}

struct ExportPanel: View {
    @EnvironmentObject var model: AppModel
    let hasLoop: Bool, songs: Int
    let close: () -> Void
    @AppStorage("exportKind") private var kind = ExportKind.mix
    @State private var range = ExportRange.all

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export").font(.headline)
            Picker("Files", selection: $kind) {
                Text("One stereo mix").tag(ExportKind.mix)
                Text("A file for each track").tag(ExportKind.tracks)
            }.pickerStyle(.radioGroup)
            Picker("Part", selection: $range) {
                Text("Whole recording").tag(ExportRange.all)
                if hasLoop { Text("Loop").tag(ExportRange.loop) }
                if songs > 0 { Text(songs == 1 ? "From the marker on" : "Each marker to the next").tag(ExportRange.songs) }
            }.pickerStyle(.radioGroup)
            Text(kind == .mix ? "The mix uses each track's level and pan. Muted tracks are left out." : "Tracks are copied exactly as recorded. Muted tracks are left out.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Export") { model.export(kind, range); close() }.keyboardShortcut(.defaultAction) }
        }.padding(18).frame(width: 320)
    }
}

// MARK: Markers

struct MarkerPanel: View {
    @EnvironmentObject var model: AppModel
    let markers: [Marker]
    let live: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Markers").font(.system(size: 12, weight: .semibold))
                Spacer()
                if !markers.isEmpty { Text("\(markers.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.dim) }
            }.padding(.horizontal, 12).frame(height: 40)
            Rectangle().fill(Theme.line).frame(height: 1)
            if markers.isEmpty {
                Text("Press M at the start of each song to jump back to it later.").font(.system(size: 12)).foregroundStyle(Theme.dim)
                    .multilineTextAlignment(.center).padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ScrollView { LazyVStack(spacing: 1) { ForEach(Array(markers.enumerated()), id: \.element.id) { i, m in MarkerRow(number: i + 1, marker: m, live: live) } } }
            }
        }.background(Theme.panel).overlay(alignment: .leading) { Rectangle().fill(Theme.line).frame(width: 1) }
    }
}

struct MarkerRow: View {
    @EnvironmentObject var model: AppModel
    let number: Int, marker: Marker, live: Bool
    @State private var name = ""
    @State private var note = ""
    @FocusState private var field: Field?
    private enum Field { case name, note }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Button { model.seek(marker.seconds) } label: {
                Text("\(number)").font(.system(size: 11, weight: .bold).monospacedDigit()).foregroundStyle(Color.black.opacity(0.8))
                    .frame(width: 24, height: 20).background(Color(nsColor: Theme.marker(marker.color)), in: RoundedRectangle(cornerRadius: 4)).contentShape(Rectangle())
            }.buttonStyle(.plain).allowsHitTesting(!live).help(number < 10 ? "Go to this marker (\(number))" : "Go to this marker").accessibilityLabel("Go to \(marker.name)")
            VStack(alignment: .leading, spacing: 3) {
                TextField("Name", text: $name).font(.system(size: 12, weight: .semibold)).focused($field, equals: .name).onSubmit { field = nil }
                TextField("Add a note", text: $note).font(.system(size: 11)).foregroundStyle(Theme.dim).focused($field, equals: .note).onSubmit { field = nil }
            }.textFieldStyle(.plain)
            Text(clock(marker.seconds)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.dim).padding(.top, 2)
        }
        .padding(.horizontal, 12).padding(.vertical, 8).background(Theme.lane)
        .onAppear { name = marker.name; note = marker.note }
        .onChange(of: marker) { m in if field != .name { name = m.name }; if field != .note { note = m.note } }
        .onChange(of: field) { _ in save() }
        .contextMenu {
            Menu("Colour") { ForEach(Theme.palette.indices, id: \.self) { n in Button(Theme.palette[n].name) { model.engine.describeMarker(marker.id, note: marker.note, color: n) } } }
            Button("Delete Marker") { model.engine.deleteMarker(marker.id) }
        }
    }
    private func save() {
        if field != .name, name != marker.name { if name.isEmpty { name = marker.name } else { model.engine.renameMarker(marker.id, to: name) } }
        if field != .note, note != marker.note { model.engine.describeMarker(marker.id, note: note, color: marker.color) }
    }
}

// MARK: Recordings

struct SessionList: View {
    @EnvironmentObject var model: AppModel
    let close: () -> Void
    private var finished: [SavedSession] { model.sessions.filter { $0.info.status != .recording } }

    var body: some View {
        Group {
            if finished.isEmpty { Text("Your recordings will appear here").foregroundStyle(.secondary).padding(30) }
            else { ScrollView { LazyVStack(spacing: 3) { ForEach(finished) { row($0) } }.padding(10) }.frame(height: 360) }
        }.frame(width: 380).onAppear { model.refreshSessions() }
    }

    private func row(_ s: SavedSession) -> some View {
        let on: Bool = model.snapshot.playback?.folder.path == s.folder.path
        let fill: Color = on ? Theme.accent.opacity(0.35) : Theme.raised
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
            .background(fill, in: RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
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
