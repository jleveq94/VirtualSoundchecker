import Foundation

/// A console setup in a file of its own: device, channels, mix, audio and recording options, and the recording last open.
///
/// The schedule, the backup drive, remote control and sleep settings are not part of it. They belong to the Mac, so
/// opening a project can never cancel a service or quietly turn off a backup.
public struct Project: Codable, Equatable, Sendable {
    public static let fileExtension = "vscproject", templateExtension = "vsctemplate"
    static let kind = "virtual-soundchecker-project", version = 1

    /// Only the part of the settings that belongs to a project. Everything else is at its default.
    public private(set) var setup: AppConfig
    /// Folder of the recording that was on the timeline.
    public var recording: String?

    public init(_ config: AppConfig, recording: String? = nil) {
        setup = AppConfig()
        Self.copy(config, to: &setup)
        self.recording = recording
    }

    /// Everything a project decides. Channels keep their identity, so recordings still match them.
    private static func copy(_ a: AppConfig, to b: inout AppConfig) {
        b.deviceUID = a.deviceUID; b.deviceName = a.deviceName; b.playbackDeviceUID = a.playbackDeviceUID
        b.sampleRate = a.sampleRate; b.bitDepth = a.bitDepth; b.bufferFrames = a.bufferFrames
        b.channels = a.channels
        b.primaryFolder = a.primaryFolder
        b.preRecordSeconds = a.preRecordSeconds; b.recordEverything = a.recordEverything
        b.stereoMix = a.stereoMix; b.mixDeviceUID = a.mixDeviceUID; b.mixOutput = a.mixOutput; b.mixLevel = a.mixLevel
    }

    /// The settings after opening this project. `folderKept` is true when its recordings folder cannot be used on this
    /// Mac right now, so recordings stay where they were going.
    public func applied(to config: AppConfig) -> (config: AppConfig, folderKept: Bool) {
        var c = config
        Self.copy(setup, to: &c)
        guard !Self.usable(setup.primaryFolder) else { return (c, false) }
        c.primaryFolder = config.primaryFolder
        return (c, true)
    }

    /// A new project with nothing in it, on the same console and folder.
    public static func blank(from config: AppConfig) -> Project {
        var c = AppConfig()
        c.deviceUID = config.deviceUID; c.deviceName = config.deviceName; c.playbackDeviceUID = config.playbackDeviceUID
        c.primaryFolder = config.primaryFolder
        return Project(c)
    }

    static func usable(_ folder: String) -> Bool {
        guard folder.hasPrefix("/"), (try? SessionLibrary.requireMounted(folder)) != nil else { return false }
        var url = URL(fileURLWithPath: folder)
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        return FileManager.default.isWritableFile(atPath: url.path)
    }

    // MARK: File

    private enum Keys: String, CodingKey { case kind, version, setup, recording }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        guard try c.decodeIfPresent(String.self, forKey: .kind) == Self.kind else { throw EngineError("It is not a Virtual Soundchecker project.") }
        guard try c.decode(Int.self, forKey: .version) <= Self.version else { throw EngineError("It was made by a newer version of Virtual Soundchecker.") }
        self.init(try c.decode(AppConfig.self, forKey: .setup), recording: try c.decodeIfPresent(String.self, forKey: .recording))
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(Self.kind, forKey: .kind)
        try c.encode(Self.version, forKey: .version)
        try c.encode(setup, forKey: .setup)
        try c.encodeIfPresent(recording, forKey: .recording)
    }

    public static func read(_ url: URL) throws -> Project {
        let data = try Data(contentsOf: url)
        do { return try JSON.decoder.decode(Project.self, from: data) }
        catch let e as EngineError { throw e }
        catch { throw EngineError("The file is damaged or is not a Virtual Soundchecker project.") }
    }
    /// The old file stays intact until the new one is complete.
    public func write(to url: URL) throws { try JSON.encoder.encode(self).write(to: url, options: .atomic) }
}

/// Templates are projects without a recording, kept in one folder so they can be offered in a menu.
public struct TemplateLibrary: Sendable {
    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    public func url(_ name: String) -> URL {
        folder.appendingPathComponent(SessionLibrary.safeName(name)).appendingPathExtension(Project.templateExtension)
    }
    public func list() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .filter { $0.pathExtension == Project.templateExtension }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
    public func save(_ project: Project, as name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var p = project
        p.recording = nil
        try p.write(to: url(name))
    }
}
