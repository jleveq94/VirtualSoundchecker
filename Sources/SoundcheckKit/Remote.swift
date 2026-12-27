import Foundation

/// The remote control protocol: one JSON object per line over TCP. See docs/REMOTE_PROTOCOL.md.
public struct RemoteCommand: Decodable, Sendable {
    public var cmd: String
    public var id: Int?
    public var passcode: String?
    public var title: String?
    public var name: String?
    public var minutes: Int?
    public var seconds: Double?
    public var number: Int?
}

public struct RemoteState: Encodable, Equatable, Sendable {
    public struct Next: Encodable, Equatable, Sendable { public var name: String; public var start: Date }
    public struct Playback: Encodable, Equatable, Sendable {
        public var title: String; public var position: Double; public var length: Double; public var playing: Bool; public var loop: Bool
    }
    public struct Chan: Encodable, Equatable, Sendable { public var name: String; public var db: Double; public var clip: Bool }
    public var type = "state"
    public var phase: Phase
    public var health: String
    public var message: String
    public var title: String
    public var elapsed: Double
    /// Seconds since recording was asked for. `elapsed` is longer: it includes the pre-recorded part.
    public var sinceStart: Double
    public var remaining: Double?
    public var scheduled: Bool
    public var copies: Int
    public var markers: Int
    public var hoursLeft: Double?
    public var device: String
    public var deviceConnected: Bool
    public var next: Next?
    public var playback: Playback?
    public var channels: [Chan]

    public init(_ s: Snapshot, levels: Levels, channels: [Channel], now: Date) {
        phase = s.phase
        health = ["ok", "warning", "problem"][s.health.rawValue]
        message = s.checks.filter { $0.level == s.health && s.health != .ok }.map(\.title).first ?? "Ready"
        title = s.take?.title ?? ""
        elapsed = s.take.map { max(0, now.timeIntervalSince($0.startedAt)) } ?? 0
        sinceStart = s.take.map { max(0, now.timeIntervalSince($0.requestedAt)) } ?? 0
        remaining = s.take?.stopAt.map { max(0, $0.timeIntervalSince(now)) }
        scheduled = s.take?.scheduled ?? false
        copies = s.take?.destinations.filter(\.healthy).count ?? 0
        markers = s.take?.markers.count ?? s.playback?.markers.count ?? 0
        hoursLeft = s.hoursLeft
        device = s.deviceName
        deviceConnected = s.deviceConnected
        next = s.next.map { Next(name: $0.name, start: $0.start) }
        playback = s.playback.map { Playback(title: $0.title, position: $0.position, length: $0.length, playing: s.phase == .playing, loop: $0.loop) }
        self.channels = channels.enumerated().map { i, c in
            let v = levels.inputs.indices.contains(i) ? levels.inputs[i] : 0
            return Chan(name: c.name, db: v > 0.00001 ? (Double(20 * log10(v)) * 10).rounded() / 10 : -100,
                        clip: levels.clipped.indices.contains(i) && levels.clipped[i])
        }
    }
}

struct RemoteReply: Encodable { var type = "reply"; var id: Int?; var ok: Bool; var error: String? }

extension JSON {
    public static func line<T: Encodable>(_ v: T) -> Data {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        return ((try? e.encode(v)) ?? Data("{}".utf8)) + Data([10])
    }
}

/// One client. Transport-independent so the rules can be tested without sockets.
public final class RemoteSession {
    static let maxLine = 65536
    private let engine: Engine
    private let passcode: String
    private var buffer = Data()
    public private(set) var authorised: Bool
    private let send: @Sendable (Data) -> Void

    public init(engine: Engine, passcode: String, send: @escaping @Sendable (Data) -> Void) {
        self.engine = engine; self.passcode = passcode; self.send = send
        authorised = passcode.isEmpty
    }

    /// Returns false when the connection must be closed. Anything that is not our protocol ends it
    /// at once, so a web page cannot smuggle commands in through an HTTP request to this port.
    public func receive(_ data: Data) -> Bool {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 10) {
            let line = Data(buffer[buffer.startIndex..<nl])
            buffer = Data(buffer[buffer.index(after: nl)...])
            if line.allSatisfy({ $0 == 13 || $0 == 32 }) { continue }
            guard let c = try? JSON.decoder.decode(RemoteCommand.self, from: line) else { return false }
            if !handle(c) { return false }
        }
        return buffer.count <= Self.maxLine
    }

    private func reply(_ id: Int?, _ error: String?) { send(JSON.line(RemoteReply(id: id, ok: error == nil, error: error))) }

    private func handle(_ c: RemoteCommand) -> Bool {
        if c.cmd == "hello", c.passcode == passcode { authorised = true }
        guard authorised else { reply(c.id, "Wrong or missing passcode."); return false }
        let id = c.id, send = self.send
        let done: Engine.Completion = { e in send(JSON.line(RemoteReply(id: id, ok: e == nil, error: e))) }
        switch c.cmd {
        case "hello", "ping": reply(id, nil)
        case "record": engine.startRecording(title: c.title.flatMap { $0.isEmpty ? nil : $0 }, done)
        case "stop": engine.stopRecording(done)
        case "marker": engine.addMarker(name: c.name, done)
        case "extend": engine.extend(minutes: min(max(c.minutes ?? 15, -600), 600), done)
        case "load_latest": engine.loadLatest(done)
        case "play_latest": engine.loadLatest(play: true, done)
        case "play": engine.play(done)
        case "pause": engine.pause(done)
        case "play_pause": engine.playPause(done)
        case "unload": engine.unload(done)
        case "seek": engine.seek(to: c.seconds ?? 0, done)
        case "skip": engine.skip(seconds: c.seconds ?? 10, done)
        case "next_marker": engine.jumpMarker(forward: true, done)
        case "previous_marker": engine.jumpMarker(forward: false, done)
        case "go_to_marker": engine.goToMarker(c.number ?? 1, done)
        case "toggle_loop": engine.toggleLoop(done)
        default: reply(id, "Unknown command “\(c.cmd)”.")
        }
        return true
    }
}

#if canImport(Network)
import Network

/// TCP listener for Bitfocus Companion and other controllers.
public final class RemoteServer: @unchecked Sendable {
    private let engine: Engine
    private let queue = DispatchQueue(label: "vsc.remote")
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: (NWConnection, RemoteSession)] = [:]
    private var timer: DispatchSourceTimer?
    private var settings: (enabled: Bool, port: UInt16, network: Bool, passcode: String)?
    private var channels: [Channel] = []
    private var generation = 0
    static let maxClients = 16

    /// nil when listening, otherwise why not.
    public var onStatus: (@Sendable (String?) -> Void)?
    public init(engine: Engine) { self.engine = engine }

    public func apply(_ c: AppConfig) {
        queue.async { [self] in
            channels = c.channels
            let new = (enabled: c.remoteEnabled, port: c.remotePort, network: c.remoteAllowNetwork, passcode: c.remotePasscode)
            if let s = settings, s == new { return }
            settings = new
            restart()
        }
    }

    private func restart() {
        generation += 1
        listener?.cancel(); listener = nil
        clients.values.forEach { $0.0.cancel() }
        clients = [:]
        timer?.cancel(); timer = nil
        guard let s = settings, s.enabled else { onStatus?(nil); return }
        let gen = generation
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: s.port), s.port > 0 else { onStatus?("Invalid port."); return }
        if !s.network { params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port) }
        do {
            let l = s.network ? try NWListener(using: params, on: port) : try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] st in
                guard let self, self.generation == gen else { return }
                switch st {
                case .ready: self.onStatus?(nil)
                case .failed(let e), .waiting(let e):
                    self.onStatus?("Port \(s.port): \(e.localizedDescription)")
                    // For example the port is still held by an earlier copy of the app.
                    self.queue.asyncAfter(deadline: .now() + 3) { if self.generation == gen { self.restart() } }
                default: break
                }
            }
            listener = l
            l.start(queue: queue)
        } catch { onStatus?(error.localizedDescription) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.broadcast() }
        timer = t
        t.resume()
    }

    private func accept(_ c: NWConnection) {
        guard clients.count < Self.maxClients else { c.cancel(); return }
        let key = ObjectIdentifier(c)
        let session = RemoteSession(engine: engine, passcode: settings?.passcode ?? "") { [weak c] d in
            c?.send(content: d, completion: .contentProcessed { _ in })
        }
        clients[key] = (c, session)
        c.stateUpdateHandler = { [weak self] st in
            switch st { case .failed, .cancelled: self?.clients[key] = nil; default: break }
        }
        c.start(queue: queue)
        read(c, session, key)
    }

    private func read(_ c: NWConnection, _ s: RemoteSession, _ key: ObjectIdentifier) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, end, error in
            var open = error == nil && !end
            if let data, !s.receive(data) { open = false }
            if open { self?.read(c, s, key) } else {
                self?.clients[key] = nil
                // Lets a final error reply leave before closing.
                c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            }
        }
    }

    private func broadcast() {
        guard clients.values.contains(where: { $0.1.authorised }) else { return }
        engine.snapshot { [weak self] snap in
            guard let self else { return }
            let levels = self.engine.levels()
            self.queue.async {
                let line = JSON.line(RemoteState(snap, levels: levels, channels: self.channels, now: Date()))
                for (c, s) in self.clients.values where s.authorised { c.send(content: line, completion: .contentProcessed { _ in }) }
            }
        }
    }
}
#endif
