import CEngine
import Foundation

public enum Phase: String, Codable, Sendable {
    case idle
    /// Asked to record, but no audio is reaching disk yet. Retries until it works.
    case waiting
    case recording
    case finishing
    case playing
    case paused
}

public struct Check: Equatable, Sendable, Identifiable {
    public enum Level: Int, Sendable, Comparable {
        case ok, warning, problem
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }
    public var id: String
    public var level: Level
    public var title: String
    public var detail: String
    public init(id: String, level: Level, title: String, detail: String) {
        self.id = id; self.level = level; self.title = title; self.detail = detail
    }
}

public struct LogEvent: Equatable, Sendable, Identifiable {
    public var id: Int
    public var date: Date
    public var level: Check.Level
    public var text: String
}

public struct DestinationStatus: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var role: SessionInfo.Role
    public var folder: String
    public var healthy: Bool
    public var bufferFill: Double
    public var seconds: Double
    public var dropped: UInt64
}

public struct TakeStatus: Equatable, Sendable {
    public var title: String
    /// The first sample, which predates the request when pre-recording.
    public var startedAt: Date
    public var requestedAt: Date
    public var stopAt: Date?
    public var scheduled: Bool
    public var gaps: UInt32
    public var markers: [Marker]
    public var destinations: [DestinationStatus]
}

public struct PlaybackStatus: Equatable, Sendable {
    public struct Track: Equatable, Sendable, Identifiable {
        public var id: Int
        public var channelID: UUID
        public var name: String
        public var output: Int?
    }
    public var folder: URL
    public var title: String
    public var position: Double
    public var length: Double
    public var loop: Bool
    public var loopStart: Double
    public var loopEnd: Double
    public var markers: [Marker]
    public var tracks: [Track]
}

public struct Snapshot: Equatable, Sendable {
    public var phase: Phase = .idle
    public var devices: [AudioDevice] = []
    public var deviceConnected = false
    public var deviceName = ""
    public var sampleRate: Double = 0
    /// Samples per buffer the device is really using.
    public var bufferFrames: Int?
    public var take: TakeStatus?
    public var playback: PlaybackStatus?
    /// Mute and solo shape playback only. Recording always captures every armed track.
    public var muted: Set<UUID> = []
    public var soloed: Set<UUID> = []
    /// Changes when a different waveform is available.
    public var waveformVersion = 0
    public var next: Occurrence?
    public var checks: [Check] = []
    public var events: [LogEvent] = []
    public var freeBytes: Int64?
    public var hoursLeft: Double?
    /// Whole percent of each audio buffer period spent handling audio.
    public var audioLoad = 0
    public var export: ExportStatus?

    public init() {}

    /// Worst current condition, for the status light.
    public var health: Check.Level { checks.map(\.level).max() ?? .ok }
}

public struct Levels: Sendable {
    /// Linear peaks, in channel order.
    public var inputs: [Float] = []
    public var clipped: [Bool] = []
    public var playback: [Float] = []
    /// Seconds into the recording or playback: finer grained than the snapshot.
    public var position: Double = 0
    public init() {}
}

private func cString(_ s: String) -> UnsafePointer<CChar> { UnsafePointer(strdup(s)!) }
private func freeCString(_ p: UnsafePointer<CChar>) { free(UnsafeMutablePointer(mutating: p)) }

/// Hands a C handle between queues; ownership moves with it.
private struct Handoff<T>: @unchecked Sendable { let value: T }

/// Owns the audio device, the files and every decision about them. Independent of the UI: a frozen
/// window cannot stop a recording.
///
/// All state lives on `queue`. Anything that can block on a drive runs elsewhere.
public final class Engine: @unchecked Sendable {
    // MARK: Tuning
    static let bufferSeconds = 15.0
    static let stopReserve: Int64 = 400 << 20    // close files cleanly before the disk is really full
    static let startReserve: Int64 = 1 << 30
    static let unhealthyAfter = 5.0              // no writer progress: start another copy
    static let abandonAfter = 60.0               // no writer progress: give up on that drive
    static let createTimeout = 8.0
    static let retryAfter = 15.0
    /// History kept beyond the pre-record time. Longer than it takes to notice a dead drive, so a
    /// replacement copy starts before the failure instead of after it.
    static let historyExtra = 10.0

    // MARK: Types
    private struct Request {
        var takeID = UUID()
        var title: String
        var date: Date
        var occurrence: Occurrence?
        var stopAt: Date?
        var channels: [Channel]
        var deviceUID: String
        var rate: Double?
        var startedAt: Date?
        var gapsBefore: UInt32 = 0
        /// Where in the capture history this recording begins.
        var from: UInt64 = 0
    }
    private struct HistoryKey: Equatable { var rate: Double; var inputs: [Int32]; var seconds: Double }

    private final class Destination {
        enum State { case creating, running, finishing }
        let id = UUID()
        let role: SessionInfo.Role
        let root: String
        let takeID: UUID
        let created = Engine.uptime()
        /// Metadata writes for this drive, in order, away from the engine queue.
        let io = DispatchQueue(label: "vsc.destination.io")
        var state = State.creating
        var recorder: OpaquePointer?
        var folder: URL?
        var info: SessionInfo?
        var status = vsc_recorder_status()
        var progressAt = Engine.uptime()
        var cancelled = false
        /// Uptime of its first sample, which may predate its creation.
        var beganAt = 0.0
        var waveform: Waveform?
        init(role: SessionInfo.Role, root: String, takeID: UUID) { self.role = role; self.root = root; self.takeID = takeID }
        func healthy(_ t: Double) -> Bool {
            state == .running && status.state == VSC_REC_RUNNING && t - progressAt < Engine.unhealthyAfter
        }
    }

    private struct Playback {
        var player: OpaquePointer
        var session: SavedSession
        var rate: Double
        var tracks: [PlaybackStatus.Track]
        var playing = false
        var loop = false
        /// Frames, while looping.
        var loopRange: (UInt64, UInt64) = (0, 0)
        /// Set by hand rather than from the markers.
        var loopByHand = false
        var outputUID: String
        var callbacks: UInt64 = 0
        var callbackAt = Engine.uptime()
    }

    private struct ResumeFile: Codable {
        var title: String
        var stopAt: Date?
        var eventID: UUID?
        var eventName: String?
        var eventStart: Date?
        var heartbeat: Date
    }

    // MARK: State
    public let queue = DispatchQueue(label: "vsc.engine", qos: .userInitiated)
    private let util = DispatchQueue(label: "vsc.util", qos: .utility)
    private let logQueue = DispatchQueue(label: "vsc.log", qos: .utility)   // `util` can block on a dead drive
    private let backend: AudioBackend
    private let support: URL
    private let fallbackFolder: String
    private let clock: @Sendable () -> Date
    private let capture: OpaquePointer
    private var scheduler: Scheduler
    private var config: AppConfig
    private var timer: DispatchSourceTimer?
    private var tickCount = 0
    private let launched: Date

    private var devices: [AudioDevice] = []
    private var devicesDirty = true
    private var inputUID: String?
    private var inputRate: Double?
    private var inputError: String?
    private var inputRetryAt = 0.0
    private var callbacks: UInt64 = 0
    /// Gives a freshly started device time to deliver before it is judged.
    private var callbackAt = 0.0
    /// When audio last really arrived. The only basis for telling anyone that recording works.
    private var audioAt = -100.0
    private var audioFlowing: Bool { inputRate != nil && Self.uptime() - audioAt < 1.5 }

    private var request: Request?
    private var dests: [Destination] = []
    private var retryAt: [String: Double] = [:]
    private var freeSpace: [String: Int64?] = [:]
    private var volumes: [String: Int?] = [:]
    private var freeBusy = false
    private var freeAt = -100.0
    private var rateFixTried = false
    private var handled: [String: Date] = [:]
    private var playback: Playback?
    private var muted: Set<UUID> = []
    private var soloed: Set<UUID> = []
    /// Drawn while recording. Its zero is the moment the first copy started.
    private var liveWave: Waveform?
    private var liveOrigin = 0.0
    /// Levels from just before now, so a recording that begins in the past can draw its start.
    private var recent: [(at: Double, peaks: [Float])] = []
    private var history: HistoryKey?
    private var audioLoad = 0
    private var inputBuffer: Int?
    private var exportJob: ExportJob?
    private let exportQueue = DispatchQueue(label: "vsc.export", qos: .utility)
    private var waveformVersion = 0
    private let waveQueue = DispatchQueue(label: "vsc.waveform", qos: .utility)
    private var takePeaks: [Float] = []
    /// When any channel being recorded last carried anything but pure digital zeros.
    private var soundAt = Engine.uptime()
    static let silenceLimit = 10.0
    private var clips: [UInt64] = []
    private var events: [LogEvent] = []
    private var eventID = 0
    private var lastProblem: [String: Double] = [:]
    private var shuttingDown = false
    private var pendingWrites = 0
    /// Ended recordings whose details are still being written. A dead drive must not hold this up for long.
    private var filing = 0
    private var filingAt = 0.0
    private var isFiling: Bool { filing > 0 && Self.uptime() - filingAt < 10 }

    private let levelLock = NSLock()
    private var levelStore = Levels()
    private var waveStore: Waveform?
    private var published = Snapshot()

    /// Called on `queue` whenever something visible changed.
    public var onSnapshot: (@Sendable (Snapshot) -> Void)?
    /// Problems worth interrupting someone for. Called on `queue`.
    public var onAlert: (@Sendable (LogEvent) -> Void)?
    /// Extra app-level checks (permissions, power). Called on `queue`.
    public var extraChecks: (@Sendable () -> [Check])?

    public init(config: AppConfig, backend: AudioBackend, supportDirectory: URL, fallbackFolder: String = AppConfig.defaultFolder,
                calendar: Calendar = .current, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config
        self.backend = backend
        backend.bufferFrames = config.bufferFrames
        self.support = supportDirectory
        self.fallbackFolder = fallbackFolder
        self.clock = clock
        self.scheduler = Scheduler(calendar: calendar)
        self.capture = vsc_capture_create()
        self.launched = clock()
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: handledURL), let h = try? JSON.decoder.decode([String: Date].self, from: d) { handled = h }
    }

    static func uptime() -> Double { Double(vsc_now_ns()) / 1e9 }
    private var resumeURL: URL { support.appendingPathComponent("active-recording.json") }
    private var handledURL: URL { support.appendingPathComponent("handled-services.json") }
    private var logURL: URL { support.appendingPathComponent("events.log") }

    // MARK: Lifecycle

    /// Repairs anything a crash left behind, resumes an interrupted recording and starts supervising.
    public func start() {
        queue.async { [self] in
            applyMeters()
            let roots = allRoots, before = launched
            util.async { [weak self] in
                let fixed = SessionLibrary.recover(roots: roots, before: before)
                guard let self, !fixed.isEmpty else { return }
                self.queue.async { for s in fixed { self.log(.warning, "Recovered “\(s.info.title)” after an unexpected shutdown.") } }
            }
            resumeIfInterrupted()
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(10))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    /// Finishes every file, then calls back. Used on quit, logout and shutdown.
    public func shutdown(completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            shuttingDown = true
            exportJob?.cancel()
            unloadPlayback()
            endTake(reason: nil)
            let deadline = Self.uptime() + 20
            @Sendable func wait() {
                pollDestinations()
                if (dests.isEmpty && pendingWrites == 0 && exportJob == nil) || Self.uptime() > deadline {
                    timer?.cancel()
                    backend.stopInput()
                    completion()
                } else { queue.asyncAfter(deadline: .now() + .milliseconds(20)) { wait() } }
            }
            wait()
        }
    }

    /// Reopens the device, for example after microphone permission is granted. Ignored while recording.
    public func reopenDevice() {
        queue.async { [self] in if request == nil { stopInput(); inputRetryAt = 0 } }
    }

    public func devicesChanged() { queue.async { self.devicesDirty = true } }

    // MARK: Commands (thread-safe)

    public func update(config new: AppConfig) {
        queue.async { [self] in
            let old = config
            config = new
            if new.channels.map(\.input) != old.channels.map(\.input) { applyMeters() }
            if new.primaryFolder != old.primaryFolder || new.backupFolder != old.backupFolder { freeAt = -100; retryAt = [:] }
            if new.deviceUID != old.deviceUID || new.sampleRate != old.sampleRate, request == nil { stopInput(); inputRetryAt = 0 }
            if new.bufferFrames != old.bufferFrames {
                backend.bufferFrames = new.bufferFrames
                // Never touch a running recording: it picks the new size up when the device next starts.
                if request == nil { pausePlayback(); stopInput(); inputRetryAt = 0 }
            }
            // Changing where playback goes stops it first: never move live audio to new outputs.
            if new.stereoMix != old.stereoMix || new.mixDeviceUID != old.mixDeviceUID || new.mixOutput != old.mixOutput
                || new.playbackDeviceUID != old.playbackDeviceUID { pausePlayback() }
            applyOutputs()
            // Editing the service that is recording moves its stop time.
            if let o = request?.occurrence, let a = old.schedule.first(where: { $0.id == o.eventID }),
               let b = new.schedule.first(where: { $0.id == o.eventID }), a.stopMinute != b.stopMinute,
               let moved = scheduler.occurrence(of: b, onDayOf: o.start), moved.end > clock() {
                request?.stopAt = moved.end
                saveResume()
            }
        }
    }

    public typealias Completion = @Sendable (String?) -> Void
    private func perform(_ done: Completion?, _ body: @escaping () throws -> Void) {
        queue.async { [self] in
            do { try body(); publish(); done?(nil) } catch { publish(); done?(error.localizedDescription) }
        }
    }

    public func startRecording(title: String? = nil, _ done: Completion? = nil) {
        perform(done) { [self] in
            guard request == nil else { return }
            try beginTake(title: title ?? "Recording", occurrence: nil, stopAt: nil)
        }
    }

    public func stopRecording(_ done: Completion? = nil) {
        perform(done) { [self] in
            // Stopping by hand means "not this service", so the schedule must not start it again.
            for o in scheduler.current(config.schedule, now: clock()) { handled[o.key] = o.end }
            saveHandled()
            endTake(reason: "Recording stopped.")
        }
    }

    public func extend(minutes: Int, _ done: Completion? = nil) {
        perform(done) { [self] in
            guard let stop = request?.stopAt else { throw EngineError("Only a scheduled recording has a stop time to extend.") }
            request?.stopAt = max(stop.addingTimeInterval(Double(minutes) * 60), clock())
            saveResume()
            log(.ok, "Stop time moved by \(minutes) min.")
        }
    }

    /// Marks now while recording; otherwise marks the open recording at `seconds` or the playhead.
    public func addMarker(name: String? = nil, at seconds: Double? = nil, _ done: Completion? = nil) {
        perform(done) { [self] in
            let id = UUID(), given = name.flatMap { $0.isEmpty ? nil : $0 }
            if request != nil {
                let live = dests.filter { $0.state == .running }
                guard !live.isEmpty else { throw EngineError("Not recording yet.") }
                let label = given ?? "Marker \((live.compactMap { $0.info?.markers.count }.max() ?? 0) + 1)"
                for d in live {
                    vsc_recorder_get_status(d.recorder!, &d.status)
                    let at = Double(d.status.timeline_frames) / (d.info?.sampleRate ?? 1)
                    d.info?.markers.append(Marker(id: id, name: label, seconds: at))
                    writeInfo(d)
                }
            } else {
                guard let s = playbackStatus() else { throw EngineError("Open a recording or start recording first.") }
                let at = min(max(0, seconds ?? s.position), s.length)
                try editSavedMarkers { $0.append(Marker(id: id, name: given ?? "Marker \($0.count + 1)", seconds: at)) }
            }
        }
    }

    public func renameMarker(_ id: UUID, to name: String, _ done: Completion? = nil) {
        guard !name.isEmpty else { return }
        editMarkers(done) { m in for i in m.indices where m[i].id == id { m[i].name = name } }
    }
    public func describeMarker(_ id: UUID, note: String, color: Int?, _ done: Completion? = nil) {
        editMarkers(done) { m in for i in m.indices where m[i].id == id { m[i].note = note; m[i].color = color } }
    }
    public func deleteMarker(_ id: UUID, _ done: Completion? = nil) { editMarkers(done) { $0.removeAll { $0.id == id } } }
    public func moveMarker(_ id: UUID, to seconds: Double, _ done: Completion? = nil) {
        perform(done) { [self] in
            guard request == nil, let s = playbackStatus() else { throw EngineError("Markers can be moved after recording stops.") }
            try editSavedMarkers { m in for i in m.indices where m[i].id == id { m[i].seconds = min(max(0, seconds), s.length) } }
        }
    }

    private func editMarkers(_ done: Completion?, _ change: @escaping (inout [Marker]) -> Void) {
        perform(done) { [self] in
            if request == nil { try editSavedMarkers(change); return }
            for d in dests where d.state == .running && d.info != nil { change(&d.info!.markers); writeInfo(d) }
        }
    }

    private func editSavedMarkers(_ change: (inout [Marker]) -> Void) throws {
        guard var s = playback?.session else { throw EngineError("Open a recording first.") }
        change(&s.info.markers)
        s.info.markers.sort { $0.seconds < $1.seconds }
        try SessionLibrary.write(s.info, to: s.folder)
        playback?.session = s
        if playback?.loop == true, playback?.loopByHand == false, let p = playbackStatus() { applyLoop(at: p.position) }
    }

    public func load(_ session: SavedSession, _ done: Completion? = nil) { perform(done) { [self] in try loadPlayback(session) } }
    public func loadLatest(play: Bool = false, _ done: Completion? = nil) {
        queue.async { [self] in
            // A recording that has just been stopped is the latest one.
            if request == nil, isFiling || dests.contains(where: { $0.state == .finishing }) {
                queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [self] in loadLatest(play: play, done) }
                return
            }
            let roots = allRoots
            util.async { [self] in
                guard let s = SessionLibrary.list(roots: roots).first(where: { $0.info.status != .recording }) else { done?("There are no recordings yet."); return }
                load(s) { e in if e == nil, play { self.play(done) } else { done?(e) } }
            }
        }
    }
    /// Every folder that may hold recordings.
    public func sessions(_ f: @escaping @Sendable ([SavedSession]) -> Void) {
        queue.async { [self] in
            let roots = allRoots
            util.async { f(SessionLibrary.list(roots: roots)) }
        }
    }
    public func unload(_ done: Completion? = nil) { perform(done) { [self] in unloadPlayback() } }

    public func play(_ done: Completion? = nil) {
        perform(done) { [self] in
            // Sending old audio into a live console mid-service must be impossible.
            guard request == nil else { throw EngineError("Playback is locked while recording.") }
            guard var p = playback else { throw EngineError("Choose a recording first.") }
            guard !p.playing else { return }
            var s = vsc_player_status()
            vsc_player_get_status(p.player, &s)
            if s.finished || s.position >= s.length { vsc_player_seek(p.player, 0) }
            if config.stereoMix, config.mixDeviceUID == nil { throw EngineError("Choose where to send the stereo mix first.") }
            p.outputUID = (config.stereoMix ? config.mixDeviceUID : config.playbackDeviceUID ?? config.deviceUID) ?? ""
            try backend.startOutput(uid: p.outputUID, sampleRate: p.rate, player: p.player)
            vsc_player_set_playing(p.player, true)
            p.playing = true
            p.callbacks = 0
            p.callbackAt = Self.uptime()
            playback = p
        }
    }

    public func pause(_ done: Completion? = nil) { perform(done) { [self] in pausePlayback() } }
    public func playPause(_ done: Completion? = nil) {
        queue.async { [self] in if playback?.playing == true { pause(done) } else { play(done) } }
    }

    public func seek(to seconds: Double, _ done: Completion? = nil) {
        perform(done) { [self] in
            guard let p = playback else { throw EngineError("Choose a recording first.") }
            vsc_player_seek(p.player, UInt64(max(0, seconds) * p.rate))
            if p.loop, !p.loopByHand { applyLoop(at: max(0, seconds)) }
        }
    }

    public func skip(seconds: Double, _ done: Completion? = nil) {
        queue.async { [self] in seek(to: (playbackStatus()?.position ?? 0) + seconds, done) }
    }

    public func jumpMarker(forward: Bool, _ done: Completion? = nil) {
        queue.async { [self] in
            guard let s = playbackStatus() else { done?("Choose a recording first."); return }
            let times = s.markers.map(\.seconds).sorted()
            // Going back shortly after a marker means the one before it, like a CD player.
            let to = forward ? times.first { $0 > s.position + 0.1 } : (times.last { $0 < s.position - 2 } ?? 0)
            if let to { seek(to: to, done) } else { done?(nil) }
        }
    }

    /// Markers count from 1 in time order.
    public func goToMarker(_ number: Int, _ done: Completion? = nil) {
        queue.async { [self] in
            guard let s = playbackStatus() else { done?("Choose a recording first."); return }
            let times = s.markers.map(\.seconds).sorted()
            guard times.indices.contains(number - 1) else { done?("There is no marker \(number)."); return }
            seek(to: times[number - 1], done)
        }
    }

    /// Loops exactly this stretch.
    public func setLoop(from start: Double, to end: Double, _ done: Completion? = nil) {
        perform(done) { [self] in
            guard let s = playbackStatus() else { throw EngineError("Choose a recording first.") }
            let a = min(max(0, start), s.length), b = min(max(0, end), s.length)
            guard b - a >= 0.5 else { throw EngineError("That loop is too short.") }
            playback!.loop = true
            playback!.loopByHand = true
            loop(UInt64(a * playback!.rate), UInt64(b * playback!.rate))
        }
    }

    /// Loops the section between the markers around the playhead, or the whole recording.
    public func setLoop(_ on: Bool, _ done: Completion? = nil) {
        perform(done) { [self] in
            guard let s = playbackStatus() else { throw EngineError("Choose a recording first.") }
            playback?.loop = on
            playback?.loopByHand = false
            if on { applyLoop(at: s.position) } else { vsc_player_set_loop(playback!.player, 0, 0) }
        }
    }
    public func toggleLoop(_ done: Completion? = nil) { queue.async { [self] in setLoop(!(playback?.loop ?? false), done) } }

    public func setMuted(_ on: Bool, channel: UUID) {
        perform(nil) { [self] in if on { muted.insert(channel) } else { muted.remove(channel) }; applyGains() }
    }
    /// `only` clears every other solo first.
    public func setSolo(_ on: Bool, channel: UUID, only: Bool = false) {
        perform(nil) { [self] in
            if only { soloed = [] }
            if on { soloed.insert(channel) } else { soloed.remove(channel) }
            applyGains()
        }
    }
    public func clearSoloAndMute() { perform(nil) { [self] in soloed = []; muted = []; applyGains() } }

    private func applyGains() {
        guard let p = playback else { return }
        // A solo on a channel this recording lacks must not silence everything.
        let solo = p.tracks.contains { soloed.contains($0.channelID) }
        for t in p.tracks {
            let on = !muted.contains(t.channelID) && (!solo || soloed.contains(t.channelID))
            // Back to the console every track plays exactly as recorded; faders shape the stereo mix only.
            let g = !on ? (0, 0) : config.stereoMix ? config.channels.first { $0.id == t.channelID }?.gains ?? (1, 1) : (1, 1)
            vsc_player_set_gain(p.player, UInt32(t.id), g.0, g.1)
        }
    }

    private func applyOutputs() {
        guard let p = playback else { return }
        for i in p.tracks.indices {
            guard let now = config.channels.first(where: { $0.id == p.tracks[i].channelID }) else { continue }
            playback!.tracks[i].output = now.output
            vsc_player_set_output(p.player, UInt32(i), Int32((now.output ?? 0) - 1))
        }
        let first = config.stereoMix ? Int32(config.mixOutput - 1) : -1
        vsc_player_set_stereo(p.player, first, first < 0 ? -1 : first + 1, masterGain)
        applyGains()
    }
    private var masterGain: Float { config.mixLevel <= Channel.silence ? 0 : Float(pow(10, config.mixLevel / 20)) }

    // MARK: Export

    /// Writes a stereo mix or separate tracks into the recording's Exports folder. Muted tracks are left out.
    public func export(_ kind: ExportKind, _ range: ExportRange, _ done: @escaping @Sendable (Result<URL, Error>) -> Void) {
        queue.async { [self] in
            do {
                guard request == nil else { throw EngineError("Export is locked while recording.") }
                guard exportJob == nil else { throw EngineError("An export is already running.") }
                guard let p = playback, let s = playbackStatus() else { throw EngineError("Open a recording first.") }
                let info = p.session.info, length = UInt64(s.length * p.rate), title = SessionLibrary.safeName(info.title)
                let solo = p.tracks.contains { soloed.contains($0.channelID) }
                let sources: [ExportJob.Source] = info.tracks.map { t in
                    let path = p.session.folder.appendingPathComponent(t.file).path
                    let on = !muted.contains(t.channelID) && (!solo || soloed.contains(t.channelID)) && FileManager.default.fileExists(atPath: path)
                    let g = config.channels.first { $0.id == t.channelID }?.gains ?? (1, 1)
                    return ExportJob.Source(path: path, name: t.file, left: g.0, right: g.1, audible: on)
                }
                guard sources.contains(where: \.audible) else { throw EngineError("Every track is muted.") }
                let parts: [ExportJob.Part]
                switch range {
                case .all: parts = [.init(name: title, start: 0, frames: length)]
                case .loop:
                    guard p.loop, p.loopRange.1 > p.loopRange.0 else { throw EngineError("Set a loop first.") }
                    parts = [.init(name: title, start: p.loopRange.0, frames: p.loopRange.1 - p.loopRange.0)]
                case .songs: parts = ExportJob.songs(info.markers, rate: p.rate, length: length)
                }
                guard !parts.isEmpty, length > 0 else { throw EngineError("Add a marker at the start of each song first.") }
                let job = ExportJob(title: info.title, kind: kind, parts: parts, sources: sources, master: masterGain)
                let need = job.size(bytesPerFrame: info.bitDepth / 8), root = p.session.folder.appendingPathComponent("Exports").path
                exportJob = job
                log(.ok, "Exporting “\(info.title)”.")
                publish()
                exportQueue.async { [weak self] in
                    let result = Result { () -> URL in
                        if let free = SessionLibrary.freeBytes(root), free < need + Self.startReserve { throw EngineError("There is not enough space on the drive to export this.") }
                        let folder = try SessionLibrary.makeFolder(root: root, title: kind == .mix ? "Stereo mix" : "Tracks", date: Date())
                        do { try job.run(in: folder) } catch {
                            // Nothing in this new folder is worth keeping half finished.
                            try? FileManager.default.removeItem(at: folder)
                            throw error
                        }
                        return folder
                    }
                    guard let self else { return }
                    self.queue.async {
                        self.exportJob = nil
                        switch result {
                        case .success(let u): self.log(.ok, "Exported to \(u.path)")
                        case .failure(let e): self.log(.warning, e.localizedDescription)
                        }
                        self.publish()
                        done(result)
                    }
                }
            } catch { done(.failure(error)) }
        }
    }
    public func cancelExport() { queue.async { self.exportJob?.cancel() } }

    public func waveform() -> Waveform? { levelLock.lock(); defer { levelLock.unlock() }; return waveStore }
    private func setWaveform(_ w: Waveform?) {
        levelLock.lock(); waveStore = w; levelLock.unlock()
        waveformVersion += 1
    }

    public func levels() -> Levels { levelLock.lock(); defer { levelLock.unlock() }; return levelStore }
    public func snapshot(_ f: @escaping @Sendable (Snapshot) -> Void) { queue.async { f(self.published) } }
    public func resetClips() { queue.async { self.applyMeters() } }

    // MARK: Tick

    private func tick() {
        updateLevels()
        tickCount += 1
        guard tickCount % 5 == 1 else { return }    // the rest runs four times a second
        if tickCount % 200 == 1 { devicesDirty = true }
        if devicesDirty { devicesDirty = false; devices = backend.devices() }
        superviseSchedule()
        superviseInput()
        pollDestinations()
        ensureDestinations()
        supervisePlayback()
        refreshFreeSpace()
        if tickCount % 100 == 1, request != nil { saveResume() }
        if tickCount % 20 == 1 { audioLoad = Int((vsc_capture_load(capture) * 100).rounded(.up)) }
        publish()
    }

    private func superviseSchedule() {
        guard !shuttingDown else { return }
        let now = clock()
        if let stop = request?.stopAt, now >= stop { endTake(reason: "Scheduled recording finished.") }
        guard request == nil else { return }
        guard let o = scheduler.current(config.schedule, now: now).first(where: { handled[$0.key] == nil }) else { return }
        do {
            try beginTake(title: o.name, occurrence: o, stopAt: o.end)
            handled[o.key] = o.end
            saveHandled()
        } catch { problem("schedule", "“\(o.name)” could not start: \(error.localizedDescription)") }
    }

    private func stopInput() {
        backend.stopInput()
        inputUID = nil
        inputRate = nil
    }

    private func superviseInput() {
        let want = request?.deviceUID ?? config.deviceUID
        let t = Self.uptime()
        guard let want else { if inputUID != nil { stopInput() }; return }
        defer { keepHistory() }

        if inputUID != nil {
            let n = vsc_capture_callback_count(capture)
            if n != callbacks { callbacks = n; callbackAt = t; audioAt = t }
            if lastProblem["device"] != nil, audioFlowing {
                lastProblem["device"] = nil
                if request != nil { log(.ok, "Audio device connected.") }
            }
            let rate = backend.inputRate()
            if inputUID != want || rate == nil || t - callbackAt > 2 {
                if request != nil { problem("device", "Audio device stopped responding. Reconnecting…") }
                stopInput()
                inputRetryAt = 0
            } else if let rate, rate != inputRate {
                if let need = request?.rate, need != rate, !rateFixTried {
                    rateFixTried = true
                    log(.warning, "Sample rate changed during recording. Restoring \(Int(need)) Hz.")
                    stopInput()
                    inputRetryAt = 0
                } else {
                    inputRate = rate
                    vsc_capture_mark_restart(capture, rate)
                    if request?.rate != nil, request?.rate != rate { rollOver(to: rate) }
                }
            }
        }
        guard inputUID == nil, t >= inputRetryAt else { return }
        inputRetryAt = t + 1
        do {
            let rate = try backend.startInput(uid: want, sampleRate: request?.rate ?? config.sampleRate, capture: capture)
            inputUID = want
            inputRate = rate
            inputBuffer = backend.inputBuffer()
            inputError = nil
            callbackAt = t
            if let r = request?.rate, r != rate { rollOver(to: rate) }
        } catch {
            devicesDirty = true
            inputError = error.localizedDescription
            if request != nil { problem("device", "Recording is waiting for the audio device: \(error.localizedDescription)") }
        }
    }

    /// Keeps the last few seconds of every channel in memory while the device runs.
    private func keepHistory() {
        guard let rate = inputRate, !(request != nil && history?.rate == rate) else { return }
        let inputs = Set(config.channels.compactMap(\.input)).sorted().map { Int32($0 - 1) }
        let most = Double(ProcessInfo.processInfo.physicalMemory) / 10 / (Double(max(1, inputs.count)) * rate * 4)
        let key = HistoryKey(rate: rate, inputs: inputs, seconds: min(Double(config.preRecordSeconds) + Self.historyExtra, max(2, most)))
        guard key != history else { return }
        history = key
        request?.from = 0
        if !vsc_capture_set_history(capture, inputs, UInt32(inputs.count), rate, key.seconds) {
            log(.warning, "Not enough memory to pre-record. Recording itself is not affected.")
        }
    }

    // MARK: Recording

    private func beginTake(title: String, occurrence: Occurrence?, stopAt: Date?) throws {
        guard let uid = config.deviceUID else { throw EngineError("Choose an audio device first.") }
        let armed = config.channels.filter(config.records)
        guard !armed.isEmpty else { throw EngineError("Add at least one channel with an input first.") }
        exportJob?.cancel()         // the drive belongs to the recording now
        keepHistory()
        let now = vsc_capture_history_position(capture), before = UInt64(Double(config.preRecordSeconds) * (inputRate ?? 0))
        unloadPlayback()
        request = Request(title: title, date: clock(), occurrence: occurrence, stopAt: stopAt, channels: armed, deviceUID: uid)
        request?.from = now > before ? now - before : 0
        retryAt = [:]
        rateFixTried = false
        takePeaks = Array(repeating: 0, count: config.channels.count)
        liveWave = nil
        setWaveform(nil)
        applyMeters()
        freeAt = -100
        saveResume()
        log(.ok, "Starting “\(title)”.")
        ensureDestinations()
    }

    private func endTake(reason: String?) {
        guard request != nil else { return }
        dests.forEach(finish)
        request = nil
        try? FileManager.default.removeItem(at: resumeURL)
        if let reason { log(.ok, reason) }
    }

    /// The device insists on another sample rate: close these files and carry on in new ones.
    private func rollOver(to rate: Double) {
        log(.warning, "Sample rate is now \(Int(rate)) Hz. Continuing in a new folder.")
        dests.forEach(finish)
        liveWave = nil
        request?.rate = nil
        rateFixTried = false
        retryAt = [:]
    }

    /// The single rule for where audio goes: main and backup folders always, plus a fallback
    /// whenever neither is demonstrably being written to. Re-evaluated four times a second.
    private func ensureDestinations() {
        guard let r = request, let rate = inputRate, inputUID != nil else { return }
        let t = Self.uptime()
        func busy(_ root: String) -> Bool { dests.contains { $0.root == root && $0.state != .finishing } }
        func canTry(_ root: String) -> Bool {
            guard !busy(root), (retryAt[root] ?? 0) <= t else { return false }
            if let known = freeSpace[root], let bytes = known, bytes < Self.startReserve { return false }
            return true
        }
        if canTry(config.primaryFolder) { create(.primary, config.primaryFolder, r, rate) }
        if let b = config.backupFolder, b != config.primaryFolder, canTry(b) { create(.backup, b, r, rate) }
        let safe = dests.contains { $0.healthy(t) || ($0.state == .creating && t - $0.created < Self.createTimeout) }
        if !safe {
            let fallback = fallbackFolder == config.primaryFolder || fallbackFolder == config.backupFolder
                ? support.appendingPathComponent("Emergency Recordings").path : fallbackFolder
            if canTry(fallback) {
                problem("fallback", "The recording folder is not usable. Recording to \(fallback) instead.")
                create(.fallback, fallback, r, rate)
            }
        }
    }

    private func create(_ role: SessionInfo.Role, _ root: String, _ r: Request, _ rate: Double) {
        if request?.rate == nil { request?.rate = rate }
        let d = Destination(role: role, root: root, takeID: r.takeID)
        dests.append(d)
        let bits = config.bitDepth == 32 ? 32 : 24
        let copies = config.backupFolder == nil ? 1.0 : 2.0
        let perSecond = Double(r.channels.count) * rate * 4 * copies
        let seconds = min(Self.bufferSeconds, max(4, Double(ProcessInfo.processInfo.physicalMemory) / 5 / perSecond))
        let info = SessionInfo(takeID: r.takeID, role: role, title: r.title, startDate: clock(), sampleRate: rate, bitDepth: bits,
                               status: .recording, frames: 0, tracks: r.channels.enumerated().map { i, c in
            SessionInfo.Track(channelID: c.id, name: c.name, file: String(format: "%02d ", i + 1) + SessionLibrary.safeName(c.name) + ".wav",
                              input: c.input, output: c.output)
        })
        d.io.async { [weak self] in
            // Any of this can hang on a bad drive, which is why it is not on the engine queue.
            let result = Result { () -> (URL, OpaquePointer) in
                let folder = try SessionLibrary.makeFolder(root: root, title: r.title, date: info.startDate)
                try SessionLibrary.write(info, to: folder)
                let rec = try Self.makeRecorder(paths: info.tracks.map { folder.appendingPathComponent($0.file).path },
                                                inputs: info.tracks.map { Int32(($0.input ?? 0) - 1) },
                                                rate: rate, bits: bits, seconds: seconds)
                return (folder, rec)
            }
            guard let self else { if case .success(let (_, rec)) = result { vsc_recorder_release(rec) }; return }
            let box = Handoff(value: (d, result))
            self.queue.async { self.created(box.value.0, info, box.value.1) }
        }
    }

    private static func makeRecorder(paths: [String], inputs: [Int32], rate: Double, bits: Int, seconds: Double) throws -> OpaquePointer {
        var cfg = vsc_recorder_config(sample_rate: UInt32(rate), bits: UInt32(bits), track_count: UInt32(paths.count),
                                      buffer_seconds: seconds, sync_interval_ms: 5000)
        let c = paths.map(cString)
        defer { c.forEach(freeCString) }
        var err: Int32 = 0
        guard let r = vsc_recorder_create(&cfg, c.map(Optional.some), inputs, &err) else { throw EngineError(String(cString: strerror(err))) }
        return r
    }

    private func created(_ d: Destination, _ info: SessionInfo, _ result: Result<(URL, OpaquePointer), Error>) {
        switch result {
        case .failure(let e):
            dests.removeAll { $0 === d }
            retryAt[d.root] = Self.uptime() + Self.retryAfter
            if !d.cancelled { problem("create-\(d.root)", "Cannot record to \(d.root): \(e.localizedDescription)") }
        case .success(let (folder, rec)):
            d.recorder = rec
            d.folder = folder
            d.info = info
            var past: UInt64 = 0
            if d.cancelled || !vsc_capture_attach(capture, rec, request?.from ?? .max, &past) {
                d.state = .finishing
                vsc_recorder_request_stop(rec)
                return
            }
            d.state = .running
            d.progressAt = Self.uptime()
            // Without audio right now the history is stale and the recorder will not use it.
            let head = audioFlowing ? Double(past) / info.sampleRate : 0
            d.beganAt = d.progressAt - head
            d.info!.startDate = clock().addingTimeInterval(-head)
            if liveWave == nil {
                liveWave = Waveform()
                liveOrigin = d.beganAt
                for r in recent where r.at >= liveOrigin { draw(r.peaks, at: r.at - liveOrigin) }
            }
            if request?.startedAt == nil { request?.startedAt = d.info!.startDate }
            lastProblem["create-\(d.root)"] = nil
            if d.role != .backup { log(.ok, "Recording \(info.tracks.count) tracks to \(folder.path)") }
        }
        publish()
    }

    /// Starts closing a destination. `pollDestinations` completes it.
    private func finish(_ d: Destination) {
        switch d.state {
        case .creating: d.cancelled = true
        case .running:
            keepPeaks(d)
            vsc_capture_detach(capture, d.recorder!)
            vsc_recorder_request_stop(d.recorder!)
            d.state = .finishing
            d.progressAt = Self.uptime()
        case .finishing: break
        }
    }

    private func pollDestinations() {
        let t = Self.uptime()
        for d in dests {
            guard let rec = d.recorder else {
                // Creation that never returned: stop waiting. A late success is closed by `created`.
                if d.state == .creating, !d.cancelled, t - d.created > Self.createTimeout {
                    problem("create-\(d.root)", "No response from \(d.root).")
                    d.cancelled = true
                    retryAt[d.root] = .greatestFiniteMagnitude
                }
                continue
            }
            let before = d.status
            vsc_recorder_get_status(rec, &d.status)
            if d.status.heartbeat != before.heartbeat { d.progressAt = t }
            if d.state == .running {
                if d.status.dropped_frames > before.dropped_frames {
                    problem("drop-\(d.id)", "\(d.root) is too slow. Some audio was replaced by silence in that copy.")
                }
                if d.status.state == VSC_REC_FAILED {
                    keepPeaks(d)
                    vsc_capture_detach(capture, rec)
                    d.state = .finishing
                    retryAt[d.root] = t + Self.retryAfter
                    freeAt = -100
                    problem("fail-\(d.id)", "Writing to \(d.root) failed: \(String(cString: strerror(d.status.error))).")
                } else if let known = freeSpace[d.root], let bytes = known, bytes < Self.stopReserve {
                    problem("full-\(d.id)", "\(d.root) is full. That copy was closed safely.")
                    finish(d)
                } else if t - d.progressAt > Self.unhealthyAfter {
                    problem("stall-\(d.id)", "\(d.root) is not responding.")
                }
            }
            if d.status.state != VSC_REC_RUNNING {
                close(d, status: d.status.state == VSC_REC_FINISHED ? .complete : .incomplete)
            } else if t - d.progressAt > Self.abandonAfter {
                if d.state == .running { vsc_capture_detach(capture, rec) }
                problem("gone-\(d.id)", "Gave up on \(d.root).")
                retryAt[d.root] = .greatestFiniteMagnitude
                vsc_recorder_release(rec)
                dests.removeAll { $0 === d }
            }
        }
    }

    /// Taken the moment a copy stops, before a following recording resets the meters.
    private func keepPeaks(_ d: Destination) {
        d.waveform = liveWave?.dropping(seconds: d.beganAt - liveOrigin)
        for i in d.info!.tracks.indices {
            guard let c = config.channels.firstIndex(where: { $0.id == d.info!.tracks[i].channelID }), takePeaks.indices.contains(c) else { continue }
            d.info!.tracks[i].peakDB = takePeaks[c] > 0 ? Double(20 * log10(takePeaks[c])) : nil
            d.info!.tracks[i].clips = clips.indices.contains(c) ? clips[c] : nil
        }
    }

    private func close(_ d: Destination, status: SessionInfo.Status) {
        let rate = d.info!.sampleRate
        d.info!.status = status
        d.info!.frames = d.status.written_frames
        d.info!.droppedFrames = d.status.dropped_frames
        d.info!.gapCount = d.status.gap_count
        d.info!.gapFrames = d.status.gap_frames
        if d.info!.frames == 0, let folder = d.folder {
            // Stopped before any audio arrived: remove the empty folder made for it.
            pendingWrites += 1
            d.io.async { [self] in
                try? FileManager.default.removeItem(at: folder)
                queue.async { self.pendingWrites -= 1 }
            }
        } else {
            if let w = d.waveform?.limited(to: Double(d.info!.frames) / rate), let folder = d.folder {
                pendingWrites += 1
                d.io.async { [self] in
                    if let data = try? JSON.encoder.encode(w) { try? data.write(to: folder.appendingPathComponent(Waveform.file), options: .atomic) }
                    queue.async { self.pendingWrites -= 1 }
                }
            }
            filing += 1
            filingAt = Self.uptime()
            writeInfo(d) { self.filing -= 1; self.publish() }
        }
        vsc_recorder_release(d.recorder!)
        dests.removeAll { $0 === d }
        guard d.info!.frames > 0 else { return }
        if d.role != .backup, status == .complete { log(.ok, "Saved \(Self.time(Double(d.info!.frames) / rate)) to \(d.folder!.path)") }
    }

    private func writeInfo(_ d: Destination, then: (() -> Void)? = nil) {
        guard let info = d.info, let folder = d.folder else { return }
        pendingWrites += 1          // shutdown() waits for this to reach zero
        d.io.async { [self] in
            try? SessionLibrary.write(info, to: folder)
            queue.async { self.pendingWrites -= 1; then?() }
        }
    }

    static func time(_ s: Double) -> String {
        let n = Int(s); return String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
    }

    // MARK: Resume after a crash

    private func saveResume() {
        guard let r = request, !shuttingDown else { return }
        let f = ResumeFile(title: r.title, stopAt: r.stopAt, eventID: r.occurrence?.eventID, eventName: r.occurrence?.name,
                           eventStart: r.occurrence?.start, heartbeat: clock())
        if let d = try? JSON.encoder.encode(f) { try? d.write(to: resumeURL, options: .atomic) }
    }

    private func saveHandled() {
        let now = clock()
        handled = handled.filter { $0.value > now.addingTimeInterval(-86400) }
        if let d = try? JSON.encoder.encode(handled) { try? d.write(to: handledURL, options: .atomic) }
    }

    private func resumeIfInterrupted() {
        guard let d = try? Data(contentsOf: resumeURL), let f = try? JSON.decoder.decode(ResumeFile.self, from: d) else { return }
        try? FileManager.default.removeItem(at: resumeURL)
        let now = clock()
        let wanted = f.stopAt.map { now < $0 } ?? (now.timeIntervalSince(f.heartbeat) < 15 * 60)
        guard wanted else { return }
        var o: Occurrence?
        if let id = f.eventID, let s = f.eventStart, let e = f.stopAt { o = Occurrence(eventID: id, name: f.eventName ?? f.title, start: s, end: e) }
        do {
            try beginTake(title: f.title, occurrence: o, stopAt: f.stopAt)
            log(.warning, "The app closed unexpectedly while recording. Recording has resumed.", alert: true)
        } catch { problem("resume", "Could not resume “\(f.title)”: \(error.localizedDescription)") }
    }

    // MARK: Playback

    private func loadPlayback(_ s: SavedSession) throws {
        guard request == nil else { throw EngineError("Playback is locked while recording.") }
        unloadPlayback()
        let info = s.info
        // Follow today's patch for channels that still exist, otherwise the patch at recording time.
        let tracks = info.tracks.enumerated().map { i, t in
            let now = config.channels.first { $0.id == t.channelID }
            return PlaybackStatus.Track(id: i, channelID: t.channelID, name: t.name, output: now != nil ? now!.output : t.output)
        }
        let c: [UnsafePointer<CChar>?] = info.tracks.map { t in
            let p = s.folder.appendingPathComponent(t.file).path
            return FileManager.default.fileExists(atPath: p) ? cString(p) : nil
        }
        defer { c.compactMap { $0 }.forEach(freeCString) }
        guard c.contains(where: { $0 != nil }) else { throw EngineError("The audio files for this recording are missing.") }
        var err: Int32 = 0
        let outs = tracks.map { Int32(($0.output ?? 0) - 1) }
        guard let p = vsc_player_create(c, outs, UInt32(c.count), UInt32(info.sampleRate), 4, &err) else {
            throw EngineError("Could not open the recording: \(String(cString: strerror(err)))")
        }
        playback = Playback(player: p, session: s, rate: info.sampleRate, tracks: tracks, outputUID: "")
        applyOutputs()
        setWaveform(nil)
        waveQueue.async { [weak self] in
            let w = Waveform.load(s)
            guard let self else { return }
            self.queue.async { if self.playback?.session.folder == s.folder { self.setWaveform(w); self.publish() } }
        }
    }

    private func pausePlayback() {
        guard let p = playback, p.playing else { return }
        vsc_player_set_playing(p.player, false)
        usleep(40_000)              // let the 10 ms fade reach the converters
        backend.stopOutput()
        playback?.playing = false
    }

    private func unloadPlayback() {
        pausePlayback()
        if let p = playback { vsc_player_destroy(p.player); playback = nil; setWaveform(nil) }
    }

    private func applyLoop(at seconds: Double) {
        guard let p = playback else { return }
        var s = vsc_player_status()
        vsc_player_get_status(p.player, &s)
        let marks = p.session.info.markers.map { UInt64($0.seconds * p.rate) }.sorted()
        let at = UInt64(seconds * p.rate)
        let start = marks.last { $0 <= at } ?? 0
        let end = marks.first { $0 > at && $0 >= start + UInt64(p.rate) } ?? s.length
        loop(start, end)
    }
    private func loop(_ start: UInt64, _ end: UInt64) {
        guard let p = playback else { return }
        playback!.loopRange = (start, end)
        vsc_player_set_loop(p.player, start, end)
    }

    private func supervisePlayback() {
        guard var p = playback, p.playing else { return }
        var s = vsc_player_status()
        vsc_player_get_status(p.player, &s)
        let t = Self.uptime()
        if s.callbacks != p.callbacks { p.callbacks = s.callbacks; p.callbackAt = t; playback = p }
        if s.finished { pausePlayback() } else if t - p.callbackAt > 2 {
            // Never restarts by itself: unexpected audio in the PA is worse than silence.
            pausePlayback()
            log(.problem, "Playback stopped: the audio device is not responding.")
        } else if s.error != 0 { problem("play", "A track could not be read: \(String(cString: strerror(s.error)))") }
    }

    private func playbackStatus() -> PlaybackStatus? {
        guard let p = playback else { return nil }
        var s = vsc_player_status()
        vsc_player_get_status(p.player, &s)
        return PlaybackStatus(folder: p.session.folder, title: p.session.info.title, position: Double(s.position) / p.rate,
                              length: Double(s.length) / p.rate, loop: p.loop, loopStart: p.loop ? Double(p.loopRange.0) / p.rate : 0,
                              loopEnd: p.loop ? Double(p.loopRange.1) / p.rate : 0, markers: p.session.info.markers, tracks: p.tracks)
    }

    // MARK: Meters

    private func applyMeters() {
        let ch = config.channels.map { Int32(($0.input ?? 0) - 1) }
        vsc_capture_set_meters(capture, ch, UInt32(ch.count))
        clips = Array(repeating: 0, count: ch.count)
        if takePeaks.count != ch.count { takePeaks = Array(repeating: 0, count: ch.count) }
    }

    /// A live console always sends some noise, so pure zeros on every channel mean nothing is routed here.
    private var inputsSilent: Bool { audioFlowing && Self.uptime() - soundAt > Self.silenceLimit }

    private func updateLevels() {
        var l = Levels()
        for i in config.channels.indices {
            let v = vsc_capture_take_peak(capture, UInt32(i))
            l.inputs.append(v)
            if takePeaks.indices.contains(i), v > takePeaks[i] { takePeaks[i] = v }
            clips[i] = vsc_capture_clip_count(capture, UInt32(i))
            l.clipped.append(clips[i] > 0)
        }
        let t = Self.uptime(), peaks = audioFlowing ? l.inputs : []
        if !audioFlowing || config.channels.indices.contains(where: { config.records(config.channels[$0]) && l.inputs[$0] > 0 }) {
            soundAt = t
            lastProblem["silence"] = nil
        } else if request != nil, inputsSilent, lastProblem["silence"] == nil {
            lastProblem["silence"] = t
            log(.warning, "Recording, but every channel is silent. Check the routing to this Mac.", alert: true)
        }
        recent.append((t, peaks))
        if let first = recent.first, t - first.at > Double(config.preRecordSeconds) + 12 { recent.removeFirst(recent.count > 400 ? 2 : 1) }
        if request != nil, liveWave != nil {
            l.position = t - liveOrigin
            draw(peaks, at: l.position)
        } else if let p = playbackStatus() { l.position = p.position }
        if let p = playback { l.playback = p.tracks.indices.map { vsc_player_take_peak(p.player, UInt32($0)) } }
        levelLock.lock()
        // Smooth fall so brief peaks stay visible however rarely a client looks.
        for i in l.inputs.indices where levelStore.inputs.indices.contains(i) { l.inputs[i] = max(l.inputs[i], levelStore.inputs[i] * 0.85) }
        for i in l.playback.indices where levelStore.playback.indices.contains(i) { l.playback[i] = max(l.playback[i], levelStore.playback[i] * 0.85) }
        levelStore = l
        if request != nil, tickCount % 10 == 0 { waveStore = liveWave }
        levelLock.unlock()
    }

    private func draw(_ peaks: [Float], at seconds: Double) {
        for (i, c) in config.channels.enumerated() where config.records(c) { liveWave?.note(peaks.indices.contains(i) ? peaks[i] : 0, c.id, at: seconds) }
    }

    // MARK: Health

    private var allRoots: [String] {
        [config.primaryFolder, config.backupFolder, fallbackFolder, support.appendingPathComponent("Emergency Recordings").path].compactMap { $0 }
    }

    private func refreshFreeSpace() {
        let t = Self.uptime()
        guard !freeBusy, t - freeAt > 4 else { return }
        freeBusy = true
        freeAt = t
        let roots = Set(allRoots)
        util.async { [weak self] in
            let f = Dictionary(uniqueKeysWithValues: roots.map { ($0, SessionLibrary.freeBytes($0)) })
            let v = Dictionary(uniqueKeysWithValues: roots.map { ($0, SessionLibrary.volumeID($0)) })
            guard let self else { return }
            self.queue.async { self.freeSpace = f; self.volumes = v; self.freeBusy = false }
        }
    }

    private func bytesPerSecond() -> Double {
        let n = config.channels.filter(config.records).count
        return Double(n) * (inputRate ?? 48000) * Double(config.bitDepth == 32 ? 4 : 3)
    }

    private func hoursLeft(_ root: String) -> Double? {
        guard let known = freeSpace[root], let bytes = known, bytesPerSecond() > 0 else { return nil }
        return max(0, Double(bytes - Self.stopReserve)) / bytesPerSecond() / 3600
    }

    private func makeChecks() -> [Check] {
        var out: [Check] = []
        func add(_ id: String, _ l: Check.Level, _ t: String, _ d: String) { out.append(Check(id: id, level: l, title: t, detail: d)) }
        let dev = devices.first { $0.uid == (request?.deviceUID ?? config.deviceUID) }

        if let r = request {
            let t = Self.uptime()
            let copies = dests.filter { $0.healthy(t) }.count
            if copies == 0 || !audioFlowing { add("rec", .problem, "Not recording", "“\(r.title)” should be recording. Still trying.") }
            else if dests.contains(where: { $0.status.dropped_frames > 0 }) { add("rec", .warning, "Recording with drop-outs", "A drive could not keep up at some point.") }
            else { add("rec", .ok, "Recording", copies == 1 ? "1 copy is being written." : "\(copies) copies are being written.") }
        }

        if config.deviceUID == nil { add("device", .problem, "No audio device", "Choose the console or interface to record from.") }
        else if let e = inputError { add("device", .problem, "Audio device unavailable", e) }
        else if !audioFlowing { add("device", request == nil ? .warning : .problem, "Connecting to audio device", config.deviceName ?? "") }
        else { add("device", .ok, dev?.name ?? "Audio device", "\(dev?.inputs ?? 0) in, \(dev?.outputs ?? 0) out at \(Int(inputRate ?? 0)) Hz") }

        let armed = config.channels.filter { $0.armed || config.recordEverything }
        let bad = armed.filter { $0.input == nil || (dev != nil && $0.input! > dev!.inputs) }
        if armed.isEmpty { add("channels", .problem, "No channels", "Add channels to record.") }
        else if !bad.isEmpty { add("channels", .warning, "Check inputs", "Not available on this device: " + bad.prefix(5).map(\.name).joined(separator: ", ")) }
        else {
            let off = config.channels.count - armed.count
            add("channels", .ok, "\(armed.count) channels ready", off == 0 ? "" : off == 1 ? "1 channel is not armed and will not be recorded." : "\(off) channels are not armed and will not be recorded.")
        }

        if inputsSilent, !armed.isEmpty, bad.isEmpty {
            add("silence", .warning, "No audio arriving", "Every channel is completely silent. For Dante, check the routing in Dante Controller. For USB, check the console's USB sends. Also check that this app may use the microphone in System Settings.")
        }

        let outs = config.channels.compactMap(\.output)
        if Set(outs).count != outs.count { add("outputs", .warning, "Shared outputs", "Two channels play back to the same output.") }

        if let known = freeSpace[config.primaryFolder] {
            if known == nil { add("disk", .problem, "Recording folder unavailable", config.primaryFolder) }
            else if let h = hoursLeft(config.primaryFolder) {
                let need = request?.stopAt.map { max(0, $0.timeIntervalSince(clock())) / 3600 } ?? 3
                let text = h > 99 ? "More than 99 hours free." : String(format: "%.1f hours free.", h)
                add("disk", h < 0.25 ? .problem : h < need ? .warning : .ok, h < need ? "Low disk space" : "Disk space", text)
            }
        }
        if let b = config.backupFolder {
            if let known = freeSpace[b], known == nil { add("backup", .warning, "Backup drive unavailable", b) }
            else if let a = volumes[config.primaryFolder], let c = volumes[b], a != nil, a == c {
                add("backup", .warning, "Backup is on the same drive", "Choose a different drive to protect against a failure.")
            } else if let h = hoursLeft(b), h < 1 { add("backup", .warning, "Backup drive almost full", String(format: "%.1f hours free.", h)) }
            else { add("backup", .ok, "Backup copy on", b) }
        } else { add("backup", .ok, "Backup copy off", "Choose a second drive in Settings to protect against a drive failure.") }

        return out + (extraChecks?() ?? [])
    }

    private func log(_ level: Check.Level, _ text: String, alert: Bool = false) {
        eventID += 1
        let e = LogEvent(id: eventID, date: clock(), level: level, text: text)
        events.insert(e, at: 0)
        if events.count > 100 { events.removeLast() }
        let url = logURL
        logQueue.async {
            let line = Data("\(ISO8601DateFormatter().string(from: e.date)) [\(level)] \(text)\n".utf8)
            if let h = try? FileHandle(forWritingTo: url) { _ = try? h.seekToEnd(); try? h.write(contentsOf: line); try? h.close() }
            else { try? line.write(to: url) }
        }
        if alert || level == .problem { onAlert?(e) }
    }

    /// Logs a persistent problem once a minute instead of on every tick.
    private func problem(_ key: String, _ text: String) {
        let t = Self.uptime()
        if let last = lastProblem[key], t - last < 60 { return }
        lastProblem[key] = t
        log(.problem, text)
    }

    private func currentPhase() -> Phase {
        if request != nil {
            let t = Self.uptime()
            return audioFlowing && dests.contains { $0.healthy(t) } ? .recording : .waiting
        }
        if isFiling || dests.contains(where: { $0.state == .finishing }) { return .finishing }
        if let p = playback { return p.playing ? .playing : .paused }
        return .idle
    }

    private func publish() {
        var s = Snapshot()
        s.phase = currentPhase()
        s.devices = devices
        s.deviceConnected = audioFlowing
        s.deviceName = devices.first { $0.uid == config.deviceUID }?.name ?? config.deviceName ?? ""
        s.sampleRate = inputRate ?? 0
        s.bufferFrames = inputRate == nil ? nil : inputBuffer
        if let r = request {
            let t = Self.uptime()
            let live = dests.filter { $0.state == .running }
            s.take = TakeStatus(title: r.title, startedAt: r.startedAt ?? r.date, requestedAt: r.date, stopAt: r.stopAt, scheduled: r.occurrence != nil,
                                gaps: live.map(\.status.gap_count).max() ?? 0, markers: live.first { $0.role != .backup }?.info?.markers ?? live.first?.info?.markers ?? [],
                                destinations: live.map {
                DestinationStatus(id: $0.id, role: $0.role, folder: $0.folder!.path, healthy: $0.healthy(t), bufferFill: $0.status.buffer_fill,
                                  seconds: Double($0.status.timeline_frames) / $0.info!.sampleRate, dropped: $0.status.dropped_frames)
            })
        }
        s.playback = playbackStatus()
        s.muted = muted
        s.soloed = soloed
        s.waveformVersion = waveformVersion
        s.next = scheduler.next(config.schedule, after: clock())
        s.checks = makeChecks()
        s.events = events
        s.freeBytes = freeSpace[config.primaryFolder] ?? nil
        s.hoursLeft = hoursLeft(config.primaryFolder)
        s.audioLoad = inputRate == nil ? 0 : audioLoad
        s.export = exportJob.map { ExportStatus(title: $0.title, fraction: ($0.fraction * 100).rounded() / 100) }
        guard s != published else { return }
        published = s
        onSnapshot?(s)
    }

    /// Test hook.
    func injectFault(role: SessionInfo.Role, stall: Bool, error: Int32) {
        queue.sync { for d in dests where d.role == role { if let r = d.recorder { vsc_recorder_test_set_fault(r, stall ? 1 : 0, error) } } }
    }

    deinit { timer?.cancel(); backend.stopInput(); backend.stopOutput() }
}
