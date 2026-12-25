internal import AppKit
internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let zones = ["GMT", "America/Sao_Paulo", "Asia/Beirut", "Pacific/Auckland"]

private let systems = [Calendar.Identifier.gregorian, .chinese, .hebrew, .islamicUmmAlQura]

private func zoned(_ system: Calendar.Identifier = .gregorian, in zone: String = "GMT", firstWeekday: Int = 2) throws -> Calendar {
    var calendar = Calendar(identifier: system)
    calendar.timeZone = try #require(TimeZone(identifier: zone))
    calendar.firstWeekday = firstWeekday
    return calendar
}

private func date(_ month: Int, _ day: Int, hour: Int = 0, minute: Int = 0, in zone: String = "GMT") throws -> Date {
    try #require(zoned(in: zone).date(from: DateComponents(year: 2025, month: month, day: day, hour: hour, minute: minute)))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct MonthDatePickerTests {
    @Test func aMonthShowsEachOfItsDaysOnceInWholeWeeks() async {
        await propertyCheck(
            input: Gen.int(in: 0..<4), Gen.int(in: 0..<4), Gen.int(in: 1...7), Gen.int(in: 0..<10_000),
            perform: { system, zone, firstWeekday, offset in
                let calendar = try zoned(systems[system], in: zones[zone], firstWeekday: firstWeekday)
                let day = try #require(calendar.date(byAdding: .day, value: offset, to: date(1, 1)))
                let (days, weeks) = try #require(calendar.month(containing: day))
                let length = try #require(calendar.range(of: .day, in: .month, for: day)).count
                expectNoDifference(weeks.joined().filter(days.contains).map { calendar.component(.day, from: $0) }, Array(1...length))
                expectNoDifference(weeks.map { week in week.map { calendar.component(.weekday, from: $0) } }, weeks.map { _ in (0..<7).map { (firstWeekday - 1 + $0) % 7 + 1 } })
                expectNoDifference(weeks.filter { week in !week.contains(where: days.contains) }, [])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [
        (.left, (2, 28)), (.up, (2, 22)), (.right, (3, 2)), (.down, (3, 8)), (.home, (3, 1)), (.end, (3, 31)), (.pageUp(), (2, 1)), (.pageDown(), (4, 1))
    ] as [(RovingDelta, (month: Int, day: Int))]) func aKeyMovesFromTheFirstOfMarch(delta: RovingDelta, to: (month: Int, day: Int)) throws {
        expectNoDifference(try delta.day(from: date(3, 1), in: zoned()), try date(to.month, to.day))
    }

    @Test(arguments: [(15, 45, (15, 45)), (0, 30, (1, 0))]) func aChosenDayKeepsTheTimeUnlessClocksSkipIt(hour: Int, minute: Int, first: (Int, Int)) throws {
        let beirut = zones[2]
        let calendar = try zoned(in: beirut)
        let chosen = try calendar.startOfDay(for: date(3, 30, hour: 12, in: beirut))
        let moved = try calendar.date(on: chosen, atTimeOf: date(3, 20, hour: hour, minute: minute, in: beirut))
        expectNoDifference(moved, try date(3, 30, hour: first.0, minute: first.1, in: beirut))
    }

    @Test(arguments: [(3, 17), (17, 3), (5, 5)]) func twoClicksChooseTheDaysBetweenThemAndAThirdBeginsAgain(first: Int, second: Int) throws {
        let bounds = try date(1, 1)...date(12, 31)
        let begun = try (date(2, 1)...date(2, 9)).choosing(date(1, first), after: nil, in: bounds)
        expectNoDifference(begun, try date(1, first)...date(1, first))
        let chosen = try begun.choosing(date(1, second), after: begun, in: bounds)
        expectNoDifference(chosen, try date(1, min(first, second))...date(1, max(first, second)))
        expectNoDifference(try chosen.choosing(date(1, 9), after: nil, in: bounds), try date(1, 9)...date(1, 9))
    }

    @Test func aRangeSetFromOutsideBetweenTwoClicksIsNotExtended() throws {
        let (begun, replaced) = try (date(1, 3)...date(1, 3), date(6, 1)...date(6, 5))
        expectNoDifference(try replaced.choosing(date(6, 20), after: begun, in: date(1, 1)...date(12, 31)), try date(6, 20)...date(6, 20))
    }

    @Test func aRangeStaysWithinBoundsThatBeginDuringADay() throws {
        let bounds = try date(1, 3, hour: 15)...date(1, 20, hour: 9)
        let begun = try (date(1, 5)...date(1, 6)).choosing(date(1, 3), after: nil, in: bounds)
        expectNoDifference(try begun.choosing(date(1, 20), after: begun, in: bounds), try bounds.lowerBound...date(1, 20))
    }
}

@MainActor struct MonthDatePickerViewTests {
    @Test func eachDayOnShowIsAskedForItsContentInTheZoneOfTheView() throws {
        let zone = try #require(TimeZone(identifier: "Pacific/Auckland"))
        var asked: Set<Date> = []
        let picker = try DatePicker("Due", selection: .constant(date(1, 15)), displayedComponents: .date).datePickerStyle(
            .month { day in
                asked.insert(day)
                return EmptyView()
            }
        ).environment(\.calendar, zoned())
        _ = Offscreen(timeZone: zone).host(picker)
        let shown = try #require(zoned(in: zone.identifier).month(containing: date(1, 15)))
        expectNoDifference(asked, Set(shown.weeks.joined()))
    }

    @Test func contentUnderADayAndTheTimeEachMakeThePickerTaller() throws {
        let due = try date(1, 15)
        let height = { (components: DatePickerComponents, marker: CGFloat) in
            try Offscreen().host(
                DatePicker("Due", selection: .constant(due), displayedComponents: components).datePickerStyle(.month { _ in Color.clear.frame(height: marker) }).environment(\.calendar, zoned())
            ).fittingSize.height
        }
        let plain = try height(.date, 0)
        #expect(try height([.date, .hourAndMinute], 0) > plain)
        #expect(try height(.date, 6) > plain)
    }

    @Test func theMonthOnShowIsTheNearestTheBoundsAllow() throws {
        let bounds = try date(3, 10)...date(5, 20)
        var asked: Set<Date> = []
        let picker = try DateRangePicker("Stay", selection: .constant(date(1, 5)...date(1, 7)), in: bounds) { day in
            asked.insert(day)
            return EmptyView()
        }.environment(\.calendar, zoned())
        _ = Offscreen().host(picker)
        expectNoDifference(asked, try Set(#require(zoned().month(containing: date(3, 10))).weeks.joined()))
    }
}
