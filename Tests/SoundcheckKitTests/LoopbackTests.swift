#if os(macOS)
import CEngine
import XCTest
@testable import SoundcheckKit

/// Real CoreAudio, end to end: plays known samples into a loopback driver (BlackHole) and records
/// them back. Runs only when VSC_LOOPBACK names the device.
final class LoopbackTests: XCTestCase {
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
        func run(_ attempt: Int) throws -> Bool {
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
                var bad = 0
                for f in 4800..<(300 * 512) where got[o + f] != value(t, f) { bad += 1 }
                // When the machine stalls, the driver skips audio and says so. Only that may be missing, and
                // everything after it must still be in place.
                XCTAssertLessThanOrEqual(UInt64(bad), st.gap_frames, "track \(t)")
            }
            vsc_capture_destroy(cap)
            print("loopback verified on \(tracks) channels of \(dev.name), skipped by the driver: \(st.gap_frames) frames")
            return st.gap_count == 0
        }
        for attempt in 1...3 where try run(attempt) { return }
        XCTFail("the driver skipped audio in every attempt")
    }
}
#endif
