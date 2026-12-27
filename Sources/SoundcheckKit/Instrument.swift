import Foundation

/// The kind of source a channel carries, judged from its name, so colour can mean something.
public enum Instrument: CaseIterable, Sendable {
    case drums, bass, guitar, keys, vocals, speech, tracks, ambience, other

    private static let words: [(Instrument, Set<String>)] = [
        (.drums, ["kick", "kik", "snare", "snr", "hat", "hihat", "tom", "floor", "oh", "overhead", "ride", "crash", "cymbal", "cym", "drum", "perc", "percussion", "conga", "bongo", "cajon"]),
        (.guitar, ["gtr", "guitar", "acoustic", "electric", "agtr", "egtr", "banjo", "mandolin"]),
        (.bass, ["bass"]),
        (.keys, ["key", "keyboard", "piano", "pno", "synth", "organ", "pad", "rhodes", "nord"]),
        (.vocals, ["vox", "vocal", "voc", "bgv", "bv", "singer", "choir"]),
        (.speech, ["pastor", "host", "speaker", "speech", "lectern", "pulpit", "podium", "mc", "announce", "headset", "lav"]),
        (.tracks, ["track", "loop", "click", "cue", "playback", "video"]),
        (.ambience, ["amb", "ambient", "ambience", "audience", "aud", "crowd", "room"]),
    ]

    public init(name: String) {
        let found = name.lowercased().split { !$0.isLetter }.map(String.init)
        let all = Set(found + found.filter { $0.count > 3 && $0.hasSuffix("s") }.map { String($0.dropLast()) })
        self = Self.words.first { !$0.1.isDisjoint(with: all) }?.0 ?? .other
    }
}
