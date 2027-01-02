internal import Containers
internal import CustomDump
internal import Foundation
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct TumblingWindowsTests {
    private enum Count: String, Codable { case requested }

    @Test func retainsCalendarPeriodsAndWeightsSamplesByTheirMultiplicity() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 9)))
        let horizon = CalendarPeriods(.day, count: 2, ending: date, in: calendar)
        let first = try #require(horizon.starts.last)
        expectNoDifference(date.timeIntervalSince(first), 23 * 3600)
        var records = TumblingWindows<String, Int, Count>()
        records.observe([1], during: horizon)
        records.record(.requested, for: "a", by: 2, source: 1, in: first)
        let stream = records.sample(.seconds(1), for: "a", source: 1, in: first, at: ContinuousClock.now, after: [], lengths: 2...3, within: .zero ... .seconds(1))
        records.sample(.seconds(3), for: "a", source: 1, in: date, at: ContinuousClock.now, after: stream, lengths: 2...3, within: .zero ... .seconds(1))
        let point = try #require(records.summary(in: horizon.starts).statistics["a"])
        expectNoDifference(point.counts[.requested], 2)
        expectNoDifference(point.median, .seconds(2))
        expectNoDifference(point.periods, 2)
        records.observe([1], during: CalendarPeriods(.day, count: 1, ending: date, in: calendar))
        expectNoDifference(records.summary(in: horizon.starts).statistics["a"]?.median, .seconds(3))
    }

    @Test func periodsAdvanceOnlyPastTheLatestStart() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Chicago"))
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 12)))
        let horizon = CalendarPeriods(.day, count: 2, ending: date, in: calendar)
        expectNoDifference(horizon.covering(date.addingTimeInterval(3600)), horizon)
        expectNoDifference(horizon.covering(date.addingTimeInterval(-30 * 86400)), horizon)
        let next = horizon.covering(date.addingTimeInterval(86400))
        expectNoDifference(next.starts.count, 2)
        expectNoDifference(next.starts.last, horizon.starts.first)
    }

    @Test func sequencesUseTheSelectedLengthsAndRequireSharedExposure() throws {
        var records = TumblingWindows<Int, String, Bool>()
        let day = Date(timeIntervalSinceReferenceDate: 0)
        let start = ContinuousClock.now
        let first = records.sample(.milliseconds(2), for: 4, source: "left", in: day, at: start, after: [], lengths: 1...2, within: .zero ... .seconds(1))
        records.sample(.zero, for: 7, source: "right", in: day, at: start + .seconds(1), after: first, lengths: 1...2, within: .zero ... .seconds(1)) { _ in true }
        let saved = try PropertyListEncoder().encode(records)
        let loaded = try PropertyListDecoder().decode(TumblingWindows<Int, String, Bool>.self, from: saved)
        let summary = loaded.summary(in: [day])
        expectNoDifference(summary.statistics[4]?.reversals, 1)
        let pair = try #require(summary.sequences[[4, 7]])
        expectNoDifference(pair.frequency, 1)
        expectNoDifference(pair.meanDuration, .milliseconds(1002))
        expectNoDifference(summary.sequences.count, 3)
    }
}
