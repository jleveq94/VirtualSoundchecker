import SoundcheckKit
import SwiftUI

struct ScheduleView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Services record by themselves. Set the start a few minutes early.").foregroundStyle(.secondary)
                Spacer()
                Button("Add Weekly Service") { add(weekly: true) }.buttonStyle(PanelButton())
                Button("Add One-Time Service") { add(weekly: false) }.buttonStyle(PanelButton())
            }
            if model.config.schedule.isEmpty {
                VStack(spacing: 12) { Image(systemName: "calendar.badge.clock").font(.system(size: 40)); Text("No services yet").font(.title3) }
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView { VStack(spacing: 8) { ForEach(model.config.schedule) { row($0) } } }
            }
            if !model.config.keepAwake { Label("“Keep this Mac awake” is off, so a sleeping Mac will miss services.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }.padding(16)
    }

    private func row(_ e: ServiceEvent) -> some View {
        HStack(spacing: 14) {
            Toggle("Enabled", isOn: bind(e, \.enabled)).toggleStyle(.switch).labelsHidden()
            TextField("Service name", text: bind(e, \.name)).textFieldStyle(.roundedBorder).frame(width: 190)
            if e.weekdays.isEmpty {
                DatePicker("Date", selection: Binding(get: { e.date ?? Date() }, set: { v in edit(e) { $0.date = v } }), displayedComponents: .date).labelsHidden()
            } else {
                HStack(spacing: 3) {
                    ForEach(1...7, id: \.self) { d in
                        let on = e.weekdays.contains(d)
                        Button(Calendar.current.veryShortWeekdaySymbols[d - 1]) {
                            // At least one day must stay selected, or this would become a one-time service.
                            edit(e) { if on { if $0.weekdays.count > 1 { $0.weekdays.remove(d) } } else { $0.weekdays.insert(d) } }
                        }
                        .buttonStyle(.plain).frame(width: 25, height: 25)
                        .background(on ? Theme.accent : Theme.raised, in: Circle())
                        .accessibilityLabel(Calendar.current.weekdaySymbols[d - 1]).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }
            Spacer()
            DatePicker("Start", selection: time(e, \.startMinute), displayedComponents: .hourAndMinute).fixedSize()
            DatePicker("Stop", selection: time(e, \.stopMinute), displayedComponents: .hourAndMinute).fixedSize()
            if e.stopMinute <= e.startMinute { Text("next day").font(.caption).foregroundStyle(.secondary) }
            Button { model.config.schedule.removeAll { $0.id == e.id } } label: { Image(systemName: "trash") }.buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("Remove \(e.name)")
        }
        .padding(12).background(Theme.panel, in: RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line)).opacity(e.enabled ? 1 : 0.6)
    }

    private func add(weekly: Bool) {
        model.config.schedule.append(ServiceEvent(name: weekly ? "Sunday Service" : "Special Service", weekdays: weekly ? [1] : [],
                                                  date: weekly ? nil : Date(), startMinute: 8 * 60 + 50, stopMinute: 10 * 60 + 30))
    }
    private func edit(_ e: ServiceEvent, _ f: (inout ServiceEvent) -> Void) {
        if let i = model.config.schedule.firstIndex(where: { $0.id == e.id }) { f(&model.config.schedule[i]) }
    }
    private func bind<T>(_ e: ServiceEvent, _ k: WritableKeyPath<ServiceEvent, T>) -> Binding<T> {
        Binding(get: { (model.config.schedule.first { $0.id == e.id } ?? e)[keyPath: k] }, set: { v in edit(e) { $0[keyPath: k] = v } })
    }
    private func time(_ e: ServiceEvent, _ k: WritableKeyPath<ServiceEvent, Int>) -> Binding<Date> {
        // Any day without a clock change will do: only hour and minute are used.
        let cal = Calendar.current, day = cal.date(from: DateComponents(year: 2026, month: 1, day: 15))!
        return Binding(get: { cal.date(bySettingHour: e[keyPath: k] / 60, minute: e[keyPath: k] % 60, second: 0, of: day)! },
                       set: { v in let c = cal.dateComponents([.hour, .minute], from: v); edit(e) { $0[keyPath: k] = (c.hour ?? 0) * 60 + (c.minute ?? 0) } })
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    private var busy: Bool { model.isRecording }

    var body: some View {
        Form {
            recordings.disabled(busy)
            safety.disabled(busy)
            audio.disabled(busy)
            Section("This Mac") {
                Toggle("Keep this Mac awake", isOn: $model.config.keepAwake)
                Toggle("Open at login", isOn: $model.launchAtLogin)
            }
            remote
        }.formStyle(.grouped).scrollContentBackground(.hidden)
    }

    private func pickPrimary() { if let f = model.chooseFolder("Choose where recordings are saved") { model.config.primaryFolder = f } }
    private func pickBackup() { if let f = model.chooseFolder("Choose a folder on a different drive") { model.config.backupFolder = f } }
    private func hours(_ h: Double) -> String { h > 99 ? "More than 99 hours" : String(format: "%.1f hours", h) }

    private var recordings: some View {
        Section("Recordings") {
            folder("Save recordings to", model.config.primaryFolder, pickPrimary)
            if let b = model.config.backupFolder {
                folder("Backup copy", b, pickBackup)
                Button("Turn Off Backup Copy") { model.config.backupFolder = nil }
            } else {
                LabeledContent("Backup copy") { Button("Choose Backup Drive…", action: pickBackup) }
            }
            if let h = model.snapshot.hoursLeft { LabeledContent("Space left", value: hours(h)) }
        }
    }

    private var safety: some View {
        Section("When recording") {
            Picker("Pre-record", selection: $model.config.preRecordSeconds) {
                Text("Off").tag(0)
                ForEach([5, 10, 20, 30, 60], id: \.self) { (n: Int) in Text("\(n) seconds").tag(n) }
            }
            Text("Every recording also includes the audio from just before it was started, so a late press misses nothing.")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("Record every channel, even if it is not armed", isOn: $model.config.recordEverything)
            Toggle("Lock the window while recording", isOn: $model.config.lockWhileRecording)
        }
    }

    private var audio: some View {
        let players: [AudioDevice] = model.snapshot.devices.filter { $0.outputs > 0 }
        let rates: [Double] = [44100, 48000, 88200, 96000]
        return Section("Audio") {
            Picker("Sample rate", selection: $model.config.sampleRate) {
                Text("Follow the console").tag(Double?.none)
                ForEach(rates, id: \.self) { (r: Double) in Text(kHz(r)).tag(Double?.some(r)) }
            }
            Picker("Buffer size", selection: $model.config.bufferFrames) {
                ForEach(AppConfig.bufferChoices, id: \.self) { (n: Int) in Text(verbatim: bufferLabel(n)).tag(n) }
            }
            Text(bufferNote).font(.callout).foregroundStyle(.secondary)
            Picker("File format", selection: $model.config.bitDepth) {
                Text("24-bit WAV").tag(24)
                Text("32-bit float WAV").tag(32)
            }
            Picker("Play back through", selection: $model.config.playbackDeviceUID) {
                Text("Same as recording device").tag(String?.none)
                ForEach(players) { d in Text(d.name).tag(String?.some(d.uid)) }
                if let u = model.config.playbackDeviceUID, !players.contains(where: { $0.uid == u }) { Text("Not connected").tag(String?.some(u)) }
            }
        }
    }

    private func bufferLabel(_ n: Int) -> String {
        let rate: Double = model.snapshot.sampleRate > 0 ? model.snapshot.sampleRate : model.config.sampleRate ?? 48000
        return "\(n) samples (\(String(format: "%.1f", Double(n) / rate * 1000)) ms)" + (n == AppConfig.defaultBuffer ? ", recommended" : "")
    }
    private var bufferNote: String {
        let want: Int = model.config.bufferFrames
        if let now = model.snapshot.bufferFrames, now != want { return "This device does not offer \(want) samples. It is using \(now)." }
        return "Larger is more stable, with more delay. Smaller responds faster, but uses more CPU and can cause drop-outs. Recording quality is the same."
    }

    private var remote: some View {
        Section("Bitfocus Companion") {
            Toggle("Allow remote control", isOn: $model.config.remoteEnabled)
            if model.config.remoteEnabled {
                TextField("Port", value: $model.config.remotePort, format: .number.grouping(.never))
                Toggle("Allow other computers on the network", isOn: $model.config.remoteAllowNetwork)
                SecureField("Passcode (optional)", text: $model.config.remotePasscode)
                if model.config.remoteAllowNetwork, model.config.remotePasscode.isEmpty {
                    Text("Anyone on this network can start and stop recordings. Set a passcode unless the network is private.")
                        .font(.callout).foregroundStyle(.orange)
                }
                if let e = model.remoteError { Text(e).foregroundStyle(.red) }
            }
        }
    }

    private func folder(_ title: String, _ path: String, _ choose: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            HStack { Text((path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(path); Button("Change…", action: choose) }
        }
    }
}
