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

private func date(_ month: Int, _ day: Int, year: Int = 2025, hour: Int = 0, minute: Int = 0, in zone: String = "GMT") throws -> Date {
    try #require(zoned(in: zone).date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)))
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

    @Test(
        arguments: [(.left, (2, 28)), (.up, (2, 22)), (.right, (3, 2)), (.down, (3, 8)), (.home, (3, 1)), (.end, (3, 31)), (.pageUp(), (2, 1)), (.pageDown(), (4, 1))]
            as [(RovingDelta, (month: Int, day: Int))]) func aKeyMovesFromTheFirstOfMarch(delta: RovingDelta, to: (month: Int, day: Int)) throws
    { expectNoDifference(try delta.day(from: date(3, 1), in: zoned()), try date(to.month, to.day)) }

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

    @Test func weekDaysPreserveSantiagoSpringForwardAndApiaSkippedFriday() throws {
        let santiago = try zoned(in: "America/Santiago", firstWeekday: 1)
        let sept7 = try date(9, 7, year: 2025, hour: 1, in: "America/Santiago")
        let santiagoWeek = santiago.days(inWeekContaining: sept7)
        let sept7Start = try #require(santiagoWeek.first)
        let sept8Start = try #require(santiagoWeek.dropFirst().first)
        expectNoDifference(santiago.dateComponents([.year, .month, .day, .hour], from: sept7Start), DateComponents(year: 2025, month: 9, day: 7, hour: 1))
        expectNoDifference(santiago.dateComponents([.year, .month, .day, .hour], from: sept8Start), DateComponents(year: 2025, month: 9, day: 8, hour: 0))
        expectNoDifference(sept8Start.timeIntervalSince(sept7Start), 23 * 3_600)

        let apia = try zoned(in: "Pacific/Apia", firstWeekday: 1)
        let dec25 = try date(12, 25, year: 2011, in: "Pacific/Apia")
        let apiaWeek = apia.days(inWeekContaining: dec25)
        expectNoDifference(apiaWeek.map { apia.component(.day, from: $0) }, [25, 26, 27, 28, 29, 31])
        expectNoDifference(apiaWeek.map { apia.component(.weekday, from: $0) }, [1, 2, 3, 4, 5, 7])
    }

    @Test(arguments: [(23, nil), (24, 31)] as [(Int, Int?)]) func aWeekOnStaysPutWhereItsDayNeverCame(day: Int, landing: Int?) throws {
        let zone = "Pacific/Apia"
        let moved = try RovingDelta.down.day(from: date(12, day, year: 2011, in: zone), in: zoned(in: zone, firstWeekday: 1))
        expectNoDifference(moved, try landing.map { day in try date(12, day, year: 2011, in: zone) })
    }

    @Test func aCalendarKeepsItsOwnWeekInAnotherLanguage() throws {
        var environment = EnvironmentValues()
        environment.calendar = try zoned()
        environment.calendar.minimumDaysInFirstWeek = 4
        (environment.locale, environment.timeZone) = (Locale(identifier: "en_US"), .gmt)
        let shown = environment.displayedCalendar
        expectNoDifference(shown.component(.yearForWeekOfYear, from: try date(1, 1, year: 2021)), 2020)
        expectNoDifference(shown.locale?.identifier, "en_US")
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
        let monday = try date(12, 30, year: 2024, in: zone.identifier)
        expectNoDifference(asked, Set((0..<35).map { monday.addingTimeInterval(Double($0) * 86_400) }))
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
        let monday = try date(2, 24)
        expectNoDifference(asked, Set((0..<42).map { monday.addingTimeInterval(Double($0) * 86_400) }))
    }
}
