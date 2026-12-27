import AppKit
import AVFoundation
import IOKit.ps
import ServiceManagement
import SoundcheckKit
import SwiftUI
import UserNotifications

@MainActor final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var config: AppConfig { didSet { if config != oldValue { apply() } } }
    @Published private(set) var snapshot = Snapshot()
    @Published private(set) var waveform: Waveform?
    @Published private(set) var sessions: [SavedSession] = []
    @Published private(set) var remoteError: String?
    @Published var errorMessage: String?
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled {
        didSet { if launchAtLogin != oldValue { setLaunchAtLogin(launchAtLogin) } }
    }
    let engine: Engine
    let isDemo = ProcessInfo.processInfo.environment["VSC_DEMO"] != nil

    private let store = ConfigStore(directory: Paths.support)
    private let server: RemoteServer
    private var timer: Timer?
    private var waveformAt = Date.distantPast
    private var openWhenSaved = false
    private var activity: NSObjectProtocol?
    private var awake: NSObjectProtocol?

    var isRecording: Bool { snapshot.take != nil }
    var device: AudioDevice? { snapshot.devices.first { $0.uid == config.deviceUID } }
    var playbackDevice: AudioDevice? {
        config.playbackDeviceUID == nil ? device : snapshot.devices.first { $0.uid == config.playbackDeviceUID }
    }

    private init() {
        var c = store.load()
        let relay = Relay()
        let backend: AudioBackend
        if isDemo {
            backend = SimulatedBackend()
            if c.deviceUID == nil { c.deviceUID = SimulatedBackend.uid; c.deviceName = "Demo Console" }
        } else { backend = CoreAudioBackend { relay.engine?.devicesChanged() } }
        config = c
        engine = Engine(config: c, backend: backend, supportDirectory: Paths.support)
        relay.engine = engine
        server = RemoteServer(engine: engine)
    }

    private final class Relay: @unchecked Sendable { weak var engine: Engine? }

    func start() {
        engine.onSnapshot = { s in Task { @MainActor in AppModel.shared.receive(s) } }
        engine.onAlert = { e in Notifier.send(e.text) }
        let demo = isDemo
        engine.extraChecks = { demo ? [] : SystemChecks.run() }
        server.onStatus = { e in Task { @MainActor in AppModel.shared.remoteError = e } }
        engine.start()
        server.apply(config)
        updateAwake()
        refreshSessions()
        Watchdog.launch()
        let t = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                // Nothing to draw when no window is visible.
                guard NSApp.occlusionState.contains(.visible) else { return }
                let l = AppModel.shared.engine.levels()
                MeterHub.shared.update(l)
                PlayheadHub.shared.update(l.position)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in MainActor.assumeIsolated { AppModel.shared.key(e) } ? nil : e }
        timer = t
        guard !isDemo else { return }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            if granted { AppModel.shared.engine.reopenDevice() }
            Notifier.requestPermission()
        }
    }

    private func receive(_ s: Snapshot) {
        let was = snapshot.phase, version = snapshot.waveformVersion, hadTake = snapshot.take != nil
        snapshot = s
        if s.waveformVersion != version { waveform = engine.waveform() }
        else if s.take != nil, Date().timeIntervalSince(waveformAt) > 1 { waveformAt = Date(); waveform = engine.waveform() }
        if hadTake, s.take == nil { openWhenSaved = true }
        if s.take != nil { openWhenSaved = false }
        // Leave what was just recorded on the timeline, ready to play.
        if openWhenSaved, s.phase == .idle { openWhenSaved = false; engine.loadLatest() }
        if s.phase != was, s.phase == .idle || was == .finishing { refreshSessions() }
        if (s.take != nil) != (activity != nil) { updateActivity(recording: s.take != nil) }
    }

    private func apply() {
        do { try store.save(config) } catch { errorMessage = "Settings could not be saved: \(error.localizedDescription)" }
        engine.update(config: config)
        server.apply(config)
        updateAwake()
    }

    // App Nap and idle sleep both ruin long recordings.
    private func updateActivity(recording: Bool) {
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        if recording {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled, .latencyCritical],
                reason: "Recording audio")
        }
    }
    private func updateAwake() {
        let want = config.keepAwake
        if !want, let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
        if want, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Waiting for scheduled services")
        }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { errorMessage = "Could not change the login item: \(error.localizedDescription)" }
    }

    // MARK: Actions

    /// Single-key shortcuts, except while typing or answering a dialog. None of them can stop a recording.
    private func key(_ e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection([.command, .control, .option]).isEmpty, NSApp.modalWindow == nil,
              let w = e.window, w.attachedSheet == nil, !(w.firstResponder is NSText) else { return false }
        if e.charactersIgnoringModifiers?.lowercased() == "m", isRecording || snapshot.playback != nil { if !e.isARepeat { marker() }; return true }
        guard snapshot.playback != nil else { return false }
        switch e.keyCode {
        case 49: if !e.isARepeat { playPause() }
        case 123: engine.jumpMarker(forward: false)
        case 124: engine.jumpMarker(forward: true)
        case 37: if !e.isARepeat { toggleLoop() }
        default: return false
        }
        return true
    }

    private var report: Engine.Completion { { e in if let e { Task { @MainActor in AppModel.shared.errorMessage = e } } } }

    func record() { engine.startRecording(title: nil, report) }
    func confirmStop() {
        let a = NSAlert()
        a.messageText = "Stop recording?"
        a.informativeText = snapshot.take?.scheduled == true ? "This service will not start recording again by itself." : "The files will be closed and saved."
        a.addButton(withTitle: "Keep Recording")
        a.addButton(withTitle: "Stop")
        a.alertStyle = .warning
        if a.runModal() == .alertSecondButtonReturn { engine.stopRecording(report) }
    }
    func marker() { engine.addMarker(report) }
    func addMarker(at seconds: Double) {
        // A live recording can only be marked at the present moment.
        engine.addMarker(at: isRecording ? nil : seconds, report)
    }
    func extend() { engine.extend(minutes: 15, report) }
    func load(_ s: SavedSession) { engine.load(s, report) }
    func playPause() { engine.playPause(report) }
    func toggleLoop() { engine.toggleLoop(report) }
    func refreshSessions() { engine.sessions { s in Task { @MainActor in AppModel.shared.sessions = s } } }

    func chooseFolder(_ title: String) -> String? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Choose"; p.message = title
        guard p.runModal() == .OK, let url = p.url else { return nil }
        // Prove it now, and trigger any macOS permission prompt now, not when a service starts.
        let probe = url.appendingPathComponent(".vsc-\(UUID().uuidString)")
        do { try Data("test".utf8).write(to: probe); try FileManager.default.removeItem(at: probe); return url.path }
        catch { errorMessage = "That folder cannot be written to: \(error.localizedDescription)"; return nil }
    }
}

enum Notifier {
    static var available: Bool { Bundle.main.bundleIdentifier != nil }
    static func requestPermission() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
    static func send(_ text: String) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = "Virtual Soundcheck"; c.body = text; c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

enum SystemChecks {
    static func run() -> [Check] {
        var out: [Check] = []
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined: out.append(Check(id: "mic", level: .problem, title: "Allow microphone access", detail: "macOS needs your permission before any audio input works."))
        default: out.append(Check(id: "mic", level: .problem, title: "Microphone access is off",
                                  detail: "macOS is sending silence. Turn on Virtual Soundcheck in System Settings, Privacy & Security, Microphone."))
        }
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?, type == kIOPMBatteryPowerKey {
            out.append(Check(id: "power", level: .warning, title: "Running on battery", detail: "Plug this Mac in before a service."))
        }
        return out
    }
}
