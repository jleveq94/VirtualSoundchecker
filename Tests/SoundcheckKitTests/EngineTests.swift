import CEngine
import XCTest
@testable import SoundcheckKit

final class Box<T>: @unchecked Sendable {
    private let l = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { l.lock(); defer { l.unlock() }; return v } set { l.lock(); v = newValue; l.unlock() } }
}

final class EngineTests: XCTestCase {
    var dir: URL!
    var sim: SimulatedBackend!
    var config: AppConfig!
    var now: Box<Date>!
    var engine: Engine!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vsc-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        sim = SimulatedBackend(channels: 8)
        config = AppConfig()
        config.deviceUID = SimulatedBackend.uid
        config.primaryFolder = dir.appendingPathComponent("main").path
        config.addChannels(4)
        config.preRecordSeconds = 0
        now = Box(Date())
    }
    override func tearDown() {
        if let engine { let e = expectation(description: "down"); engine.shutdown { e.fulfill() }; wait(for: [e], timeout: 25) }
        engine = nil
        try? FileManager.default.removeItem(at: dir)
    }

    func boot() {
        let now = self.now!
        engine = Engine(config: config, backend: sim, supportDirectory: dir.appendingPathComponent("support"),
                        fallbackFolder: dir.appendingPathComponent("fallback").path, clock: { now.value })
        engine.start()
    }
    var snap: Snapshot {
        let b = Box(Snapshot()), s = DispatchSemaphore(value: 0)
        engine.snapshot { b.value = $0; s.signal() }; s.wait(); return b.value
    }
    func until(_ what: String, _ t: Double = 15, file: StaticString = #filePath, line: UInt = #line, _ f: (Snapshot) -> Bool) {
        let end = Date().addingTimeInterval(t)
        while Date() < end { if f(snap) { return }; usleep(30_000) }
        XCTFail("timed out: \(what)  phase=\(snap.phase) \(snap.events.map(\.text))", file: file, line: line)
    }
    /// The app is idle a moment before the last details of a recording are on disk.
    func untilFiled(file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(15)
        while Date() < end {
            if ["main", "spare", "fallback"].flatMap(sessions).allSatisfy({ $0.info.status != .recording }) { usleep(100_000); return }
            usleep(30_000)
        }
        XCTFail("a recording was never finished", file: file, line: line)
    }
    @discardableResult func call(_ f: (@escaping Engine.Completion) -> Void) -> String? {
        let b = Box<String?>(nil), s = DispatchSemaphore(value: 0)
        f { b.value = $0; s.signal() }; s.wait(); return b.value
    }
    func sessions(_ root: String) -> [SavedSession] { SessionLibrary.list(roots: [dir.appendingPathComponent(root).path]) }
    func assertAudio(_ s: SavedSession, minSeconds: Double, file: StaticString = #filePath, line: UInt = #line) {
        for t in s.info.tracks {
            var i = vsc_wav_info()
            XCTAssertEqual(vsc_wav_read_info(s.folder.appendingPathComponent(t.file).path, &i), 0, t.file, file: file, line: line)
            XCTAssertEqual(i.frames, s.info.frames, file: file, line: line)
            XCTAssertGreaterThan(Double(i.frames) / 48000, minSeconds, file: file, line: line)
        }
    }

    func testRecordsTwoCopiesWithMarkers() {
        config.backupFolder = dir.appendingPathComponent("spare").path
        config.channels[1].armed = false
        boot()
        XCTAssertNil(call { engine.startRecording(title: "Sunday / 9am", $0) })
        until("two copies") { $0.phase == .recording && $0.take?.destinations.count == 2 }
        usleep(1_000_000)
        XCTAssertNil(call { engine.addMarker(name: "Sermon", $0) })
        XCTAssertNotNil(call { engine.play($0) }, "playback must be locked while recording")
        XCTAssertNotNil(call { engine.extend(minutes: 5, $0) })
        usleep(500_000)
        call { engine.stopRecording($0) }
        until("closed") { $0.phase == .idle }
        untilFiled()
        for root in ["main", "spare"] {
            let s = sessions(root)
            XCTAssertEqual(s.count, 1)
            XCTAssertEqual(s[0].info.status, .complete)
            XCTAssertEqual(s[0].info.tracks.map(\.name), ["Ch 1", "Ch 3", "Ch 4"])
            XCTAssertEqual(s[0].info.markers.first?.name, "Sermon")
            XCTAssertGreaterThan(s[0].info.markers[0].seconds, 0.8)
            XCTAssertNotNil(s[0].info.tracks[0].peakDB)
            XCTAssertEqual(s[0].info.droppedFrames, 0)
            assertAudio(s[0], minSeconds: 1.3)
        }
        XCTAssertEqual(SessionLibrary.list(roots: [config.primaryFolder, config.backupFolder!]).count, 1)
    }

    func testUnplugAndReplugStaysOnTheClock() {
        boot(); call { engine.startRecording($0) }
        until("recording") { $0.phase == .recording }
        let began = Date()
        usleep(500_000); sim.setPresent(false)
        until("noticed") { $0.phase == .waiting && $0.health == .problem }
        usleep(1_500_000); sim.setPresent(true)
        until("back") { $0.phase == .recording }
        usleep(500_000)
        let wall = Date().timeIntervalSince(began)
        call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }; untilFiled()
        let s = sessions("main")
        XCTAssertEqual(s.count, 1, "same files continue")
        XCTAssertEqual(s[0].info.gapCount, 1)
        XCTAssertEqual(s[0].info.duration, wall, accuracy: 0.4)
    }

    func testWarnsWhenNothingIsRoutedHere() {
        sim.setSilent(true); boot(); call { engine.startRecording($0) }
        until("recording") { $0.phase == .recording }
        XCTAssertFalse(snap.checks.contains { $0.id == "silence" }, "not before it has had time to arrive")
        until("warned") { s in s.checks.contains { $0.id == "silence" && $0.level == .warning } && s.events.contains { $0.text.contains("every channel is silent") } }
        XCTAssertEqual(snap.phase, .recording, "it keeps recording")
        sim.setSilent(false); until("cleared", 3) { !$0.checks.contains { $0.id == "silence" } }
    }

    func testFrozenDriverIsRestarted() {
        boot(); call { engine.startRecording($0) }
        until("recording") { $0.phase == .recording }
        sim.setFrozen(true); until("noticed") { $0.phase == .waiting }
        for _ in 0..<40 { XCTAssertNotEqual(snap.phase, .recording, "must never claim to record while restarting"); usleep(100_000) }
        sim.setFrozen(false); until("back") { $0.phase == .recording }
    }

    func testSampleRateChangeContinuesInNewFolder() {
        boot(); call { engine.startRecording($0) }
        until("recording") { $0.phase == .recording }
        usleep(400_000); sim.setRate(96000)
        until("again") { $0.phase == .recording && $0.sampleRate == 96000 && $0.take?.destinations.count == 1 }
        usleep(400_000); call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }; untilFiled()
        XCTAssertEqual(Set(sessions("main").map(\.info.sampleRate)), [48000, 96000])
        XCTAssertTrue(sessions("main").allSatisfy { $0.info.status == .complete })
    }

    func testUnusableFolderFallsBack() throws {
        try Data().write(to: dir.appendingPathComponent("main"))      // a file where the folder should be
        boot(); call { engine.startRecording($0) }
        until("fallback") { $0.phase == .recording && $0.take?.destinations.first?.role == .fallback }
    }

    func testDriveFailureMidRecordingFallsBack() {
        boot(); call { engine.startRecording($0) }
        until("recording") { $0.phase == .recording }
        usleep(2_500_000); engine.injectFault(role: .primary, stall: false, error: ENOSPC)
        until("fallback") { $0.phase == .recording && $0.take?.destinations.first?.role == .fallback }
        usleep(1_500_000); call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }; untilFiled()
        XCTAssertEqual(sessions("main").first?.info.status, .incomplete)
        assertAudio(sessions("fallback")[0], minSeconds: 1)
    }

    func testHungDriveGetsASecondCopyAndMayRecover() {
        boot(); call { engine.startRecording($0) }
        until("recording") { $0.phase == .recording }
        engine.injectFault(role: .primary, stall: true, error: 0)
        until("fallback") { $0.take?.destinations.contains { $0.role == .fallback && $0.healthy } == true }
        engine.injectFault(role: .primary, stall: false, error: 0)
        until("both") { $0.take?.destinations.filter(\.healthy).count == 2 }
        call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }; untilFiled()
        XCTAssertEqual(sessions("main").first?.info.status, .complete)
        XCTAssertEqual(sessions("main").first?.info.droppedFrames, 0, "the buffer covered the stall")
    }

    private func event(_ from: Double, _ to: Double) -> ServiceEvent {
        // Minutes relative to noon today, with the fake clock starting at noon.
        ServiceEvent(name: "Service", date: now.value, startMinute: 720 + Int(from), stopMinute: 720 + Int(to))
    }
    private func noon() { now.value = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())! }

    func testScheduleStartsExtendsAndStops() {
        noon(); config.schedule = [event(10, 60)]; boot()
        until("next") { $0.next?.name == "Service" }
        XCTAssertEqual(snap.phase, .idle)
        now.value += 600; until("started") { $0.phase == .recording && $0.take?.scheduled == true }
        XCTAssertNil(call { engine.extend(minutes: 15, $0) })
        now.value += 50 * 60 + 5; usleep(600_000)
        XCTAssertEqual(snap.phase, .recording, "extended past the original stop")
        now.value += 15 * 60; until("stopped") { $0.phase == .idle }; untilFiled()
        XCTAssertEqual(sessions("main").first?.info.title, "Service")
    }

    func testStoppingByHandIsRespected() {
        noon(); config.schedule = [event(-5, 60)]; boot()
        until("late start") { $0.phase == .recording }
        call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }
        usleep(1_000_000); XCTAssertEqual(snap.phase, .idle)
    }

    func testManualRecordingIsNotStoppedBySchedule() {
        noon(); config.schedule = [event(5, 10)]; boot()
        call { engine.startRecording($0) }; until("recording") { $0.phase == .recording }
        now.value += 11 * 60; usleep(600_000); XCTAssertEqual(snap.phase, .recording)
    }

    func testScheduledStartWaitsForDevice() {
        noon(); config.schedule = [event(-1, 60)]; sim.setPresent(false); boot()
        until("waiting") { $0.phase == .waiting && $0.health == .problem }
        sim.setPresent(true); until("recording") { $0.phase == .recording }
    }

    func testScheduleInterruptsPlayback() {
        noon(); boot()
        call { engine.startRecording($0) }; until("recording") { $0.phase == .recording }
        usleep(700_000); call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }; untilFiled()
        XCTAssertNil(call { engine.loadLatest(play: true, $0) })
        XCTAssertNil(call { engine.toggleLoop($0) })
        until("moving") { $0.phase == .playing && ($0.playback?.position ?? 0) > 0.1 }
        config.schedule = [event(-1, 30)]; engine.update(config: config)
        until("recording wins") { $0.phase == .recording && $0.playback == nil }
    }

    func testResumesAfterCrash() throws {
        // What a crash leaves behind: a resume file and a session with a stale header.
        let support = dir.appendingPathComponent("support"), old = dir.appendingPathComponent("main/old")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let hb = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-20))
        try Data(#"{"title":"Easter","heartbeat":"\#(hb)"}"#.utf8).write(to: support.appendingPathComponent("active-recording.json"))
        var err: Int32 = 0
        var cfg = vsc_recorder_config(sample_rate: 48000, bits: 24, track_count: 1, buffer_seconds: 1, sync_interval_ms: 1000)
        let path = old.appendingPathComponent("01 Kick.wav").path
        path.withCString { p in let r = vsc_recorder_create(&cfg, [p], [0], &err); vsc_recorder_release(r) }
        usleep(200_000)
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: path)); try h.seekToEnd(); try h.write(contentsOf: Data(count: 48000 * 3)); try h.close()
        let info = SessionInfo(takeID: UUID(), role: .primary, title: "Easter", startDate: Date().addingTimeInterval(-60), sampleRate: 48000, bitDepth: 24,
                               status: .recording, frames: 0, tracks: [.init(channelID: UUID(), name: "Kick", file: "01 Kick.wav", input: 1, output: 1)])
        try SessionLibrary.write(info, to: old)
        boot()
        until("resumed") { $0.phase == .recording && $0.take?.title == "Easter" }
        until("repaired") { _ in SessionLibrary.read(old)?.info.status == .recovered }
        XCTAssertEqual(SessionLibrary.read(old)?.info.frames, 48000)
    }

    func testMixMarkersAndWaveform() {
        config.channels[3].armed = false
        boot(); call { engine.startRecording($0) }; until("recording") { $0.phase == .recording }
        let ids = config.channels.map(\.id)
        engine.setMuted(true, channel: ids[0])           // must not affect what is recorded
        XCTAssertNil(call { engine.addMarker(name: "One", $0) })
        XCTAssertNil(call { engine.renameMarker(snap.take!.markers[0].id, to: "Opener", $0) })
        usleep(2_500_000); XCTAssertGreaterThan(engine.waveform()?.channels[ids[0]]?.count ?? 0, 5)
        call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }; untilFiled()
        let s = sessions("main")[0]
        XCTAssertEqual(s.info.markers.map(\.name), ["Opener"])
        XCTAssertGreaterThan(s.info.tracks[0].peakDB ?? -100, -60)
        XCTAssertNil(call { engine.load(s, $0) })
        until("waveform") { _ in engine.waveform() != nil }
        let w = engine.waveform()!
        XCTAssertEqual(Set(w.channels.keys), Set(ids[0..<3]))
        XCTAssertEqual(Double(w.channels[ids[1]]!.count) * w.binSeconds, s.info.duration, accuracy: 0.5)
        XCTAssertTrue(w.channels[ids[1]]!.contains { $0 > 100 })
        try! FileManager.default.removeItem(at: s.folder.appendingPathComponent(Waveform.file))
        XCTAssertTrue(Waveform.load(s).channels[ids[1]]!.contains { $0 > 100 }, "rebuilt from audio")

        XCTAssertNil(call { engine.addMarker(name: "Late", at: 2, $0) })
        XCTAssertNil(call { engine.addMarker(at: 1, $0) })
        let m = snap.playback!.markers
        XCTAssertNil(call { engine.moveMarker(m.last!.id, to: 0.5, $0) }); XCTAssertNil(call { engine.deleteMarker(m[0].id, $0) })
        XCTAssertEqual(SessionLibrary.read(s.folder)!.info.markers.map(\.seconds), [0.5, 1])

        func heard() -> [Bool] {
            engine.seek(to: 0.2); XCTAssertNil(call { engine.play($0) }); usleep(300_000)
            var h = [false, false, false]
            for _ in 0..<12 { for (i, v) in engine.levels().playback.enumerated() where v > 0.0001 { h[i] = true }; usleep(50_000) }
            call { engine.pause($0) }; usleep(3_200_000)   // let the meters fall
            return h
        }
        XCTAssertEqual(heard(), [false, true, true])
        engine.setSolo(true, channel: ids[2]); XCTAssertEqual(heard(), [false, false, true])
        engine.setSolo(true, channel: ids[3], only: true); XCTAssertEqual(heard(), [false, true, true], "solo on an absent track is ignored")
    }

    func testBeginsBeforeItWasAskedTo() {
        config.preRecordSeconds = 2
        config.backupFolder = dir.appendingPathComponent("spare").path
        config.channels[2].armed = false; config.recordEverything = true
        boot(); until("device") { $0.deviceConnected }; usleep(3_000_000)
        call { engine.startRecording($0) }; until("two copies") { $0.phase == .recording && $0.take?.destinations.count == 2 }
        until("the playhead starts in the past", 2) { _ in engine.levels().position > 1.9 }     // set by the next 50 ms tick
        let state = RemoteState(snap, levels: engine.levels(), channels: config.channels, now: now.value)
        XCTAssertEqual(state.elapsed - state.sinceStart, 2, accuracy: 0.3, "a held Record button must not see an old recording")
        usleep(1_000_000); call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }; untilFiled()
        let a = sessions("main")[0], b = sessions("spare")[0]
        XCTAssertEqual(a.info.tracks.count, 4, "record everything ignores arming")
        XCTAssertGreaterThan(a.info.duration, 2.9); XCTAssertLessThan(a.info.duration, 4.5)
        XCTAssertEqual(a.info.gapCount, 0); assertAudio(a, minSeconds: 2.9)
        // Both copies begin on the same sample, although their files opened at different times.
        func head(_ s: SavedSession) -> Data { try! Data(contentsOf: s.folder.appendingPathComponent(s.info.tracks[1].file)).subdata(in: 80..<(80 + 48000 * 3 * 2)) }
        XCTAssertEqual(head(a), head(b)); XCTAssertTrue(head(a).contains { $0 != 0 })
        XCTAssertTrue(Waveform.load(a).channels[config.channels[1].id]!.prefix(5).contains { $0 > 0 }, "the start is drawn too")
    }

    func testReplacementCopyLosesNothing() {
        boot(); until("device") { $0.deviceConnected }
        call { engine.startRecording($0) }; until("recording") { $0.phase == .recording }
        usleep(3_000_000); engine.injectFault(role: .primary, stall: false, error: ENXIO)
        until("fallback") { $0.phase == .recording && $0.take?.destinations.first?.role == .fallback }
        usleep(1_000_000); call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }; untilFiled()
        let a = sessions("main")[0], b = sessions("fallback")[0]
        func raw(_ s: SavedSession) -> Data { Data(try! Data(contentsOf: s.folder.appendingPathComponent(s.info.tracks[0].file)).dropFirst(80)) }
        let kept = raw(a), next = raw(b)
        XCTAssertGreaterThan(kept.count, 48000 * 3)
        XCTAssertEqual(next.prefix(48000 * 3), kept.prefix(48000 * 3), "it starts again from the very beginning")
    }

    func testStereoMixLoopAndExport() throws {
        boot(); call { engine.startRecording($0) }; until("recording") { $0.phase == .recording }
        usleep(1_500_000); XCTAssertNil(call { engine.addMarker(name: "Song: One", $0) }); usleep(1_600_000); XCTAssertNil(call { engine.addMarker(name: "Two", $0) }); usleep(1_600_000)
        XCTAssertNotNil(exported(.mix, .all).1, "locked while recording")
        call { engine.stopRecording($0) }; until("closed") { $0.phase == .idle }; untilFiled()
        XCTAssertNil(call { engine.loadLatest($0) })
        config.stereoMix = true; engine.update(config: config)
        XCTAssertNotNil(call { engine.play($0) }, "needs a device for the mix")
        config.mixDeviceUID = SimulatedBackend.uid; config.mixOutput = 7; config.channels[0].level = -60; engine.update(config: config)
        XCTAssertNil(call { engine.play($0) }); usleep(700_000)
        XCTAssertEqual(engine.levels().playback[0], 0, accuracy: 0.0001); XCTAssertTrue(engine.levels().playback[1...].contains { $0 > 0.0001 })
        config.stereoMix = false; engine.update(config: config); until("switching outputs pauses") { $0.phase == .paused }

        XCTAssertNotNil(call { engine.setLoop(from: 1, to: 1.1, $0) })
        XCTAssertNil(call { engine.setLoop(from: 1, to: 2, $0) })
        XCTAssertEqual(snap.playback?.loopStart ?? 0, 1, accuracy: 0.001); XCTAssertEqual(snap.playback?.loopEnd ?? 0, 2, accuracy: 0.001)
        engine.seek(to: 1.8); XCTAssertNil(call { engine.play($0) }); usleep(1_500_000)
        XCTAssertLessThan(snap.playback!.position, 2.01); call { engine.pause($0) }
        XCTAssertNil(call { engine.goToMarker(2, $0) }); XCTAssertEqual(snap.playback!.position, snap.playback!.markers[1].seconds, accuracy: 0.01)
        XCTAssertNotNil(call { engine.goToMarker(3, $0) })

        func names(_ u: URL?) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: XCTUnwrap(u).path).sorted() }
        XCTAssertEqual(try names(exported(.mix, .songs).0), ["01 Song- One.wav", "02 Two.wav"])
        engine.setMuted(true, channel: config.channels[1].id)
        let part = exported(.tracks, .loop).0
        XCTAssertEqual(try names(part), ["01 Ch 1.wav", "03 Ch 3.wav", "04 Ch 4.wav"])
        var i = vsc_wav_info(); XCTAssertEqual(vsc_wav_read_info(part!.appendingPathComponent("01 Ch 1.wav").path, &i), 0); XCTAssertEqual(i.frames, 48000)
        engine.describeMarker(snap.playback!.markers[0].id, note: "Key of G", color: 3); until("noted") { $0.playback?.markers[0].note == "Key of G" }
        XCTAssertEqual(sessions("main").count, 1, "exports are not mistaken for recordings")
    }
    private func exported(_ k: ExportKind, _ r: ExportRange) -> (URL?, String?) {
        let b = Box<(URL?, String?)>((nil, nil)), s = DispatchSemaphore(value: 0)
        engine.export(k, r) { x in switch x { case .success(let u): b.value = (u, nil); case .failure(let e): b.value = (nil, e.localizedDescription) }; s.signal() }
        s.wait(); return b.value
    }

    /// The app opens the newest recording as soon as it is idle, so by then it must be complete on disk.
    func testIdleMeansFiled() {
        boot(); until("ready") { $0.deviceConnected }
        for i in 1...12 {
            now.value += 60         // the tests' clock stands still by itself
            XCTAssertNil(call { engine.startRecording(title: "Take \(i)", $0) }); until("recording") { $0.phase == .recording }
            usleep(300_000)
            XCTAssertNil(call { engine.stopRecording($0) })
            if i.isMultiple(of: 2) {        // Companion does not wait for idle
                XCTAssertNil(call { engine.loadLatest($0) }); XCTAssertEqual(snap.playback?.title, "Take \(i)")
            } else {
                while snap.phase != .idle { usleep(1000) }
                XCTAssertFalse(sessions("main").contains { $0.info.status == .recording }, "take \(i)")
            }
        }
    }

    /// Soon after the app opens, pre-record reaches back to the same moment for both.
    func testLatestWithPreRecord() {
        config.preRecordSeconds = 10
        boot(); until("ready") { $0.deviceConnected }
        for i in 1...3 {
            usleep(1_200_000); now.value = Date()
            XCTAssertNil(call { engine.startRecording(title: "Take \(i)", $0) }); until("recording") { $0.phase == .recording }
            XCTAssertNil(call { engine.stopRecording($0) }); XCTAssertNil(call { engine.loadLatest($0) })
            XCTAssertEqual(snap.playback?.title, "Take \(i)")
        }
    }

    func testBufferSizeCanChange() throws {
        boot(); until("ready") { $0.deviceConnected && $0.bufferFrames == 1024 }
        for size in [64, 4096] {
            config.bufferFrames = size; engine.update(config: config)
            until("\(size)") { $0.deviceConnected && $0.bufferFrames == size }
            XCTAssertNil(call { engine.startRecording(title: "Buffer \(size)", $0) })
            until("recording") { $0.phase == .recording }
            // A change during a recording must not disturb it.
            config.bufferFrames = 512; engine.update(config: config)
            usleep(1_500_000)
            XCTAssertEqual(snap.bufferFrames, size); XCTAssertEqual(snap.take?.gaps, 0)
            XCTAssertNil(call { engine.stopRecording($0) })
            until("saved") { $0.phase == .idle }; untilFiled()
        }
        let saved = sessions("main")
        XCTAssertEqual(saved.count, 2)
        for s in saved { assertAudio(s, minSeconds: 1); XCTAssertEqual(s.info.droppedFrames, 0) }
        XCTAssertEqual(try JSON.decoder.decode(AppConfig.self, from: Data(#"{"bufferFrames": 7}"#.utf8)).bufferFrames, 1024)
    }

    func testOlderSettingsStillLoad() throws {
        let old = #"{"channels":[{"id":"\#(UUID().uuidString)","name":"Kick","input":1,"output":2,"armed":false}],"schedule":[]}"#
        let c = try JSON.decoder.decode(AppConfig.self, from: Data(old.utf8))
        XCTAssertEqual(c.channels[0].gains.left, 1); XCTAssertEqual(c.channels[0].gains.right, 1); XCTAssertEqual(c.preRecordSeconds, 10); XCTAssertFalse(c.stereoMix)
        XCTAssertEqual(try JSON.decoder.decode(AppConfig.self, from: JSON.encoder.encode(c)), c)
    }

    func testRemoteRules() {
        boot()
        let out = Box<[String]>([])
        func session(_ pass: String) -> RemoteSession { RemoteSession(engine: engine, passcode: pass) { d in out.value += [String(decoding: d, as: UTF8.self)] } }
        XCTAssertFalse(session("").receive(Data("POST / HTTP/1.1\r\n\r\n{\"cmd\":\"record\"}\n".utf8)))
        XCTAssertFalse(session("abc").receive(Data("{\"cmd\":\"record\"}\n".utf8)))
        XCTAssertFalse(session("abc").receive(Data("{\"cmd\":\"hello\",\"passcode\":\"x\"}\n".utf8)))
        XCTAssertFalse(session("").receive(Data(count: 70000)))
        usleep(300_000); XCTAssertEqual(snap.phase, .idle)
        let s = session("abc")
        XCTAssertTrue(s.receive(Data("{\"cmd\":\"hello\",\"passcode\":\"abc\"}\n{\"cmd\":\"rec".utf8)))
        XCTAssertTrue(s.receive(Data("ord\",\"title\":\"Remote\"}\n".utf8)))
        until("remote start") { $0.phase == .recording && $0.take?.title == "Remote" }
        XCTAssertTrue(s.receive(Data("{\"cmd\":\"dance\"}\n".utf8)))
        XCTAssertTrue(out.value.last!.contains("Unknown command"))
        let state = RemoteState(snap, levels: engine.levels(), channels: config.channels, now: now.value)
        XCTAssertEqual(state.channels.count, 4); XCTAssertEqual(state.copies, 1)
        XCTAssertTrue(String(decoding: JSON.line(state), as: UTF8.self).contains("\"phase\":\"recording\""))
    }
}
