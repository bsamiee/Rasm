internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let zones = ["GMT", "America/Sao_Paulo", "Asia/Beirut", "Pacific/Auckland"]

private func gregorian(_ zone: Int = 0, firstWeekday: Int = 2) throws -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: zones[zone]))
    calendar.firstWeekday = firstWeekday
    return calendar
}

private func day(_ offset: Int) throws -> Date { try #require(gregorian().date(from: DateComponents(year: 2025, month: 1, day: 1 + offset, hour: 15))) }

// --- [TESTS] ---------------------------------------------------------------------------

struct DateControlTests {
    @Test func aMonthShowsEachOfItsDaysOnceInWholeWeeks() async {
        await propertyCheck(
            input: Gen.int(in: 0..<4), Gen.int(in: 1...7), Gen.int(in: 0..<360), Gen.int(in: 0..<28),
            perform: { zone, firstWeekday, index, today in
                let calendar = try gregorian(zone, firstWeekday: firstWeekday)
                let month = CalendarMonth(year: 2000 + index / 12, month: 1 + index % 12)
                let start = month.firstDate(in: calendar)
                let noon = try #require(calendar.date(byAdding: DateComponents(day: today, hour: 12), to: start))
                let weeks = month.weeks(in: calendar, referenceToday: noon)
                let cells = weeks.flatMap(\.self)
                let length = try #require(calendar.range(of: .day, in: .month, for: start)).count
                expectNoDifference(cells.filter(\.isInDisplayedMonth).map { calendar.component(.day, from: $0.date) }, Array(1...length))
                expectNoDifference(cells.filter(\.isToday).map { calendar.component(.day, from: $0.date) }, [today + 1])
                expectNoDifference(weeks.map { week in week.map { calendar.component(.weekday, from: $0.date) } }, weeks.map { _ in (0..<7).map { (firstWeekday - 1 + $0) % 7 + 1 } })
                #expect(weeks.filter { week in !week.contains(where: \.isInDisplayedMonth) } == [])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aDayCanBeChosenExactlyWithinTheBounds() async {
        await propertyCheck(
            input: Gen.int(in: 0..<4), Gen.int(in: 0..<360), Gen.int(in: -10...40), Gen.int(in: 0...20),
            perform: { zone, index, offset, length in
                let calendar = try gregorian(zone)
                let month = CalendarMonth(year: 2000 + index / 12, month: 1 + index % 12)
                let lower = try #require(calendar.date(byAdding: DateComponents(day: offset, hour: 15), to: month.firstDate(in: calendar)))
                let upper = try #require(calendar.date(byAdding: .day, value: length, to: lower))
                let cells = month.weeks(in: calendar, referenceToday: lower, bounds: lower...upper).flatMap(\.self)
                let within = cells.filter { cell in
                    calendar.compare(cell.date, to: lower, toGranularity: .day) != .orderedAscending && calendar.compare(cell.date, to: upper, toGranularity: .day) != .orderedDescending
                }
                expectNoDifference(cells.filter(\.isSelectable).map(\.date), within.map(\.date))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [((2025, 1), -1, (2024, 12)), ((2025, 1), 1, (2025, 2)), ((2024, 1), 13, (2025, 2))] as [((year: Int, month: Int), Int, (year: Int, month: Int))])
    func steppingAMonthCrossesTheYear(from: (year: Int, month: Int), offset: Int, to: (year: Int, month: Int)) throws {
        expectNoDifference(try CalendarMonth(year: from.year, month: from.month).stepping(byMonths: offset, in: gregorian()), CalendarMonth(year: to.year, month: to.month))
    }

    @Test(arguments: [(0, 14), (14, 0), (5, 5)]) func twoTapsChooseTheDaysBetweenThemInEitherOrder(first: Int, second: Int) throws {
        let calendar = try gregorian()
        let begun = try DateSelectionMath.applyRangeTap(day(first), anchor: nil, calendar: calendar)
        expectNoDifference(begun.nextAnchor, try calendar.startOfDay(for: day(first)))
        let chosen = try DateSelectionMath.applyRangeTap(day(second), anchor: begun.nextAnchor, calendar: calendar)
        expectNoDifference(chosen.nextAnchor, nil)
        expectNoDifference(chosen.range, try calendar.startOfDay(for: day(min(first, second)))...calendar.startOfDay(for: day(max(first, second))))
    }

    @Test(arguments: [(-1, .unselected), (0, .rangeStart), (9, .rangeMiddle), (14, .rangeEnd), (15, .unselected)] as [(Int, DateDayPosition)]) func aDayKnowsItsPlaceInARange(
        offset: Int, position: DateDayPosition
    ) throws { expectNoDifference(try DateSelectionMath.dayPosition(of: day(offset), in: day(0)...day(14), calendar: gregorian()), position) }

    @Test func aRangeOfOneDayHasOneEnd() throws { expectNoDifference(try DateSelectionMath.dayPosition(of: day(3), in: day(3)...day(3), calendar: gregorian()), .single) }
}
