import CEngine
import Foundation

public enum ExportKind: String, Sendable, CaseIterable { case mix, tracks }
public enum ExportRange: String, Sendable, CaseIterable { case all, loop, songs }

public struct ExportStatus: Equatable, Sendable {
    public var title: String
    public var fraction: Double
}

/// Writes new files from a finished recording. Never touches the recording itself.
final class ExportJob: @unchecked Sendable {
    struct Part { var name: String; var start: UInt64; var frames: UInt64 }
    struct Source { var path: String; var name: String; var left: Float; var right: Float; var audible: Bool }

    let title: String
    let kind: ExportKind, parts: [Part], sources: [Source], master: Float
    private let lock = NSLock()
    private var stop = false, done = 0.0, base = 0.0, share = 1.0

    init(title: String, kind: ExportKind, parts: [Part], sources: [Source], master: Float) {
        self.title = title; self.kind = kind; self.parts = parts; self.sources = sources; self.master = master
    }
    func cancel() { lock.lock(); stop = true; lock.unlock() }
    var fraction: Double { lock.lock(); defer { lock.unlock() }; return done }

    private func progress(_ f: Double) -> Bool { lock.lock(); defer { lock.unlock() }; done = base + f * share; return !stop }
    private func begin(_ i: Int, of n: Int) { lock.lock(); base = Double(i) / Double(n); share = 1 / Double(n); lock.unlock() }

    /// Bytes this will need.
    func size(bytesPerFrame: Int) -> Int64 {
        let frames = parts.reduce(0) { $0 + Int64($1.frames) }
        return kind == .mix ? frames * 6 : frames * Int64(bytesPerFrame * sources.filter(\.audible).count)
    }

    func run(in folder: URL) throws {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let report: vsc_progress = { p, f in Unmanaged<ExportJob>.fromOpaque(p!).takeUnretainedValue().progress(f) }
        let heard = sources.filter(\.audible)
        func check(_ e: Int32) throws { if e != 0 { throw EngineError(e == ECANCELED ? "The export was cancelled." : "Export failed: \(String(cString: strerror(e)))") } }
        for (i, p) in parts.enumerated() {
            if kind == .mix {
                begin(i, of: parts.count)
                let c: [UnsafePointer<CChar>?] = heard.map { UnsafePointer(strdup($0.path)) }
                defer { c.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
                try check(vsc_export_mix(c, heard.map(\.left), heard.map(\.right), UInt32(heard.count), master, p.start, p.frames,
                                         folder.appendingPathComponent(p.name + ".wav").path, report, context))
            } else {
                let to = parts.count == 1 ? folder : folder.appendingPathComponent(p.name, isDirectory: true)
                try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
                for (k, s) in heard.enumerated() {
                    begin(i * heard.count + k, of: parts.count * heard.count)
                    try check(vsc_export_part(s.path, p.start, p.frames, to.appendingPathComponent(s.name).path, report, context))
                }
            }
        }
    }

    /// The stretches between markers. Audio before the first marker is not a song.
    static func songs(_ markers: [Marker], rate: Double, length: UInt64) -> [Part] {
        let m = markers.sorted { $0.seconds < $1.seconds }.map { (name: $0.name, at: UInt64(max(0, $0.seconds) * rate)) }
        var out: [Part] = []
        for (i, x) in m.enumerated() {
            let end = i + 1 < m.count ? min(m[i + 1].at, length) : length
            guard end > x.at, end - x.at >= UInt64(rate) else { continue }
            out.append(Part(name: String(format: "%02d ", out.count + 1) + SessionLibrary.safeName(x.name), start: x.at, frames: end - x.at))
        }
        return out
    }
}
