internal import AppKit
internal import Color
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import Search
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct ContainersAndPickersTests {

    // --- [CONTAINERS]

    @MainActor @Test func fittedScrollHeightIncludesAccessoriesAndCapsLongContent() {
        let content = ScrollView { Color.clear.frame(width: 120, height: 88) }
        let panel = content.safeAreaBar(edge: .top, spacing: 0) { Color.clear.frame(height: 16) }.safeAreaBar(edge: .bottom, spacing: 0) { Color.clear.frame(height: 20) }
        let renderer = Offscreen()
        expectNoDifference(renderer.host(content.fittedScrollHeight(maxHeight: 960)).bounds.height, 88)
        expectNoDifference(renderer.host(panel.fittedScrollHeight(maxHeight: 960)).bounds.height, 124)
        expectNoDifference(renderer.host(panel.fittedScrollHeight(maxHeight: 100)).bounds.height, 100)
    }

    @Test(arguments: [(0, 0...0), (1, 0...0), (3, 0...1), (12, 0...10), (40, 28...38)]) func longPathHidesPagesFromItsMiddleAndNeverItsEnds(count: Int, hidden: ClosedRange<Int>) {
        #expect(BreadcrumbMetrics(maximumCrumbs: 12).hiddenCounts(for: count) == hidden)
    }

    @MainActor @Test(arguments: [("welcome", "welcome"), ("configure", "configure"), ("finish", "finish"), ("retired", "welcome")]) func guidedFlowShowsTheSelectedStepOrRepairsTheSelection(
        selection: String, expected: String
    ) {
        let steps = [
            GuidedStep(id: "welcome", title: "Welcome", subtitle: "Get started", systemImage: "sparkles"),
            GuidedStep(id: "configure", title: "Configure", subtitle: "Optional setup", isOptional: true), GuidedStep(id: "finish", title: "Finish", canAdvance: true)
        ]
        var current = selection
        var seen: Set<String> = []
        let flow = GuidedFlow(steps: steps, currentStepID: Binding(get: { current }, set: { current = $0 })) { _ in
        } content: { step in
            Text(step.title).onAppear { _ = seen.insert(step.id) }
        }
        let host = Offscreen().host(flow, size: CGSize(width: 420, height: 300))
        withExtendedLifetime(host) {
            expectNoDifference(seen, [expected])
            expectNoDifference(current, expected)
        }
    }

    @Test(arguments: [("key", "terms"), ("terms", "done"), ("done", nil), ("withdrawn", nil)]) func stepAddedByTheWorkOfAnotherComesNext(finished: String, next: String?) {
        let shown = IdentifiedArray(uniqueElements: ["key", "done"].map { GuidedStep(id: $0, title: "") })
        let updated = IdentifiedArray(uniqueElements: ["key", "terms", "done"].map { GuidedStep(id: $0, title: "") })
        expectNoDifference(shown.element(after: "key")?.id, "done")
        expectNoDifference(updated.element(after: finished)?.id, next)
    }

    @Test func searchResultShowsWhichOfItsLettersMatched() throws {
        let title = "Toggle Breakpoint"
        let found = try #require(SearchMatcher("tb").match(SearchableCandidate(title: title)))
        let shown = AttributedString(title, emphasizing: found.title)
        expectNoDifference(String(shown.characters), title)
        expectNoDifference(shown.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.map { String(shown[$0.range].characters) }, ["T", "B"])
        expectNoDifference(AttributedString(title, emphasizing: []), AttributedString(title))
    }

    @Test(arguments: [(String?.none, "a", true, String?.some("a")), ("a", "b", true, "b"), ("a", "a", false, nil), ("a", "b", false, "a")]) func openingOneOfAGroupClosesTheOther(
        open: String?, member: String, isExpanded: Bool, expected: String?
    ) {
        var selection = open
        selection[equals: member] = isExpanded
        #expect(selection == expected)
        #expect(selection[equals: member] == isExpanded)
    }

    // --- [PICKERS]

    @MainActor @Test func dateControlCalendarMathAndRangeSelectionAreDeterministic() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        calendar.locale = .testPOSIX
        calendar.firstWeekday = 2

        let jan2025 = CalendarMonth(year: 2025, month: 1)
        let dec2024 = jan2025.stepping(byMonths: -1, in: calendar)
        let feb2025 = jan2025.stepping(byMonths: 1, in: calendar)
        expectNoDifference(dec2024, CalendarMonth(year: 2024, month: 12))
        expectNoDifference(feb2025, CalendarMonth(year: 2025, month: 2))

        let firstDay = jan2025.firstDate(in: calendar)
        let tenthDay = try #require(calendar.date(byAdding: .day, value: 9, to: firstDay))
        let fifteenthDay = try #require(calendar.date(byAdding: .day, value: 14, to: firstDay))
        let weeks = jan2025.weeks(in: calendar, referenceToday: firstDay, bounds: firstDay...fifteenthDay)

        #expect(!weeks.isEmpty)
        #expect(weeks.allSatisfy { week in week.count == 7 })
        let allDays = weeks.flatMap(\.self)
        #expect(allDays.contains { cell in cell.isToday && cell.isInDisplayedMonth })
        #expect(allDays.contains { cell in !cell.isSelectable })

        let firstTap = DateSelectionMath.applyRangeTap(fifteenthDay, anchor: nil, calendar: calendar)
        expectNoDifference(firstTap.nextAnchor, calendar.startOfDay(for: fifteenthDay))
        let secondTap = DateSelectionMath.applyRangeTap(firstDay, anchor: firstTap.nextAnchor, calendar: calendar)
        expectNoDifference(secondTap.nextAnchor, nil)
        expectNoDifference(secondTap.range.lowerBound, calendar.startOfDay(for: firstDay))
        expectNoDifference(secondTap.range.upperBound, calendar.startOfDay(for: fifteenthDay))

        expectNoDifference(DateSelectionMath.dayPosition(of: firstDay, in: secondTap.range, calendar: calendar), .rangeStart)
        expectNoDifference(DateSelectionMath.dayPosition(of: tenthDay, in: secondTap.range, calendar: calendar), .rangeMiddle)
        expectNoDifference(DateSelectionMath.dayPosition(of: fifteenthDay, in: secondTap.range, calendar: calendar), .rangeEnd)
        expectNoDifference(DateSelectionMath.dayPosition(of: dec2024.firstDate(in: calendar), in: secondTap.range, calendar: calendar), .unselected)
    }
}
