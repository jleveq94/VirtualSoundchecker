import Foundation

public struct Occurrence: Equatable, Sendable {
    public var eventID: UUID
    public var name: String
    public var start: Date
    public var end: Date
    public var key: String { "\(eventID.uuidString)|\(Int(start.timeIntervalSince1970))" }
    public func contains(_ d: Date) -> Bool { d >= start && d < end }
}

/// Pure date arithmetic: the caller supplies "now", so all of it is testable.
public struct Scheduler: Sendable {
    public var calendar: Calendar
    public init(calendar: Calendar = .current) { self.calendar = calendar }

    private func at(_ minute: Int, on day: Date) -> Date? {
        // Resolves times skipped by daylight saving to the next valid moment.
        calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day)
    }

    public func occurrence(of e: ServiceEvent, onDayOf date: Date) -> Occurrence? {
        let day = calendar.startOfDay(for: date)
        if e.weekdays.isEmpty {
            guard let d = e.date, calendar.isDate(d, inSameDayAs: day) else { return nil }
        } else if !e.weekdays.contains(calendar.component(.weekday, from: day)) { return nil }
        guard let start = at(e.startMinute, on: day), var end = at(e.stopMinute, on: day) else { return nil }
        if e.stopMinute <= e.startMinute {
            guard let next = calendar.date(byAdding: .day, value: 1, to: day), let n = at(e.stopMinute, on: next) else { return nil }
            end = n
        }
        return end > start ? Occurrence(eventID: e.id, name: e.name, start: start, end: end) : nil
    }

    /// Services that should be recording right now, earliest first.
    public func current(_ events: [ServiceEvent], now: Date) -> [Occurrence] {
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
        return events.filter(\.enabled).flatMap { e in
            [yesterday, now].compactMap { occurrence(of: e, onDayOf: $0) }.filter { $0.contains(now) }
        }.sorted { $0.start < $1.start }
    }

    public func next(_ events: [ServiceEvent], after now: Date) -> Occurrence? {
        events.filter(\.enabled).compactMap { e -> Occurrence? in
            if e.weekdays.isEmpty {
                guard let d = e.date, let o = occurrence(of: e, onDayOf: d), o.start > now else { return nil }
                return o
            }
            for offset in 0...8 {
                if let day = calendar.date(byAdding: .day, value: offset, to: now),
                   let o = occurrence(of: e, onDayOf: day), o.start > now { return o }
            }
            return nil
        }.min { $0.start < $1.start }
    }
}
