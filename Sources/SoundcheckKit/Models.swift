import Foundation

/// One row in the patch: a named track, the device input it records and the output it plays back to.
/// Inputs and outputs are 1-based, as printed on every console.
public struct Channel: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var input: Int?
    public var output: Int?
    public var armed: Bool
    /// Fader (dB) and pan (-1 left ... 1 right). Used only by the stereo mix, never when recording
    /// or when sending each track back to its own console channel.
    public var level = 0.0
    public var pan = 0.0
    /// Index into the app's palette. nil picks one by position.
    public var color: Int?
    public static let silence = -60.0

    public init(id: UUID = UUID(), name: String, input: Int?, output: Int?, armed: Bool = true) {
        self.id = id; self.name = name; self.input = input; self.output = output; self.armed = armed
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        input = try c.decodeIfPresent(Int.self, forKey: .input)
        output = try c.decodeIfPresent(Int.self, forKey: .output)
        armed = try c.decodeIfPresent(Bool.self, forKey: .armed) ?? true
        level = try c.decodeIfPresent(Double.self, forKey: .level) ?? 0
        pan = try c.decodeIfPresent(Double.self, forKey: .pan) ?? 0
        color = try c.decodeIfPresent(Int.self, forKey: .color)
    }

    /// Left and right gain. A centred track plays at its fader level on both sides.
    public var gains: (left: Float, right: Float) {
        let g = level <= Self.silence ? 0 : pow(10, level / 20), p = min(1, max(-1, pan))
        return (Float(g * min(1, 1 - p)), Float(g * min(1, 1 + p)))
    }
}

/// A service that records by itself. Either repeats on weekdays or happens once.
public struct ServiceEvent: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    /// 1 = Sunday ... 7 = Saturday. Empty means one-off on `date`.
    public var weekdays: Set<Int>
    public var date: Date?
    /// Minutes after midnight, local time. A stop at or before the start means the next day.
    public var startMinute: Int
    public var stopMinute: Int

    public init(id: UUID = UUID(), name: String, enabled: Bool = true, weekdays: Set<Int> = [],
                date: Date? = nil, startMinute: Int, stopMinute: Int) {
        self.id = id; self.name = name; self.enabled = enabled; self.weekdays = weekdays
        self.date = date; self.startMinute = startMinute; self.stopMinute = stopMinute
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public var deviceUID: String?
    public var deviceName: String?
    /// nil plays back through the recording device, which is what nearly every console wants.
    public var playbackDeviceUID: String?
    /// nil follows whatever rate the console is clocked at.
    public var sampleRate: Double?
    public var bitDepth = 24
    /// Samples the device hands over at a time. Larger rides out a busy Mac, smaller responds sooner. Recordings are the same either way.
    public var bufferFrames = AppConfig.defaultBuffer
    public static let defaultBuffer = 1024
    public static let bufferChoices = [64, 128, 256, 512, 1024, 2048, 4096]
    public var channels: [Channel] = []
    public var primaryFolder = AppConfig.defaultFolder
    public var backupFolder: String?
    public var schedule: [ServiceEvent] = []
    public var remoteEnabled = true
    public var remotePort: UInt16 = 8765
    public var remoteAllowNetwork = false
    public var remotePasscode = ""
    public var keepAwake = true
    /// Every recording begins this many seconds before it was asked for.
    public var preRecordSeconds = 10
    /// Record every channel that has an input, whatever is armed.
    public var recordEverything = false
    public var lockWhileRecording = false
    /// Playback goes to one stereo pair for listening, not to the console's channels.
    public var stereoMix = false
    public var mixDeviceUID: String?
    /// First of the two outputs.
    public var mixOutput = 1
    public var mixLevel = 0.0
    /// The project file these settings came from or were last saved to.
    public var projectPath: String?
    /// Newest first.
    public var recentProjects: [String] = []

    public static var defaultFolder: String {
        let music = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music")
        // The app's first name. Recordings already there stay together with new ones.
        let old = music.appendingPathComponent("Virtual Soundcheck").path
        return FileManager.default.fileExists(atPath: old) ? old : music.appendingPathComponent("Virtual Soundchecker").path
    }

    public init() {}

    // Every key is optional so a settings file from any other version still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ fallback: T) throws -> T { try c.decodeIfPresent(T.self, forKey: k) ?? fallback }
        deviceUID = try c.decodeIfPresent(String.self, forKey: .deviceUID)
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName)
        playbackDeviceUID = try c.decodeIfPresent(String.self, forKey: .playbackDeviceUID)
        sampleRate = try c.decodeIfPresent(Double.self, forKey: .sampleRate)
        bitDepth = try get(.bitDepth, 24)
        let buffer = try get(.bufferFrames, Self.defaultBuffer)
        bufferFrames = Self.bufferChoices.contains(buffer) ? buffer : Self.defaultBuffer
        channels = try get(.channels, [])
        primaryFolder = try get(.primaryFolder, AppConfig.defaultFolder)
        backupFolder = try c.decodeIfPresent(String.self, forKey: .backupFolder)
        schedule = try get(.schedule, [])
        remoteEnabled = try get(.remoteEnabled, true)
        remotePort = try get(.remotePort, 8765)
        remoteAllowNetwork = try get(.remoteAllowNetwork, false)
        remotePasscode = try get(.remotePasscode, "")
        keepAwake = try get(.keepAwake, true)
        preRecordSeconds = min(60, max(0, try get(.preRecordSeconds, 10)))
        recordEverything = try get(.recordEverything, false)
        lockWhileRecording = try get(.lockWhileRecording, false)
        stereoMix = try get(.stereoMix, false)
        mixDeviceUID = try c.decodeIfPresent(String.self, forKey: .mixDeviceUID)
        mixOutput = max(1, try get(.mixOutput, 1))
        mixLevel = try get(.mixLevel, 0)
        projectPath = try c.decodeIfPresent(String.self, forKey: .projectPath)
        recentProjects = try get(.recentProjects, [])
    }

    public func records(_ c: Channel) -> Bool { c.input != nil && (c.armed || recordEverything) }

    /// Makes `url` the current project and puts it first in the recent list.
    public mutating func setProject(_ url: URL) {
        projectPath = url.path
        recentProjects = [url.path] + recentProjects.filter { $0 != url.path }.prefix(7)
    }

    /// Adds channels one-to-one after the highest input in use.
    public mutating func addChannels(_ count: Int) {
        let next = (channels.compactMap(\.input).max() ?? 0) + 1
        for n in next..<(next + max(0, count)) { channels.append(Channel(name: "Ch \(n)", input: n, output: n)) }
    }

    /// Renames channels in order from pasted text (one name per line, or a comma/tab separated row).
    public mutating func applyNames(_ text: String) {
        let names = text.components(separatedBy: CharacterSet(charactersIn: "\n\r\t,"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for (i, name) in names.enumerated() {
            if i >= channels.count { addChannels(1) }
            channels[i].name = name
        }
    }
}

public struct Marker: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var seconds: Double
    public var note = ""
    /// Index into the app's palette. nil is yellow.
    public var color: Int?
    public init(id: UUID = UUID(), name: String, seconds: Double) { self.id = id; self.name = name; self.seconds = seconds }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        seconds = try c.decode(Double.self, forKey: .seconds)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        color = try c.decodeIfPresent(Int.self, forKey: .color)
    }
}

/// Stored as `session.json` beside the audio.
public struct SessionInfo: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case recording, complete, recovered, incomplete }
    public enum Role: String, Codable, Sendable { case primary, backup, fallback }
    public struct Track: Codable, Equatable, Sendable {
        public var channelID: UUID
        public var name: String
        public var file: String
        public var input: Int?
        public var output: Int?
        public var peakDB: Double?
        public var clips: UInt64?
    }
    public var version = 1
    public var takeID: UUID
    public var role: Role
    public var title: String
    public var startDate: Date
    public var sampleRate: Double
    public var bitDepth: Int
    public var status: Status
    public var frames: UInt64
    public var tracks: [Track]
    public var markers: [Marker] = []
    public var droppedFrames: UInt64 = 0
    public var gapCount: UInt32 = 0
    public var gapFrames: UInt64 = 0

    public var duration: Double { sampleRate > 0 ? Double(frames) / sampleRate : 0 }
    public var endDate: Date { startDate.addingTimeInterval(duration) }
}

public enum JSON {
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e
    }()
    public static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

/// Settings on disk. The previous good copy is always kept.
public final class ConfigStore: @unchecked Sendable {
    public let directory: URL
    private var file: URL { directory.appendingPathComponent("settings.json") }
    private var backup: URL { directory.appendingPathComponent("settings.backup.json") }

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func load() -> AppConfig {
        for url in [file, backup] {
            if let d = try? Data(contentsOf: url), let c = try? JSON.decoder.decode(AppConfig.self, from: d) { return c }
        }
        return AppConfig()
    }

    public func save(_ config: AppConfig) throws {
        let data = try JSON.encoder.encode(config)
        if let old = try? Data(contentsOf: file), old != data, (try? JSON.decoder.decode(AppConfig.self, from: old)) != nil {
            try? old.write(to: backup, options: .atomic)
        }
        try data.write(to: file, options: .atomic)
    }
}
