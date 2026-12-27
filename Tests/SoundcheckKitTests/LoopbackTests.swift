#if os(macOS)
import CEngine
import XCTest
@testable import SoundcheckKit

/// Real CoreAudio, end to end: plays known samples into a loopback driver (BlackHole) and records
/// them back. Runs only when VSC_LOOPBACK names the device.
final class LoopbackTests: XCTestCase {
    func testBufferSizeReachesTheDevice() throws {
        guard let want = ProcessInfo.processInfo.environment["VSC_LOOPBACK"] else { throw XCTSkip("VSC_LOOPBACK not set") }
        let backend = CoreAudioBackend {}
        let dev = try XCTUnwrap(backend.devices().first { $0.name.contains(want) })
        let cap = vsc_capture_create()!
        for size in AppConfig.bufferChoices {
            backend.bufferFrames = size
            _ = try backend.startInput(uid: dev.uid, sampleRate: 48000, capture: cap)
            let before = vsc_capture_callback_count(cap)
            usleep(500_000)
            let calls = vsc_capture_callback_count(cap) - before
            print("buffer \(size): device uses \(backend.inputBuffer() ?? 0), \(calls) callbacks in half a second")
            XCTAssertEqual(backend.inputBuffer(), size)
            XCTAssertGreaterThan(calls, 0)
            backend.stopInput()
            XCTAssertNil(backend.inputBuffer())
        }
        vsc_capture_destroy(cap)
    }

    /// Describes a recording as stretches of played audio and silence, to show what a failure looks like.
    private func outline(_ got: [Int32], _ value: (Int) -> Int32, count: Int) -> String {
        var place: [Int32: Int] = [:]
        for f in 0..<count { place[value(f)] = f }
        var out: [String] = [], i = 0
        while i < got.count, out.count < 40 {
            let start = i
            if got[i] == 0 {
                while i < got.count, got[i] == 0 { i += 1 }
                out.append("\(start): \(i - start) silent")
            } else if let first = place[got[i]] {
                var f = first
                while i < got.count, got[i] == value(f) { i += 1; f += 1 }
                out.append("\(start): \(i - start) played from \(first)")
            } else {
                while i < got.count, got[i] != 0, place[got[i]] == nil { i += 1 }
                out.append("\(start): \(i - start) unknown")
            }
        }
        return out.joined(separator: "; ")
    }

    /// Follows the played samples through a recording. Returns how many silent frames interrupt them, and how many of
    /// those stand in for played audio rather than delay it. Nil if anything else differs. Played samples are never 0.
    private func silences(in got: [Int32], from start: Int, played: Range<Int>, _ value: (Int) -> Int32) -> (silent: Int, lost: Int)? {
        var at = start, f = played.lowerBound, silent = 0, lost = 0
        while f < played.upperBound {
            guard at < got.count else { return nil }
            if got[at] == value(f) { at += 1; f += 1; continue }
            var run = 0
            while at + run < got.count, got[at + run] == 0 { run += 1 }
            guard run > 0, at + run < got.count, let k = (0...run).first(where: { value(f + $0) == got[at + run] }) else { return nil }
            silent += run; lost += k; at += run; f += k
        }
        return (silent, lost)
    }

    func testPlaybackIsRecordedBitForBit() throws {
        guard let want = ProcessInfo.processInfo.environment["VSC_LOOPBACK"] else { throw XCTSkip("VSC_LOOPBACK not set") }
        let backend = CoreAudioBackend {}
        let all = backend.devices()
        print("devices:", all.map { "\($0.name) \($0.inputs)/\($0.outputs) @\($0.sampleRate)" })
        let dev = try XCTUnwrap(all.first { $0.name.contains(want) }, "devices: \(all.map(\.name))")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vsc-loop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        /// Returns true when nothing at all was missing.
        func run(_ attempt: Int, freeze: Bool = false) throws -> Bool {
            let tracks = min(dev.inputs, 16), rate = 48000

            func recorder(_ prefix: String) -> (OpaquePointer, [String]) {
                let paths = (0..<tracks).map { dir.appendingPathComponent("\(attempt)-\(prefix)\($0).wav").path }
                var cfg = vsc_recorder_config(sample_rate: UInt32(rate), bits: 24, track_count: UInt32(tracks), buffer_seconds: 4, sync_interval_ms: 1000)
                let c = paths.map { UnsafePointer(strdup($0)!) as UnsafePointer<CChar>? }
                var err: Int32 = 0
                return (vsc_recorder_create(&cfg, c, (0..<tracks).map(Int32.init), &err)!, paths)
            }
            func finish(_ r: OpaquePointer) -> vsc_recorder_status {
                var s = vsc_recorder_status(); vsc_recorder_request_stop(r)
                repeat { usleep(10_000); vsc_recorder_get_status(r, &s) } while s.state == VSC_REC_RUNNING
                vsc_recorder_release(r); return s
            }
            // A different ramp on every track.
            let cap = vsc_capture_create()!
            let (src, srcPaths) = recorder("src")
            vsc_capture_mark_restart(cap, Double(rate)); vsc_capture_attach(cap, src, UInt64.max, nil)
            func value(_ t: Int, _ f: Int) -> Int32 { Int32((f * 97 + t * 5003) % 4_000_000 + 1000) }
            var buf = [Float](repeating: 0, count: 512 * tracks)
            for b in 0..<300 {
                for i in 0..<512 { for t in 0..<tracks { buf[i * tracks + t] = Float(value(t, b * 512 + i)) / 8388608 } }
                buf.withUnsafeBufferPointer { p in
                    let v = (0..<tracks).map { vsc_in_view(data: p.baseAddress! + $0, stride: UInt32(tracks)) }
                    vsc_capture_process(cap, v, UInt32(tracks), 512, 0, Double(b * 512), true)
                }
                usleep(500)
            }
            vsc_capture_detach(cap, src); _ = finish(src)

            let (dst, dstPaths) = recorder("dst")
            XCTAssertEqual(try backend.startInput(uid: dev.uid, sampleRate: Double(rate), capture: cap), Double(rate))
            vsc_capture_attach(cap, dst, UInt64.max, nil)
            usleep(500_000)
            var err: Int32 = 0
            let cp = srcPaths.map { UnsafePointer(strdup($0)!) as UnsafePointer<CChar>? }
            let player = try XCTUnwrap(vsc_player_create(cp, (0..<tracks).map(Int32.init), UInt32(tracks), UInt32(rate), 2, &err))
            usleep(300_000)
            try backend.startOutput(uid: dev.uid, sampleRate: Double(rate), player: player)
            vsc_player_set_playing(player, true)
            if freeze {     // the whole process stops for 150 ms, as on a Mac that is badly overloaded
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", "sleep 1; kill -STOP \(getpid()); sleep 0.15; kill -CONT \(getpid())"]
                try p.run()
            }
            usleep(4_000_000)
            var ps = vsc_player_status(); vsc_player_get_status(player, &ps)
            XCTAssertTrue(ps.finished); XCTAssertEqual(ps.underruns, 0)
            backend.stopOutput(); vsc_player_destroy(player)
            vsc_capture_detach(cap, dst); let st = finish(dst); backend.stopInput()
            XCTAssertEqual(st.dropped_frames, 0)

            func load(_ p: String) throws -> [Int32] {
                let d = try Data(contentsOf: URL(fileURLWithPath: p)).dropFirst(80)
                return d.withUnsafeBytes { b in (0..<(b.count / 3)).map { Int32(bitPattern: UInt32(b[$0*3]) << 8 | UInt32(b[$0*3+1]) << 16 | UInt32(b[$0*3+2]) << 24) >> 8 } }
            }
            if freeze { XCTAssertGreaterThan(st.gap_frames, 0, "the freeze was not noticed") }
            var offset: Int?
            for t in 0..<tracks {
                let got = try load(dstPaths[t])
                if offset == nil {
                    XCTAssertTrue(got.contains { $0 != 0 }, "only silence was captured: microphone permission?")
                    // Past the fade in, find where a known run of samples landed.
                    let probe = (4800..<4810).map { value(t, $0) }
                    offset = got.indices.dropLast(10).first { got[$0] == probe[0] && Array(got[$0..<$0 + 10]) == probe }.map { $0 - 4800 }
                }
                let o = try XCTUnwrap(offset, "played samples not found")
                // When the machine stalls, the driver skips cycles and says so. The recorder writes silence for them.
                // Playback skips the same cycles, so the played audio must then carry on, with nothing else changed.
                if t == 0, st.gap_frames > 0 { print("outline: \(st.gap_count) gaps, \(st.gap_frames) frames, player ended at \(ps.position): \(outline(got, { value(t, $0) }, count: 300 * 512))") }
                let r = try XCTUnwrap(silences(in: got, from: o + 4800, played: 4800..<(300 * 512)) { value(t, $0) }, "track \(t): a sample is wrong, missing or out of order")
                XCTAssertLessThanOrEqual(UInt64(r.silent), st.gap_frames, "track \(t): more silence than the driver skipped")
                if t == 0, r.silent > 0 { print("driver skipped \(st.gap_frames) frames: \(r.silent) silent, of which \(r.lost) replaced played audio") }
            }
            vsc_capture_destroy(cap)
            print("loopback verified on \(tracks) channels of \(dev.name), skipped by the driver: \(st.gap_frames) frames")
            return st.gap_count == 0
        }
        _ = try run(0, freeze: true)
        for attempt in 1...3 where try run(attempt) { return }
        XCTFail("the driver skipped audio in every attempt")
    }
}
#endif
