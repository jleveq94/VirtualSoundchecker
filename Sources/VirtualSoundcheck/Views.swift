import SoundcheckKit
import SwiftUI

extension Check.Level {
    var color: Color { switch self { case .ok: .green; case .warning: .orange; case .problem: .red } }
    var symbol: String {
        switch self { case .ok: "checkmark.circle.fill"; case .warning: "exclamationmark.triangle.fill"; case .problem: "xmark.octagon.fill" }
    }
}

func kHz(_ rate: Double) -> String { String(format: "%g kHz", rate / 1000) }

func clock(_ s: Double) -> String {
    let n = Int(max(0, s)); return String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
}

struct RootView: View {
    enum Tab: String, CaseIterable { case channels = "Channels", soundcheck = "Soundcheck", schedule = "Schedule", settings = "Settings" }
    @EnvironmentObject var model: AppModel
    @State private var tab = Tab(rawValue: ProcessInfo.processInfo.environment["VSC_TAB"] ?? "") ?? .channels

    var body: some View {
        VStack(spacing: 0) {
            HeaderView()
            Divider()
            Picker("Section", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 460).padding(10)
            Group {
                switch tab {
                case .channels: ChannelsView()
                case .soundcheck: SoundcheckView()
                case .schedule: ScheduleView()
                case .settings: SettingsView()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .alert("Something needs attention", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") {}
        } message: { Text(model.errorMessage ?? "") }
    }
}

// MARK: Header

struct HeaderView: View {
    @EnvironmentObject var model: AppModel
    @State private var showChecks = false
    private var s: Snapshot { model.snapshot }

    var body: some View {
        HStack(spacing: 18) {
            Button { if model.isRecording { model.confirmStop() } else { model.record() } } label: {
                ZStack {
                    Circle().stroke(.secondary.opacity(0.5), lineWidth: 3)
                    if model.isRecording { RoundedRectangle(cornerRadius: 5).fill(.red).padding(19) }
                    else { Circle().fill(.red).padding(7) }
                }.frame(width: 62, height: 62).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.isRecording ? "Stop recording" : "Start recording")
            .help(model.isRecording ? "Stop recording" : "Start recording")

            VStack(alignment: .leading, spacing: 2) {
                Text(headline).font(.title2.weight(.semibold)).foregroundStyle(headlineColor)
                Text(subline).foregroundStyle(.secondary).lineLimit(1)
            }
            if let t = s.take {
                Text(clock(Date().timeIntervalSince(t.startedAt)))
                    .font(.system(size: 38, weight: .medium, design: .rounded)).monospacedDigit().padding(.leading, 8)
                Button { model.marker() } label: { Label("Marker", systemImage: "bookmark") }.help("Marks this moment, for example the start of a song")
                if t.stopAt != nil { Button("+15 min") { model.extend() }.help("Keep recording 15 minutes past the scheduled stop") }
            }
            Spacer()
            Button { showChecks.toggle() } label: {
                Label(healthText, systemImage: s.health.symbol).foregroundStyle(s.health.color).font(.headline)
            }
            .buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 9)
            .background(s.health.color.opacity(0.14), in: Capsule())
            .popover(isPresented: $showChecks, arrowEdge: .bottom) { ChecksView() }
        }
        .padding(16)
        .background(model.isRecording ? (s.phase == .recording ? Color.red.opacity(0.12) : Color.orange.opacity(0.18)) : .clear)
    }

    private var headline: String {
        switch s.phase {
        case .idle, .paused: "Ready"
        case .waiting: "Waiting to record"
        case .recording: "Recording"
        case .finishing: "Saving"
        case .playing: "Playing"
        }
    }
    private var headlineColor: Color { s.phase == .recording ? .red : s.phase == .waiting ? .orange : .primary }
    private var subline: String {
        if let t = s.take {
            let copies = t.destinations.filter(\.healthy).count
            let c = copies == 0 ? "No audio is being saved" : copies == 1 ? "1 copy" : "\(copies) copies"
            if let stop = t.stopAt { return "\(t.title), \(c), stops at \(stop.formatted(date: .omitted, time: .shortened))" }
            return "\(t.title), \(c)"
        }
        if let p = s.playback, s.phase == .playing { return p.title }
        if let n = s.next { return "Next: \(n.name), \(n.start.formatted(.dateTime.weekday(.wide).month().day().hour().minute()))" }
        return "No services scheduled"
    }
    private var healthText: String {
        let bad = s.checks.filter { $0.level == s.health }
        return s.health == .ok ? "All good" : bad.count == 1 ? bad[0].title : "\(bad.count) things to check"
    }
}

struct ChecksView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(model.snapshot.checks) { c in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: c.level.symbol).foregroundStyle(c.level.color)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.title).fontWeight(.medium)
                        if !c.detail.isEmpty { Text(c.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    }
                }
            }
            if !model.snapshot.events.isEmpty {
                Divider()
                Text("Recent activity").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.snapshot.events.prefix(30)) { e in
                            HStack(alignment: .top, spacing: 8) {
                                Text(e.date.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(.secondary)
                                Text(e.text).foregroundStyle(e.level == .ok ? Color.primary : e.level.color).textSelection(.enabled)
                            }.font(.callout)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 180)
            }
        }.padding(16).frame(width: 420)
    }
}

// MARK: Channels

struct MeterView: View {
    @EnvironmentObject var model: LevelModel
    let index: Int
    var playback = false
    private static let scale = Gradient(stops: [
        Gradient.Stop(color: .green, location: 0), Gradient.Stop(color: .green, location: 0.68), Gradient.Stop(color: .yellow, location: 0.8),
        Gradient.Stop(color: .orange, location: 0.92), Gradient.Stop(color: .red, location: 1),
    ])

    var body: some View {
        let l = playback ? model.levels.playback : model.levels.inputs
        let v = l.indices.contains(index) ? l[index] : 0
        let clip = !playback && model.levels.clipped.indices.contains(index) && model.levels.clipped[index]
        let db = v > 0.00001 ? 20 * log10(Double(v)) : -100
        return HStack(spacing: 5) {
            Canvas { ctx, size in
                let f = max(0, min(1, (db + 60) / 60))
                ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3), with: .color(.white.opacity(0.08)))
                guard f > 0 else { return }
                ctx.clip(to: Path(CGRect(x: 0, y: 0, width: size.width * f, height: size.height)))
                ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3),
                         with: .linearGradient(Self.scale, startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
            }.frame(height: 9)
            if !playback {
                Circle().fill(clip ? Color.red : .white.opacity(0.1)).frame(width: 9, height: 9).help(clip ? "This input clipped" : "")
            }
        }
        .accessibilityElement().accessibilityLabel("Level").accessibilityValue(db <= -60 ? "No signal" : "\(Int(db)) dB")
    }
}

struct PortMenu: View {
    let title: String
    let count: Int
    let names: [String]
    @Binding var selection: Int?

    var body: some View {
        Menu {
            Button("None") { selection = nil }
            Divider()
            ForEach(1..<(max(count, selection ?? 0) + 1), id: \.self) { n in Button(label(n)) { selection = n } }
        } label: { Text(selection.map(label) ?? "None").lineLimit(1) }
        .foregroundStyle(selection.map { $0 > count } == true ? .orange : .primary)
        .accessibilityLabel(title)
    }
    private func label(_ n: Int) -> String {
        let name = names.indices.contains(n - 1) ? names[n - 1] : ""
        return name.isEmpty || name == "\(n)" ? "\(n)" : "\(n)  \(name)"
    }
}

struct ChannelsView: View {
    @EnvironmentObject var model: AppModel
    @State private var showNames = false
    @State private var names = ""

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(.horizontal, 16).padding(.bottom, 10).disabled(model.isRecording)
            if model.config.channels.isEmpty { empty } else { table }
        }
        .sheet(isPresented: $showNames) { nameSheet }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            devicePicker.frame(maxWidth: 440)
            if model.snapshot.deviceConnected { Text(kHz(model.snapshot.sampleRate)).foregroundStyle(.secondary) }
            Spacer()
            Button("Clear Clips") { model.engine.resetClips() }
            Button("Name List…") {
                names = model.config.channels.map(\.name).joined(separator: "\n")
                showNames = true
            }
            addMenu
        }
    }

    private var devicePicker: some View {
        let usable: [AudioDevice] = model.snapshot.devices.filter { $0.inputs > 0 }
        let selection = Binding<String?>(get: { model.config.deviceUID }, set: { choose($0) })
        return Picker("Audio device", selection: selection) {
            Text("Choose…").tag(String?.none)
            ForEach(usable) { d in Text(verbatim: "\(d.name)  (\(d.inputs) in, \(d.outputs) out)").tag(String?.some(d.uid)) }
            if let uid = model.config.deviceUID, !usable.contains(where: { $0.uid == uid }) {
                Text(verbatim: "\(model.config.deviceName ?? "Saved device")  (not connected)").tag(String?.some(uid))
            }
        }
    }

    private var addMenu: some View {
        Menu("Add Channels") {
            if let d = model.device, d.inputs > model.config.channels.count {
                Button("All \(d.inputs) inputs") { addAll(d.inputs) }
                Divider()
            }
            ForEach([1, 8, 16, 32], id: \.self) { (n: Int) in Button("\(n)") { model.config.addChannels(n) } }
        }.fixedSize()
    }

    private var nameSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Channel names").font(.headline)
            Text("One per line, in channel order. Paste straight from a patch sheet.").foregroundStyle(.secondary)
            TextEditor(text: $names).font(.body.monospaced()).frame(width: 360, height: 360)
            HStack {
                Spacer()
                Button("Cancel") { showNames = false }.keyboardShortcut(.cancelAction)
                Button("Apply") { model.config.applyNames(names); showNames = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(20)
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "slider.vertical.3").font(.system(size: 44)).foregroundStyle(.secondary)
            if let d = model.device {
                Text("Add the channels you want to record").font(.title3)
                Button("Add all \(d.inputs) inputs") { addAll(d.inputs) }.controlSize(.large).keyboardShortcut(.defaultAction)
            } else { Text("Choose your console or audio interface above").font(.title3) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Record").frame(width: 50); Text("Name").frame(width: 190, alignment: .leading)
                Text("Input").frame(width: 130, alignment: .leading); Text("Playback output").frame(width: 130, alignment: .leading)
                Text("Level"); Spacer()
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 4)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(model.config.channels.enumerated()), id: \.element.id) { i, c in
                        row(i, c).padding(.horizontal, 16).padding(.vertical, 5)
                            .background(i.isMultiple(of: 2) ? Color.white.opacity(0.03) : .clear)
                    }
                }
            }
        }
    }

    private func row(_ i: Int, _ c: Channel) -> some View {
        HStack(spacing: 12) {
            Group {
                Toggle("Record \(c.name)", isOn: bind(c, \.armed)).labelsHidden().frame(width: 50)
                TextField("Name", text: bind(c, \.name)).textFieldStyle(.roundedBorder).frame(width: 190)
                PortMenu(title: "Input", count: model.device?.inputs ?? 0, names: model.device?.inputNames ?? [], selection: bind(c, \.input)).frame(width: 130)
                PortMenu(title: "Playback output", count: model.playbackDevice?.outputs ?? 0, names: model.playbackDevice?.outputNames ?? [],
                         selection: bind(c, \.output)).frame(width: 130)
            }.disabled(model.isRecording)
            MeterView(index: i).opacity(c.armed ? 1 : 0.35)
            Button { model.config.channels.removeAll { $0.id == c.id } } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.plain).foregroundStyle(.secondary).disabled(model.isRecording).accessibilityLabel("Remove \(c.name)")
        }
    }

    /// Looks the channel up by id each time, so a stale binding can never touch the wrong row.
    private func bind<T>(_ c: Channel, _ key: WritableKeyPath<Channel, T>) -> Binding<T> {
        Binding(get: { (model.config.channels.first { $0.id == c.id } ?? c)[keyPath: key] },
                set: { v in if let i = model.config.channels.firstIndex(where: { $0.id == c.id }) { model.config.channels[i][keyPath: key] = v } })
    }
    private func choose(_ uid: String?) {
        model.config.deviceUID = uid
        model.config.deviceName = model.snapshot.devices.first { $0.uid == uid }?.name
    }
    private func addAll(_ n: Int) {
        let used = Set(model.config.channels.compactMap(\.input))
        for i in 1...n where !used.contains(i) { model.config.channels.append(Channel(name: "Ch \(i)", input: i, output: i)) }
    }
}

// MARK: Soundcheck

struct SoundcheckView: View {
    @EnvironmentObject var model: AppModel
    @State private var scrub: Double?

    var body: some View {
        HStack(spacing: 0) {
            sessions.frame(width: 310)
            Divider()
            if model.isRecording { message("lock.fill", "Playback is locked while recording") }
            else if let p = model.snapshot.playback { player(p) }
            else { message("play.circle", model.sessions.isEmpty ? "Your recordings will appear here" : "Choose a recording to play back through the console") }
        }
    }

    private func message(_ icon: String, _ text: String) -> some View {
        VStack(spacing: 12) { Image(systemName: icon).font(.system(size: 40)); Text(text).font(.title3) }
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sessions: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(finished) { sessionRow($0) }
            }.padding(10)
        }.disabled(model.isRecording)
    }

    private var finished: [SavedSession] { model.sessions.filter { $0.info.status != .recording } }

    private func sessionRow(_ s: SavedSession) -> some View {
        let on: Bool = model.snapshot.playback?.folder.path == s.folder.path
        let fill: Color = on ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.04)
        return Button { model.load(s) } label: {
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

    private func player(_ p: PlaybackStatus) -> some View {
        VStack(spacing: 12) {
            transport(p)
            timeline(p)
            if !p.markers.isEmpty { markers(p) }
            Divider()
            ScrollView { LazyVStack(spacing: 6) { ForEach(p.tracks) { trackRow($0) } } }
        }.padding(16)
    }

    private func transport(_ p: PlaybackStatus) -> some View {
        let playing: Bool = model.snapshot.phase == .playing
        let loop = Binding<Bool>(get: { p.loop }, set: { _ in model.toggleLoop() })
        return HStack(spacing: 14) {
            Button { model.engine.jumpMarker(forward: false) } label: { Image(systemName: "backward.end.fill") }
                .help("Previous marker").accessibilityLabel("Previous marker")
            Button { model.playPause() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.title2).frame(width: 34, height: 24)
            }
            .keyboardShortcut(.space, modifiers: []).accessibilityLabel(playing ? "Pause" : "Play")
            Button { model.engine.jumpMarker(forward: true) } label: { Image(systemName: "forward.end.fill") }
                .help("Next marker").accessibilityLabel("Next marker")
            Toggle(isOn: loop) { Label("Loop", systemImage: "repeat") }
                .toggleStyle(.button).help("Repeats the section between markers, or the whole recording")
            Spacer()
            Text(verbatim: "\(clock(scrub ?? p.position)) / \(clock(p.length))").monospacedDigit().font(.title3)
        }
    }

    private func timeline(_ p: PlaybackStatus) -> some View {
        let position = Binding<Double>(get: { scrub ?? min(p.position, p.length) }, set: { scrub = $0 })
        return Slider(value: position, in: 0...max(p.length, 0.1)) { editing in
            guard !editing, let s = scrub else { return }
            model.engine.seek(to: s)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { scrub = nil }
        }.accessibilityLabel("Position")
    }

    private func markers(_ p: PlaybackStatus) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(p.markers.indices, id: \.self) { (i: Int) in
                    Button { model.engine.seek(to: p.markers[i].seconds) } label: {
                        Text(verbatim: "\(p.markers[i].name)  \(clock(p.markers[i].seconds))")
                    }
                }
            }
        }
    }

    private func trackRow(_ t: PlaybackStatus.Track) -> some View {
        let muted = Binding<Bool>(get: { t.muted }, set: { model.engine.setMuted($0, track: t.id) })
        let route: String = t.output.map { "to output \($0)" } ?? "no output"
        return HStack(spacing: 12) {
            Toggle("Mute", isOn: muted).toggleStyle(.button).controlSize(.small)
            Text(t.name).frame(width: 170, alignment: .leading).lineLimit(1)
            Text(route).foregroundStyle(.secondary).frame(width: 100, alignment: .leading)
            MeterView(index: t.id, playback: true)
        }
    }
}
