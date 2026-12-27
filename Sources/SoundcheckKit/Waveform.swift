import CEngine
import Foundation

/// Peak history for drawing: one byte per bin, 0 = -60 dB or less, 255 = full scale.
public struct Waveform: Codable, Equatable, Sendable {
    public static let file = "waveform.json"
    public var binSeconds: Double
    public var channels: [UUID: Data]
    public init(binSeconds: Double = 0.2, channels: [UUID: Data] = [:]) { self.binSeconds = binSeconds; self.channels = channels }

    public static func byte(_ peak: Float) -> UInt8 {
        peak > 0.001 ? UInt8(min(255, max(0, (20 * log10(peak) + 60) / 60 * 255))) : 0
    }

    /// Records a peak, filling any time that passed without audio.
    mutating func note(_ peak: Float, _ id: UUID, at seconds: Double) {
        let bin = Int(max(0, seconds) / binSeconds)
        var d = channels.removeValue(forKey: id) ?? Data()      // removed first so appending does not copy
        if d.count <= bin { d.append(Data(count: bin + 1 - d.count)) }
        d[bin] = max(d[bin], Self.byte(peak))
        channels[id] = d
    }

    func dropping(seconds: Double) -> Waveform {
        let n = Int(max(0, seconds) / binSeconds)
        return n == 0 ? self : Waveform(binSeconds: binSeconds, channels: channels.mapValues { Data($0.dropFirst(n)) })
    }

    /// Drawn on the wall clock, so it can run slightly past the audio.
    func limited(to seconds: Double) -> Waveform {
        let n = Int((max(0, seconds) / binSeconds).rounded(.up))
        return Waveform(binSeconds: binSeconds, channels: channels.mapValues { Data($0.prefix(n)) })
    }

    /// The saved overview, or one made by sampling the audio when there is none (after a crash).
    static func load(_ s: SavedSession) -> Waveform {
        if let d = try? Data(contentsOf: s.folder.appendingPathComponent(file)), let w = try? JSON.decoder.decode(Waveform.self, from: d), w.binSeconds > 0 { return w }
        let bins = 3000
        var out = Waveform(binSeconds: max(0.05, s.info.duration / Double(bins)))
        for t in s.info.tracks {
            let path = s.folder.appendingPathComponent(t.file).path
            var i = vsc_wav_info()
            guard vsc_wav_read_info(path, &i) == 0, i.channels == 1, i.bits == 24 || i.is_float,
                  let h = FileHandle(forReadingAtPath: path) else { continue }
            defer { try? h.close() }
            let width = Int(i.bits / 8), step = out.binSeconds * Double(i.sample_rate)
            var d = Data()
            for b in 0..<bins {
                let frame = UInt64(Double(b) * step)
                guard frame < i.frames, (try? h.seek(toOffset: i.data_offset + frame * UInt64(width))) != nil,
                      let raw = try? h.read(upToCount: min(1024, Int(i.frames - frame)) * width) else { break }
                var peak: Float = 0
                raw.withUnsafeBytes { p in
                    for k in 0..<(p.count / width) {
                        let v: Float = i.is_float ? p.loadUnaligned(fromByteOffset: k * 4, as: Float.self)
                            : Float(Int32(bitPattern: UInt32(p[k*3]) << 8 | UInt32(p[k*3+1]) << 16 | UInt32(p[k*3+2]) << 24) >> 8) / 8388608
                        peak = max(peak, abs(v))
                    }
                }
                d.append(byte(peak))
            }
            out.channels[t.channelID] = d
        }
        return out
    }
}
