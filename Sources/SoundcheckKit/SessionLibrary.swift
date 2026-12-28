import CEngine
import Foundation

public struct SavedSession: Identifiable, Equatable, Sendable {
    public var folder: URL
    public var info: SessionInfo
    public var id: String { folder.path }
}

public enum SessionLibrary {
    public static let infoFile = "session.json"

    public static func read(_ folder: URL) -> SavedSession? {
        guard let d = try? Data(contentsOf: folder.appendingPathComponent(infoFile)),
              let i = try? JSON.decoder.decode(SessionInfo.self, from: d) else { return nil }
        return SavedSession(folder: folder, info: i)
    }

    public static func write(_ info: SessionInfo, to folder: URL) throws {
        try JSON.encoder.encode(info).write(to: folder.appendingPathComponent(infoFile), options: .atomic)
    }

    private static func all(in roots: [String]) -> [SavedSession] {
        var seen = Set<String>()
        return roots.filter { seen.insert($0).inserted }.flatMap { root -> [SavedSession] in
            let url = URL(fileURLWithPath: root, isDirectory: true)
            let kids = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            return kids.compactMap(read)
        }
    }

    /// Newest first, by when each ended: pre-record can make two recordings start at the same moment. A backup is listed only when it holds something the main copy does not.
    public static func list(roots: [String]) -> [SavedSession] {
        let sessions = all(in: roots)
        let good = Set(sessions.filter { $0.info.role != .backup && $0.info.status == .complete }.map(\.info.takeID))
        return sessions.filter { $0.info.role != .backup || !good.contains($0.info.takeID) }
            .sorted { $0.info.endDate > $1.info.endDate }
    }

    /// Repairs recordings cut off by a crash or power loss. Audio is never altered.
    /// `before` excludes anything the running app is still writing.
    @discardableResult
    public static func recover(roots: [String], before: Date) -> [SavedSession] {
        all(in: roots).compactMap { s in
            guard s.info.status == .recording, s.info.startDate < before else { return nil }
            var info = s.info
            var longest: UInt64 = 0
            for t in info.tracks {
                let path = s.folder.appendingPathComponent(t.file).path
                var wav = vsc_wav_info()
                if vsc_wav_repair(path, nil) == 0, vsc_wav_read_info(path, &wav) == 0 { longest = max(longest, wav.frames) }
            }
            info.frames = longest
            info.status = .recovered
            try? write(info, to: s.folder)
            return SavedSession(folder: s.folder, info: info)
        }
    }

    public static func safeName(_ s: String, limit: Int = 60) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        let clean = s.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return clean.isEmpty ? "Untitled" : String(clean.prefix(limit))
    }

    /// Creates a new, uniquely named folder. Never reuses an existing one.
    static func makeFolder(root: String, title: String, date: Date) throws -> URL {
        let fm = FileManager.default
        try requireMounted(root)
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm"
        let base = "\(f.string(from: date)) \(safeName(title))"
        for n in 1...999 {
            let url = rootURL.appendingPathComponent(n == 1 ? base : "\(base) (\(n))", isDirectory: true)
            if fm.fileExists(atPath: url.path) { continue }
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        throw EngineError("Too many recordings with the same name.")
    }

    /// An unplugged drive must be an error, not a stray folder on the system disk.
    static func requireMounted(_ path: String) throws {
        let parts = path.split(separator: "/")
        guard parts.first == "Volumes", parts.count >= 2 else { return }
        #if os(macOS)
        var s = statfs()
        let mount = "/Volumes/\(parts[1])"
        let on = statfs(mount, &s) == 0 ? withUnsafeBytes(of: s.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) } : "/"
        guard on.hasPrefix("/Volumes/") else { throw EngineError("The drive “\(parts[1])” is not connected.") }
        #endif
    }

    /// Free bytes on the volume holding `path`, or nil when it is unavailable.
    public static func freeBytes(_ path: String) -> Int64? {
        guard (try? requireMounted(path)) != nil else { return nil }
        var url = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        let a = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (a?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    static func volumeID(_ path: String) -> Int? {
        var url = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        return ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemNumber] as? NSNumber)?.intValue
    }
}

public struct EngineError: LocalizedError, Equatable {
    public var message: String
    public init(_ m: String) { message = m }
    public var errorDescription: String? { message }
}
