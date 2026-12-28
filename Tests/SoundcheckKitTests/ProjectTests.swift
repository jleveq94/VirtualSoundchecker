import XCTest
@testable import SoundcheckKit

final class ProjectTests: XCTestCase {
    var dir: URL!
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vsp-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// Every setting changed from its default.
    func full() -> AppConfig {
        var c = AppConfig()
        c.deviceUID = "x32"; c.deviceName = "X32"; c.playbackDeviceUID = "dante"; c.sampleRate = 96000; c.bitDepth = 32; c.bufferFrames = 256
        c.addChannels(3); c.applyNames("Kick,Snare"); c.channels[1].armed = false; c.channels[1].level = -6; c.channels[2].pan = 0.5; c.channels[2].color = 4
        c.primaryFolder = dir.appendingPathComponent("rec").path; c.preRecordSeconds = 30; c.recordEverything = true
        c.stereoMix = true; c.mixDeviceUID = "phones"; c.mixOutput = 3; c.mixLevel = -3
        c.backupFolder = "/backup"; c.schedule = [ServiceEvent(name: "Sunday", weekdays: [1], startMinute: 530, stopMinute: 630)]
        c.remoteEnabled = false; c.remotePort = 9000; c.remoteAllowNetwork = true; c.remotePasscode = "secret"
        c.keepAwake = false; c.lockWhileRecording = true
        return c
    }

    func testSavesAndOpens() throws {
        let c = full(), file = dir.appendingPathComponent("Sunday.vscproject")
        let p = Project(c, recording: "/rec/one")
        try p.write(to: file)
        let q = try Project.read(file)
        XCTAssertEqual(p, q)
        // The Mac's own settings stay out of the file, the passcode above all.
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("secret"))
        XCTAssertNil(q.setup.backupFolder); XCTAssertTrue(q.setup.schedule.isEmpty)
        // Opened on the settings it came from, nothing changes at all.
        XCTAssertEqual(q.applied(to: c).config, c); XCTAssertFalse(q.applied(to: c).folderKept)
    }

    func testOpeningLeavesTheMacsSettingsAlone() {
        let c = full(), other = Project(AppConfig()).applied(to: c).config
        XCTAssertTrue(other.channels.isEmpty); XCTAssertNil(other.deviceUID); XCTAssertEqual(other.bufferFrames, 1024)
        XCTAssertEqual(other.schedule, c.schedule); XCTAssertEqual(other.backupFolder, c.backupFolder)
        XCTAssertEqual(other.remotePasscode, "secret"); XCTAssertEqual(other.remotePort, 9000); XCTAssertFalse(other.remoteEnabled)
        XCTAssertFalse(other.keepAwake); XCTAssertTrue(other.lockWhileRecording)
        XCTAssertEqual(Project(other), Project(AppConfig()), "and everything else came from the project")
    }

    func testRefusesWhatItCannotRead() throws {
        let f = dir.appendingPathComponent("x.vscproject")
        for (text, reason) in [("garbage", "damaged"), ("{}", "not a Virtual"), (#"{"channels":[]}"#, "not a Virtual"),
                               (#"{"kind":"virtual-soundchecker-project","version":2,"setup":{}}"#, "newer"),
                               (#"{"kind":"virtual-soundchecker-project","version":1}"#, "damaged")] {
            try Data(text.utf8).write(to: f)
            XCTAssertThrowsError(try Project.read(f), text) { XCTAssertTrue($0.localizedDescription.contains(reason), "\(text): \($0.localizedDescription)") }
        }
        try Data(#"{"kind":"virtual-soundchecker-project","version":1,"setup":{"deviceUID":"a","later":1}}"#.utf8).write(to: f)
        XCTAssertEqual(try Project.read(f).setup.deviceUID, "a")
        XCTAssertThrowsError(try Project.read(dir.appendingPathComponent("none.vscproject")))
    }

    func testKeepsTheFolderWhenTheProjectsIsMissing() {
        var c = full(); c.primaryFolder = "nowhere/relative"
        let now = full(), r = Project(c).applied(to: now)
        XCTAssertTrue(r.folderKept); XCTAssertEqual(r.config.primaryFolder, now.primaryFolder); XCTAssertEqual(r.config.channels, c.channels)
        XCTAssertTrue(Project.usable(dir.appendingPathComponent("not/made/yet").path))
    }

    func testTemplates() throws {
        let t = TemplateLibrary(folder: dir.appendingPathComponent("Templates"))
        XCTAssertEqual(t.list(), [])
        let band = full()
        try t.save(Project(band, recording: "/rec/one"), as: "Band 10"); try t.save(Project(full()), as: "Band 2"); try t.save(Project(AppConfig()), as: "A/B")
        XCTAssertEqual(t.list().map { $0.deletingPathExtension().lastPathComponent }, ["A-B", "Band 2", "Band 10"])
        let p = try Project.read(t.url("Band 10"))
        XCTAssertNil(p.recording, "a template never opens someone's old recording"); XCTAssertEqual(p, Project(band))
        let blank = Project.blank(from: full())
        XCTAssertTrue(blank.setup.channels.isEmpty); XCTAssertEqual(blank.setup.deviceUID, "x32"); XCTAssertEqual(blank.setup.primaryFolder, full().primaryFolder)
    }

    func testRecentProjects() throws {
        var c = AppConfig()
        for i in 0..<12 { c.setProject(URL(fileURLWithPath: "/p/\(i)")) }
        c.setProject(URL(fileURLWithPath: "/p/9"))
        XCTAssertEqual(c.projectPath, "/p/9"); XCTAssertEqual(c.recentProjects, [9, 11, 10, 8, 7, 6, 5, 4].map { "/p/\($0)" })
        XCTAssertEqual(try JSON.decoder.decode(AppConfig.self, from: JSON.encoder.encode(c)), c)
    }
}
