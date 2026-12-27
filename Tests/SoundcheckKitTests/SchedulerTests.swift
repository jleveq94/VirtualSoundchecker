import XCTest
@testable import SoundcheckKit

final class SchedulerTests: XCTestCase {
    var cal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "America/New_York")!; return c }()
    func d(_ s: String) -> Date {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = cal.timeZone; f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s)!
    }

    func testWeekly() {
        let s = Scheduler(calendar: cal)
        let e = ServiceEvent(name: "9am", weekdays: [1], startMinute: 9 * 60, stopMinute: 10 * 60 + 30)
        XCTAssertTrue(s.current([e], now: d("2026-03-01 08:59")).isEmpty)          // a Sunday
        XCTAssertEqual(s.current([e], now: d("2026-03-01 09:00")).first?.end, d("2026-03-01 10:30"))
        XCTAssertTrue(s.current([e], now: d("2026-03-01 10:30")).isEmpty)
        XCTAssertTrue(s.current([e], now: d("2026-03-02 09:30")).isEmpty)
        XCTAssertEqual(s.next([e], after: d("2026-03-01 09:00"))?.start, d("2026-03-08 09:00"))   // clocks change that morning
        var off = e; off.enabled = false
        XCTAssertNil(s.next([off], after: d("2026-03-01 08:00")))
    }

    func testMidnightAndOneOff() {
        let s = Scheduler(calendar: cal)
        let e = ServiceEvent(name: "Christmas Eve", date: d("2026-12-24 12:00"), startMinute: 23 * 60, stopMinute: 60)
        XCTAssertEqual(s.current([e], now: d("2026-12-25 00:30")).first?.start, d("2026-12-24 23:00"))
        XCTAssertTrue(s.current([e], now: d("2026-12-25 01:00")).isEmpty)
        XCTAssertTrue(s.current([e], now: d("2026-12-25 23:30")).isEmpty)
        XCTAssertNil(s.next([e], after: d("2026-12-25 02:00")))
    }

    func testSkippedHour() {
        // 02:30 does not exist on 8 March 2026 in New York. The service must still happen.
        let s = Scheduler(calendar: cal)
        let e = ServiceEvent(name: "Vigil", weekdays: [1], startMinute: 150, stopMinute: 300)
        let o = s.occurrence(of: e, onDayOf: d("2026-03-08 12:00"))
        XCTAssertNotNil(o)
        XCTAssertEqual(o?.end, d("2026-03-08 05:00"))
    }
}

final class ConfigTests: XCTestCase {
    func testToleratesMissingKeysAndCorruption() throws {
        let c = try JSON.decoder.decode(AppConfig.self, from: Data(#"{"deviceUID":"x","unknown":1}"#.utf8))
        XCTAssertEqual(c.deviceUID, "x"); XCTAssertEqual(c.bitDepth, 24)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConfigStore(directory: dir)
        var a = AppConfig(); a.addChannels(3); try store.save(a)
        var b = a; b.addChannels(1); try store.save(b)
        XCTAssertEqual(store.load(), b)
        try Data("garbage".utf8).write(to: dir.appendingPathComponent("settings.json"))
        XCTAssertEqual(store.load(), a)
    }

    func testChannelHelpers() {
        var c = AppConfig(); c.addChannels(2); c.addChannels(2)
        XCTAssertEqual(c.channels.map(\.input), [1, 2, 3, 4]); XCTAssertEqual(c.channels[3].output, 4)
        c.applyNames("Kick\nSnare\n\nHat\nBass\nKeys")
        XCTAssertEqual(c.channels.map(\.name), ["Kick", "Snare", "Hat", "Bass", "Keys"])
        XCTAssertEqual(SessionLibrary.safeName("Gtr L/R: \"DI\"\n"), "Gtr L-R- -DI--")
        XCTAssertEqual(SessionLibrary.safeName(".."), "Untitled")
    }
}
