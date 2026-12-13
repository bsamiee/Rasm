internal import AppKit
internal import Color
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing
internal import TestingSupport

@testable internal import Interface

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct ContainersAndPickersTests {
    @MainActor @Test func fittedScrollHostFitsShortContentWithoutFlashingMaximumHeight() {
        let shortPanel = ScrollHost(style: ScrollViewportStyle(sizing: .fitted(maxHeight: 960), floatingAccessories: [.topHeader, .bottomFooter])) {
            VStack(spacing: 8) {
                Text(verbatim: "Row 1")
                Text(verbatim: "Row 2")
            }
        } header: {
            Text(verbatim: "Header")
        } footer: {
            Text(verbatim: "Footer")
        }

        let cappedPanel = ScrollHost(style: .fitted(maxHeight: 120)) { VStack(spacing: 4) { ForEach(0..<40, id: \.self) { index in Text(verbatim: "Item \(index)").frame(height: 24) } } }

        let contentAndFooterPanel = ScrollHost(style: ScrollViewportStyle(sizing: .fitted(maxHeight: 960), floatingAccessories: [.bottomFooter])) {
            Text(verbatim: "Account Row")
        } footer: {
            Text(verbatim: "Status Footer")
        }

        let renderer = ViewRendering()
        let shortHost = renderer.host(shortPanel)
        let cappedHost = renderer.host(cappedPanel)
        let relayHost = renderer.host(contentAndFooterPanel)

        let shortHeight = shortHost.fittingSize.height
        let cappedHeight = cappedHost.fittingSize.height
        let relayHeight = relayHost.fittingSize.height
        #expect((1..<300).contains(shortHeight))
        #expect((119...121).contains(cappedHeight))
        #expect((1..<200).contains(relayHeight))
    }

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

    @MainActor @Test func optionSelectionEnforcesSingleOptionalAndLimitedMultipleInvariants() {
        var singleValue = "a"
        let single = OptionSelection.single(Binding(get: { singleValue }, set: { updated in singleValue = updated }))
        #expect(!single.allowsMultiple && !single.allowsEmpty)
        single.toggle("b")
        expectNoDifference(singleValue, "b")
        single.clear()
        expectNoDifference(singleValue, "b")

        var optionalValue: String?
        let optional = OptionSelection.optional(Binding(get: { optionalValue }, set: { updated in optionalValue = updated }))
        #expect(optional.allowsEmpty)
        optional.toggle("a")
        expectNoDifference(optionalValue, "a")
        optional.toggle("a")
        expectNoDifference(optionalValue, nil)

        var multiValue: Set<String> = ["a"]
        let multi = OptionSelection.multiple(Binding(get: { multiValue }, set: { updated in multiValue = updated }), limit: 2)
        #expect(multi.allowsMultiple)
        expectNoDifference(multi.selectionLimit, 2)
        multi.toggle("b")
        expectNoDifference(multiValue, ["a", "b"])
        #expect(!multi.canSelect("c"))
        multi.toggle("c")
        expectNoDifference(multiValue, ["a", "b"])
        multi.toggle("a")
        expectNoDifference(multiValue, ["b"])
        multi.clear()
        #expect(multiValue.isEmpty)
    }

    @MainActor @Test func navigationCheckpointIsolatesTypesStacksHandlersAndRespectsLocks() throws {
        let routes = NavigationRoutes<String>()
        let root = try #require(routes.context())
        let registry = root.registry
        let intCheckpoint = NavigationCheckpoint<Int>("root")
        let stringCheckpoint = NavigationCheckpoint<String>("root")
        let voidCheckpoint = NavigationCheckpoint<Void>("done")

        expectNoDifference(root.returnTo(intCheckpoint, value: 1), .checkpointNotFound)

        var receivedInts: [Int] = []
        var receivedStrings: [String] = []
        var voidCalls = 0

        let firstToken = UUID()
        let secondToken = UUID()
        let stringToken = UUID()
        let voidToken = UUID()
        registry.register(intCheckpoint, token: firstToken, context: root) { value in receivedInts.append(value) }
        registry.register(stringCheckpoint, token: stringToken, context: root) { value in receivedStrings.append(value) }
        registry.register(voidCheckpoint, token: voidToken, context: root) { _ in voidCalls += 1 }
        #expect(routes.push("details"))
        let detailEntry = try #require(routes.entries.last)
        let details = try #require(routes.context(for: detailEntry))
        registry.register(intCheckpoint, token: secondToken, context: details) { value in receivedInts.append(value * 10) }

        expectNoDifference(details.returnTo(intCheckpoint, value: 3), .returned)
        expectNoDifference(receivedInts, [30])
        expectNoDifference(routes.plan.path, ["details"])

        registry.register(intCheckpoint, token: secondToken, context: details) { value in receivedInts.append(value * 100) }
        expectNoDifference(details.returnTo(intCheckpoint, value: 4), .returned)
        expectNoDifference(receivedInts, [30, 400])

        expectNoDifference(details.returnTo(stringCheckpoint, value: "ok"), .returned)
        expectNoDifference(receivedStrings, ["ok"])
        #expect(routes.plan.path.isEmpty)
        #expect(routes.step(.forward))
        expectNoDifference(routes.plan.path, ["details"])
        expectNoDifference(details.returnTo(intCheckpoint, value: 4), .checkpointNotFound)

        let lockID = UUID()
        let renderedPath = routes.entries
        #expect(routes.present("editor"))
        routes.replacePath([], from: renderedPath, presenting: nil)
        expectNoDifference(routes.plan, NavigationPlan(path: ["details"], presentation: "editor"))

        let presented = try #require(routes.presented)
        let editor = try #require(routes.context(for: presented, isPresentation: true))
        let child = NavigationRoutes<Int>()
        child.parent = editor
        let childRoot = try #require(child.context())
        let grandchild = NavigationRoutes<Int>()
        grandchild.parent = childRoot
        #expect(grandchild.push(42))
        let lastVisit = try #require(grandchild.entries.last)
        let childPage = try #require(grandchild.context(for: lastVisit))
        registry.lock(lockID, at: childPage.address)
        #expect(!routes.canStep(.back))
        expectNoDifference(childPage.returnTo(voidCheckpoint), .blockedByLock)
        expectNoDifference(voidCalls, 0)
        expectNoDifference(routes.plan, NavigationPlan(path: ["details"], presentation: "editor"))

        let editorCheckpoint = NavigationCheckpoint<Void>("editor")
        registry.register(editorCheckpoint, token: UUID(), context: editor) { _ in }
        expectNoDifference(childPage.returnTo(editorCheckpoint), .blockedByLock)
        expectNoDifference(childPage.returnTo(editorCheckpoint, ignoringLocks: true), .returned)
        #expect(grandchild.plan.path.isEmpty)
        expectNoDifference(routes.plan.presentation, "editor")
        expectNoDifference(editor.returnTo(voidCheckpoint), .returned)
        expectNoDifference(voidCalls, 1)
        expectNoDifference(routes.plan, NavigationPlan<String>())

        registry.release(lockID)
        registry.release(secondToken)
        expectNoDifference(root.returnTo(intCheckpoint, value: 5), .returned)
        expectNoDifference(receivedInts, [30, 400, 5])

        registry.release(firstToken)
        registry.release(stringToken)
        registry.release(voidToken)
        expectNoDifference(root.returnTo(intCheckpoint, value: 6), .checkpointNotFound)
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
        let host = ViewRendering().host(flow, size: CGSize(width: 420, height: 300))
        withExtendedLifetime(host) {
            #expect(seen == [expected])
            #expect(current == expected)
        }
    }

    @Test("ColorSwatch encodes linear RGB through ColorGamut.sRGB transfer curve") func colorSwatchSRGBEncoding() {
        let midLinear = PerceptualColor(gamut: .sRGB, linear: SIMD3(0.5, 0.5, 0.5))
        let swatch = ColorSwatch(color: midLinear, weight: 0.5)
        let bytes = swatch.encodedSRGBBytes
        let encodedOK = abs(bytes.red - 188) <= 1 && abs(bytes.green - 188) <= 1 && abs(bytes.blue - 188) <= 1
        #expect(encodedOK)
    }
}
