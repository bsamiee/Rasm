internal import AppKit
internal import Color
internal import CustomDump
internal import Foundation
@testable internal import Interface
internal import SnapshotTestSupport
internal import SnapshotTesting
internal import SwiftUI
internal import TestSupport
internal import Testing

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

        let environment = ViewSnapshotEnvironment.deterministic
        let shortHost = environment.hostingView(for: shortPanel, layout: .sizeThatFits)
        let cappedHost = environment.hostingView(for: cappedPanel, layout: .sizeThatFits)
        let relayHost = environment.hostingView(for: contentAndFooterPanel, layout: .sizeThatFits)

        let shortHeight = shortHost.fittingSize.height
        let cappedHeight = cappedHost.fittingSize.height
        let relayHeight = relayHost.fittingSize.height
        let shortInRange = shortHeight > 0 && shortHeight < 300
        let cappedInRange = cappedHeight <= 121
        let relayInRange = relayHeight > 0 && relayHeight < 200
        #expect(shortInRange)
        #expect(cappedInRange)
        #expect(relayInRange)
    }

    @MainActor @Test func cardGroupBoxStyleRendersHeadlessly() {
        let card = GroupBox {
            Text(verbatim: "Card body")
        } label: {
            Text(verbatim: "Card title")
        }.groupBoxStyle(.card())

        let image = ViewSnapshotEnvironment.deterministic.renderImage(of: card, layout: .fixed(width: 240, height: 100))
        expectNoDifference(image.size, CGSize(width: 240, height: 100))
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

        var selectedRange = secondTap.range
        let binding = Binding(get: { selectedRange }, set: { updated in selectedRange = updated })
        let control = DateControl("Dates", selection: .range(binding), in: firstDay...fifteenthDay, referenceToday: firstDay).environment(\.calendar, calendar)
        let image = ViewSnapshotEnvironment.deterministic.renderImage(of: control, layout: .fixed(width: 280, height: 280))
        expectNoDifference(image.size, CGSize(width: 280, height: 280))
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

        let items = [OptionItem(id: "a", title: "Alpha", subtitle: "First"), OptionItem(id: "b", title: "Beta", subtitle: "Second")]
        let control = OptionControl("Options", items: items, selection: multi, presentation: .inlineList(searchable: true, maxHeight: 160))
        let image = ViewSnapshotEnvironment.deterministic.renderImage(of: control, layout: .fixed(width: 260, height: 200))
        expectNoDifference(image.size, CGSize(width: 260, height: 200))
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

    @MainActor @Test func guidedFlowRendersSingleAndMultiStepConfigurationsHeadlessly() {
        let steps = [
            GuidedStep(id: "welcome", title: "Welcome", subtitle: "Get started", systemImage: "sparkles"),
            GuidedStep(id: "configure", title: "Configure", subtitle: "Optional setup", isOptional: true), GuidedStep(id: "finish", title: "Finish", canAdvance: true)
        ]
        var current = "welcome"
        let binding = Binding(get: { current }, set: { updated in current = updated })
        let flow = GuidedFlow(steps: steps, currentStepID: binding, onFinish: { _ in }) { step in Text(step.title) }
        let singleFlow = GuidedFlow(steps: [steps[0]], currentStepID: .constant("welcome"), onFinish: { _ in }) { step in Text(step.title) }

        let environment = ViewSnapshotEnvironment.deterministic
        let multiImage = environment.renderImage(of: flow, layout: .fixed(width: 420, height: 300))
        let singleImage = environment.renderImage(of: singleFlow, layout: .fixed(width: 420, height: 220))

        expectNoDifference(multiImage.size, CGSize(width: 420, height: 300))
        expectNoDifference(singleImage.size, CGSize(width: 420, height: 220))
        let outcomesDistinct = GuidedFlowOutcome.completed != GuidedFlowOutcome.dismissed
        #expect(outcomesDistinct)
    }

    @Test("ColorSwatch encodes linear RGB through ColorGamut.sRGB transfer curve") func colorSwatchSRGBEncoding() {
        let midLinear = PerceptualColor(gamut: .sRGB, linear: SIMD3(0.5, 0.5, 0.5))
        let swatch = ColorSwatch(color: midLinear, weight: 0.5)
        let bytes = swatch.encodedSRGBBytes
        let encodedOK = abs(bytes.red - 188) <= 1 && abs(bytes.green - 188) <= 1 && abs(bytes.blue - 188) <= 1
        #expect(encodedOK)
    }
}
