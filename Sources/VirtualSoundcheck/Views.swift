import SoundcheckKit
import SwiftUI

extension Check.Level {
    var color: Color { switch self { case .ok: Theme.green; case .warning: Theme.amber; case .problem: Theme.red } }
    var symbol: String {
        switch self { case .ok: "checkmark.circle.fill"; case .warning: "exclamationmark.triangle.fill"; case .problem: "xmark.octagon.fill" }
    }
}

func kHz(_ rate: Double) -> String { String(format: "%g kHz", rate / 1000) }

func clock(_ s: Double) -> String {
    let n = Int(max(0, s)); return String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
}

struct RootView: View {
    enum Tab: String, CaseIterable { case tracks = "Tracks", setup = "Setup", schedule = "Schedule", settings = "Settings" }
    @EnvironmentObject var model: AppModel
    @State private var tab = Tab(rawValue: ProcessInfo.processInfo.environment["VSC_TAB"] ?? "") ?? .tracks

    var body: some View {
        VStack(spacing: 0) {
            TransportBar()
            Hairline()
            tabBar
            Hairline()
            Group {
                switch tab {
                case .tracks: TracksView(timeline: model.timeline) { tab = .setup }
                case .setup: ChannelsView()
                case .schedule: ScheduleView()
                case .settings: SettingsView()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Hairline()
            StatusStrip(timeline: model.timeline, showsView: tab == .tracks && !model.config.channels.isEmpty)
        }
        .allowsHitTesting(!model.locked)
        .overlay { if model.locked { lockScreen } }
        .background(Theme.back)
        .foregroundStyle(Theme.text)
        .tint(Theme.accent)
        .ignoresSafeArea(.container, edges: .top)
        // macOS would put the cursor in the first name field, where a stray key renames a channel.
        .onAppear { dropFocus() }
        .onChange(of: tab) { _ in dropFocus() }
        .alert("Something needs attention", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") {}
        } message: { Text(model.errorMessage ?? "") }
    }

    private func dropFocus() {
        for wait in [0.05, 0.4] { DispatchQueue.main.asyncAfter(deadline: .now() + wait) { NSApp.mainWindow?.makeFirstResponder(nil) } }
    }

    private var tabBar: some View {
        HStack(spacing: 2) {
            ForEach(Tab.allCases, id: \.self) { tabButton($0) }
            Spacer(minLength: 12)
            if tab == .tracks { TrackTools() }
        }.padding(.horizontal, 10).frame(height: 38).background(Theme.panel)
    }

    private func tabButton(_ t: Tab) -> some View {
        let on: Bool = tab == t
        return Button { tab = t } label: {
            Text(t.rawValue).font(.system(size: 12, weight: on ? .semibold : .medium)).foregroundStyle(on ? Theme.text : Theme.dim)
                .padding(.horizontal, 11).frame(height: 24)
                .background(Color.white.opacity(on ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 4)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }

    private var lockScreen: some View {
        ZStack(alignment: .bottom) {
            Shield()
            Button { model.locked = false } label: {
                Label("Locked. Press Esc or click here to unlock.", systemImage: "lock.fill")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.black.opacity(0.85))
                    .padding(.horizontal, 16).padding(.vertical, 9).background(Theme.amber, in: RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.bottom, 44).shadow(radius: 12)
        }
    }
}

/// The foot of the window: how the machine is doing, and how the timeline is shown.
struct StatusStrip: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var timeline: TimelineModel
    let showsView: Bool
    @AppStorage("trackHeight") private var height = TrackHeight.medium
    @AppStorage("showBridge") private var showBridge = true
    @AppStorage("showMarkers") private var showMarkers = true
    @AppStorage("waveBoost") private var boost = 1.0
    private var s: Snapshot { model.snapshot }

    var body: some View {
        HStack(spacing: 16) {
            ViewThatFits(in: .horizontal) { readouts(full: true); readouts(full: false) }
            Spacer(minLength: 8)
            if showsView {
                if let p = s.playback, p.loop, p.loopEnd > p.loopStart {
                    Readout(label: "Loop", value: "\(clock(p.loopStart)) to \(clock(p.loopEnd))", color: Theme.accent)
                }
                viewControls
            }
        }.padding(.horizontal, 12).frame(height: 27).background(Theme.panel)
    }

    private func readouts(full: Bool) -> some View {
        HStack(spacing: 16) {
            if s.deviceConnected {
                Readout(label: "Rate", value: kHz(s.sampleRate))
                Readout(label: "Load", value: "\(s.audioLoad)%", color: s.audioLoad > 70 ? Theme.red : s.audioLoad > 40 ? Theme.amber : Theme.text)
            } else { Readout(label: "Audio", value: "Not connected", color: Theme.amber) }
            if let h = s.hoursLeft { Readout(label: "Record time left", value: left(h), color: h < 0.25 ? Theme.red : h < 1 ? Theme.amber : Theme.text) }
            if full {
                if let b = s.freeBytes { Readout(label: "Free", value: ByteCountFormatter.string(fromByteCount: b, countStyle: .file)) }
                Readout(label: "Pre-record", value: model.config.preRecordSeconds == 0 ? "Off" : "\(model.config.preRecordSeconds) s")
            }
        }
    }
    private func left(_ h: Double) -> String { h > 99 ? "99 h+" : h >= 1 ? "\(Int(h)) h \(Int(h * 60) % 60) min" : "\(Int(h * 60)) min" }

    private var viewControls: some View {
        HStack(spacing: 1) {
            Menu {
                Picker("Track height", selection: $height) { ForEach(TrackHeight.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.inline)
                Picker("Waveform size", selection: $boost) {
                    ForEach([1.0, 1.5, 2.0, 3.0], id: \.self) { (b: Double) in Text(verbatim: String(format: "%g×", b)).tag(b) }
                }.pickerStyle(.inline)
                Divider()
                Toggle("Meter Bridge", isOn: $showBridge)
                Toggle("Marker List", isOn: $showMarkers)
            } label: { Text("View") }
                .menuStyle(.borderlessButton).tint(Theme.text).font(.system(size: 11, weight: .medium)).fixedSize().padding(.trailing, 8)
            icon("minus", "Zoom out (G)") { timeline.zoom(in: false) }
            icon("plus", "Zoom in (H)") { timeline.zoom(in: true) }
            icon("arrow.left.and.right", "Show the whole recording (E)") { timeline.fit() }
        }
    }
    private func icon(_ name: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 10, weight: .semibold)) }
            .buttonStyle(PanelButton(width: 26, bare: true)).help(help).accessibilityLabel(help)
    }
}

// MARK: Transport

struct TransportBar: View {
    @EnvironmentObject var model: AppModel
    @State private var showChecks = false
    private var s: Snapshot { model.snapshot }

    var body: some View {
        HStack(spacing: 14) {
            transport
            recordButton
            display
            Button("Marker") { model.marker() }.buttonStyle(PanelButton())
                .disabled(s.take == nil && s.playback == nil).help("Marks this moment, for example the start of a song (M)")
            if s.take?.stopAt != nil { Button("+15 min") { model.extend() }.buttonStyle(PanelButton()).help("Keep recording 15 minutes past the scheduled stop") }
            Spacer(minLength: 0)
            health
            Button { model.locked = true } label: { Image(systemName: "lock") }.buttonStyle(PanelButton(width: 28)).accessibilityLabel("Lock window")
                .help("Lock: ignores clicks and keys until you unlock it. Schedules and Companion keep working.")
        }
        .padding(.leading, 84).padding(.trailing, 12)       // the window's own buttons sit at the left
        .frame(height: 64).background(Theme.panel)
    }

    /// One control in five parts, like the keys on a recorder.
    private var transport: some View {
        let playing: Bool = s.phase == .playing, loop: Bool = s.playback?.loop ?? false
        return HStack(spacing: 0) {
            key("backward.end.fill", "Return to start (Home)") { model.seek(0) }
            key("backward.fill", "Previous marker (left arrow)") { model.timeline.follow = true; model.engine.jumpMarker(forward: false) }
            key(playing ? "pause.fill" : "play.fill", playing ? "Pause (space)" : "Play (space)", on: playing, tint: Theme.green) { model.timeline.follow = true; model.playPause() }
            key("forward.fill", "Next marker (right arrow)") { model.timeline.follow = true; model.engine.jumpMarker(forward: true) }
            key("repeat", "Loop between the markers around the playhead (L). Drag along the ruler to loop any stretch.", on: loop) { model.toggleLoop() }
        }
        .background(Color.white.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 6)).disabled(s.playback == nil)
    }
    private func key(_ icon: String, _ help: String, on: Bool = false, tint: Color = Theme.accent, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 13, weight: .medium)) }
            .buttonStyle(TransportKey(on: on, tint: tint)).help(help).accessibilityLabel(help)
    }

    private var recordButton: some View {
        Button { if model.isRecording { model.confirmStop() } else { model.record() } } label: {
            ZStack {
                Circle().strokeBorder(model.isRecording ? Theme.red : Color.white.opacity(0.22), lineWidth: 1.5)
                if model.isRecording { RoundedRectangle(cornerRadius: 3).fill(Theme.red).frame(width: 15, height: 15) }
                else { Circle().fill(Theme.red).padding(5) }
            }.frame(width: 42, height: 42).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.isRecording ? "Stop recording" : "Start recording")
        .help(model.isRecording ? "Stop recording" : model.config.recordEverything ? "Record every channel" : "Record the armed channels")
    }

    /// The counter and what is happening, readable from across the room. Solid colour means recording.
    private var display: some View {
        let strong: Bool = s.phase == .recording || s.phase == .waiting
        let ink: Color = s.phase == .waiting ? Color.black.opacity(0.85) : .white
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headline).font(.system(size: 13, weight: .semibold)).foregroundStyle(strong ? ink : s.phase == .playing ? Theme.green : Theme.text)
                Text(subline).font(.system(size: 11)).foregroundStyle(strong ? ink.opacity(0.85) : Theme.dim).lineLimit(1).truncationMode(.tail)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(counter).font(.system(size: 30, weight: .medium)).monospacedDigit().foregroundStyle(strong ? ink : Theme.text).fixedSize()
        }
        .padding(.horizontal, 14).frame(minWidth: 250, maxWidth: 460).frame(height: 46)
        .background(s.phase == .recording ? Color(nsColor: Theme.ns(0xC4332C)) : s.phase == .waiting ? Theme.amber : Theme.back, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }

    /// Quiet while all is well. Filled in as soon as it is not.
    private var health: some View {
        let ok: Bool = s.health == .ok
        return Button { showChecks.toggle() } label: {
            HStack(spacing: 6) {
                if ok { Circle().fill(Theme.green).frame(width: 7, height: 7) } else { Image(systemName: s.health.symbol) }
                Text(healthText).lineLimit(1)
            }
            .font(.system(size: 12, weight: ok ? .medium : .semibold))
            .foregroundStyle(ok ? Theme.text : s.health == .warning ? Color.black.opacity(0.85) : .white)
            .padding(.horizontal, 10).frame(height: 24)
            .background(ok ? Color.clear : s.health.color, in: RoundedRectangle(cornerRadius: 4)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("What the app is checking, and recent activity")
        .popover(isPresented: $showChecks, arrowEdge: .bottom) { ChecksView() }
    }

    private var counter: String {
        if let t = s.take { return clock(Date().timeIntervalSince(t.startedAt)) }
        return clock(s.playback?.position ?? 0)
    }
    private var headline: String {
        switch s.phase {
        case .idle: "Ready"
        case .paused: "Ready to play"
        case .waiting: "Waiting to record"
        case .recording: "Recording"
        case .finishing: "Saving"
        case .playing: "Playing"
        }
    }
    private var subline: String {
        if let t = s.take {
            let copies = t.destinations.filter(\.healthy).count
            let c = copies == 0 ? "No audio is being saved" : copies == 1 ? "1 copy" : "\(copies) copies"
            if let stop = t.stopAt { return "\(t.title), \(c), stops at \(stop.formatted(date: .omitted, time: .shortened))" }
            return "\(t.title), \(c)"
        }
        if let p = s.playback { return "\(p.title), \(clock(p.length)) long" }
        if let n = s.next { return "Next: \(n.name), \(n.start.formatted(.dateTime.weekday(.wide).hour().minute()))" }
        return "No services scheduled"
    }
    private var healthText: String {
        let bad = s.checks.filter { $0.level == s.health }
        return s.health == .ok ? "All good" : bad.count == 1 ? bad[0].title : "\(bad.count) things to check"
    }
}

struct TransportKey: ButtonStyle {
    var on = false
    var tint = Theme.accent
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label.foregroundStyle(on ? tint : Theme.text).frame(width: 38, height: 34)
            .background(on ? tint.opacity(0.18) : Color.white.opacity(c.isPressed ? 0.12 : 0)).contentShape(Rectangle()).opacity(enabled ? 1 : 0.35)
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
        .menuStyle(.borderlessButton).tint(missing ? Theme.amber : Theme.text).well()
        .accessibilityLabel(title)
    }
    private var missing: Bool { selection.map { $0 > count } == true }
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
            toolbar.padding(.horizontal, 14).frame(height: 48).disabled(model.isRecording)
            if model.config.channels.isEmpty { empty } else { table }
        }
        .sheet(isPresented: $showNames) { nameSheet }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            devicePicker.frame(maxWidth: 440, alignment: .leading)
            if model.snapshot.deviceConnected { Text(kHz(model.snapshot.sampleRate)).foregroundStyle(.secondary) }
            Spacer()
            Button("Clear Clips") { model.engine.resetClips() }.buttonStyle(PanelButton())
            Button("Name List…") {
                names = model.config.channels.map(\.name).joined(separator: "\n")
                showNames = true
            }.buttonStyle(PanelButton())
            addMenu
        }
    }

    private var devicePicker: some View {
        let usable: [AudioDevice] = model.snapshot.devices.filter { $0.inputs > 0 }
        let selection = Binding<String?>(get: { model.config.deviceUID }, set: { choose($0) })
        let missing: Bool = model.device == nil
        let title: String = model.device.map { "\($0.name)  (\($0.inputs) in, \($0.outputs) out)" } ?? model.config.deviceName.map { "\($0)  (not connected)" } ?? "Choose…"
        return HStack(spacing: 10) {
            Text("Audio device").font(.system(size: 12)).foregroundStyle(Theme.dim)
            PanelMenu(title: title, on: missing, tint: Theme.amber) {
                Picker("Audio device", selection: selection) { deviceChoices(usable) }.pickerStyle(.inline).labelsHidden()
            }.accessibilityLabel("Audio device: \(title)")
        }
    }
    @ViewBuilder private func deviceChoices(_ usable: [AudioDevice]) -> some View {
        Text("Choose…").tag(String?.none)
        ForEach(usable) { d in Text(verbatim: "\(d.name)  (\(d.inputs) in, \(d.outputs) out)").tag(String?.some(d.uid)) }
        if let uid = model.config.deviceUID, !usable.contains(where: { $0.uid == uid }) {
            Text(verbatim: "\(model.config.deviceName ?? "Saved device")  (not connected)").tag(String?.some(uid))
        }
    }

    private var addMenu: some View {
        PanelMenu(title: "Add Channels") {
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
            Mark().padding(.bottom, 8)
            if let d = model.device {
                Text("Add the channels you want to record").font(.title3)
                Button("Add all \(d.inputs) inputs") { addAll(d.inputs) }.controlSize(.large).keyboardShortcut(.defaultAction)
            } else { Text("Choose your console or audio interface above").font(.title3) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Arm").frame(width: 40); Text("Name").frame(width: 200, alignment: .leading)
                Text("Input").frame(width: 130, alignment: .leading); Text("Playback output").frame(width: 130, alignment: .leading)
                Text("Level"); Spacer()
            }.font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.dim).padding(.horizontal, 14).padding(.bottom, 6)
            Hairline()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(model.config.channels.enumerated()), id: \.element.id) { i, c in
                        row(i, c).padding(.horizontal, 14).frame(height: 33)
                            .overlay(alignment: .leading) { Rectangle().fill(Color(nsColor: Theme.track(c.color, name: c.name))).frame(width: 3) }
                            .overlay(alignment: .bottom) { Rectangle().fill(Theme.line.opacity(0.6)).frame(height: 1) }
                    }
                }
            }.background(Theme.lane)
        }
    }

    private func row(_ i: Int, _ c: Channel) -> some View {
        HStack(spacing: 12) {
            if model.isRecording { fixedCells(c) } else { editCells(c) }
            MeterView(index: i, playback: false).frame(maxWidth: 340).frame(height: 5).opacity(model.config.records(c) ? 1 : 0.35)
            Spacer(minLength: 0)
            Button { model.config.channels.removeAll { $0.id == c.id } } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                .buttonStyle(PanelButton(width: 24, bare: true)).disabled(model.isRecording).help("Remove this channel").accessibilityLabel("Remove \(c.name)")
        }
    }

    /// Plain, readable text while recording: nothing here can be changed, and people need to read it.
    @ViewBuilder private func fixedCells(_ c: Channel) -> some View {
        Image(systemName: c.armed ? "record.circle.fill" : "circle").foregroundStyle(c.armed ? Color.red : Color.secondary)
            .frame(width: 40).accessibilityLabel(c.armed ? "Recording" : "Not recording")
        Text(c.name).fontWeight(.medium).lineLimit(1).frame(width: 200, height: 22, alignment: .leading)
        Text(c.input.map(String.init) ?? "None").foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
        Text(c.output.map(String.init) ?? "None").foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
    }

    @ViewBuilder private func editCells(_ c: Channel) -> some View {
        let armed = bind(c, \.armed)
        TrackButton(letter: "R", name: "Record \(c.name)", on: armed.wrappedValue, color: Theme.red, soft: true) { armed.wrappedValue.toggle() }.frame(width: 40)
        TextField("Name", text: bind(c, \.name)).well().frame(width: 200)
        PortMenu(title: "Input", count: model.device?.inputs ?? 0, names: model.device?.inputNames ?? [], selection: bind(c, \.input))
            .frame(width: 130)
        PortMenu(title: "Playback output", count: model.playbackDevice?.outputs ?? 0, names: model.playbackDevice?.outputNames ?? [],
                 selection: bind(c, \.output)).frame(width: 130)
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
