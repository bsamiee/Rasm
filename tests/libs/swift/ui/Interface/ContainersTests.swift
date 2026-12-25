internal import AppKit
internal import Color
internal import CustomDump
internal import Foundation
internal import IdentifiedCollections
internal import Search
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct ContainersTests {
    @MainActor @Test func fittedScrollHeightIncludesAccessoriesAndCapsLongContent() {
        let content = ScrollView { Color.clear.frame(width: 120, height: 88) }
        let panel = content.safeAreaBar(edge: .top, spacing: 0) { Color.clear.frame(height: 16) }.safeAreaBar(edge: .bottom, spacing: 0) { Color.clear.frame(height: 20) }
        let renderer = Offscreen()
        expectNoDifference(renderer.host(content.fittedScrollHeight(maxHeight: 960)).bounds.height, 88)
        expectNoDifference(renderer.host(panel.fittedScrollHeight(maxHeight: 960)).bounds.height, 124)
        expectNoDifference(renderer.host(panel.fittedScrollHeight(maxHeight: 100)).bounds.height, 100)
    }

    @MainActor @Test func aRowReachesTheEdgesItNamesAndKeepsTheInsetsOfItsStackElsewhere() throws {
        var frames: [String: CGRect] = [:]
        func row(_ name: String) -> some View {
            Color.clear.frame(height: 40).onGeometryChange(for: CGRect.self) { geometry in
                geometry.frame(in: .named("stack"))
            } action: { frame in
                frames[name] = frame
            }
        }
        let stack = DividedStack(spacing: 8, insets: EdgeInsets(top: 12, leading: 16, bottom: 10, trailing: 20)) {
            row("inset")
            row("flush").rowInsets(.all, 0)
            row("wide").rowInsets(.horizontal, 0)
        }
        let host = Offscreen().host(stack.frame(width: 300).coordinateSpace(.named("stack")))
        let (inset, flush, wide) = try withExtendedLifetime(host) { try (#require(frames["inset"]), #require(frames["flush"]), #require(frames["wide"])) }
        expectNoDifference([inset, flush, wide].map { [$0.minX, $0.width] }, [[16, 264], [0, 300], [0, 300]])
        expectNoDifference(inset.minY, 12)
        expectNoDifference(host.bounds.height - wide.maxY, 10)
        let (above, below) = (flush.minY - inset.maxY, wide.minY - flush.maxY)
        expectNoDifference(above, below)
        #expect(above > 8 && above < 10)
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
}
