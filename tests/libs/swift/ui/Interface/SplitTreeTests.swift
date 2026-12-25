internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import OrderedCollections
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct SplitTreeTests {
    @Test func equalizingManyPanesPreservesEachPanesShare() {
        let count = 12
        let tree = (1..<count).reduce(SplitTree(pane: 0)) { tree, pane in tree.inserting(pane, relativeTo: pane - 1, placement: .trailing) }
        let frames = tree.equalized().normalizedFrames(in: CGRect(x: 0, y: 0, width: count * 100, height: 200))
        expectNoDifference(frames.count, count)
        #expect(frames.values.allSatisfy { abs($0.width - 100) < 1e-6 })
    }

    @Test func splitTreeMutationsEqualizeZoomAndPreserveNormalizedArea() throws {
        var tree = SplitTree<String>(pane: "A")
        tree = tree.inserting("B", relativeTo: "A", placement: .trailing, ratio: 0.7)
        tree = tree.inserting("C", relativeTo: "B", placement: .bottom, ratio: 0.2)
        #expect(tree.leaves == ["A", "B", "C"])
        let pathToC = tree.path(to: "C")
        #expect(pathToC == [.second, .second])
        #expect(tree.path(to: "Z") == nil)

        let equalized = tree.equalized()
        let frames = equalized.normalizedFrames()
        expectNoDifference(frames.count, 3)
        let totalArea = frames.values.reduce(0.0) { sum, rect in sum + Double(rect.width * rect.height) }
        #expect(abs(totalArea - 1) < 0.001)
        let frameA = try #require(frames["A"])
        let frameB = try #require(frames["B"])
        let frameC = try #require(frames["C"])
        #expect(abs(frameA.width - 0.5) < 0.01)
        #expect(abs(frameB.width - 0.5) < 0.01)
        #expect(abs(frameC.height - 0.5) < 0.01)
        let horizontal = SplitTree(pane: "A").inserting("B", relativeTo: "A", placement: .trailing).inserting("C", relativeTo: "B", placement: .trailing).equalized()
        #expect(horizontal.normalizedFrames().values.allSatisfy { frame in abs(frame.width - 1.0 / 3.0) < 0.01 })

        let zoomed = equalized.settingZoom("B")
        #expect(tree.hasSameTopology(as: equalized))
        #expect(!equalized.hasSameTopology(as: zoomed))
        #expect(!equalized.hasSameTopology(as: equalized.swapping("A", with: "B")))
        #expect(!equalized.hasSameTopology(as: equalized.removing("C")))
        let zoomedFrames = zoomed.normalizedFrames()
        expectNoDifference(zoomedFrames.count, 1)
        expectNoDifference(zoomedFrames["B"], SplitTree<String>.unitBounds)

        let encoded = try JSONEncoder().encode(zoomed)
        let decoded = try JSONDecoder().decode(SplitTree<String>.self, from: encoded)
        expectNoDifference(decoded, zoomed)

        let afterRemovingZoomed = zoomed.removing("B")
        expectNoDifference(afterRemovingZoomed.zoomedPane, nil)
        expectNoDifference(afterRemovingZoomed.leaves, ["A", "C"])
    }

    @Test func splitTreeSpatialNeighborFindsAdjacentPanesAcrossTSplit() {
        let tree = SplitTree(pane: "left").inserting("topRight", relativeTo: "left", placement: .trailing, ratio: 0.5).inserting("bottomRight", relativeTo: "topRight", placement: .bottom, ratio: 0.5)

        expectNoDifference(tree.neighbor(of: "left", direction: .right), "topRight")
        expectNoDifference(tree.neighbor(of: "topRight", direction: .down), "bottomRight")
        expectNoDifference(tree.neighbor(of: "bottomRight", direction: .up), "topRight")
        expectNoDifference(tree.neighbor(of: "bottomRight", direction: .left), "left")
        expectNoDifference(tree.neighbor(of: "left", direction: .left), nil)

        let offsetTree = SplitTree(pane: "topLeft").inserting("diagonal", relativeTo: "topLeft", placement: .trailing).inserting("origin", relativeTo: "topLeft", placement: .bottom, ratio: 0.4)
            .inserting("bottomLeft", relativeTo: "origin", placement: .bottom, ratio: 0.1).inserting("overlapping", relativeTo: "diagonal", placement: .bottom, ratio: 0.4)
        expectNoDifference(offsetTree.neighbor(of: "origin", direction: .right), "overlapping")
    }

    @Test func reopeningAHiddenTabRestoresItsGroupAndPreservesNavigation() throws {
        let first = WorkbenchTab("Notes")
        let second = WorkbenchTab("Preview", kind: .preview)
        let tree = SplitTree(pane: 1).inserting(2, relativeTo: 1, placement: .bottom)
        let layout = try #require(WorkbenchTabLayout(window: WorkbenchLayout(tree), groups: [1: WorkbenchTabGroup(), 2: WorkbenchTabGroup([first, second])]))
        let hidden = layout.replacingWindow(WorkbenchLayout(tree.removing(2)))
        let reopened = hidden.opening(second, in: 1)
        expectNoDifference(reopened.window.activePane, 2)
        expectNoDifference(reopened.window.tree.leaves, [1, 2])
        expectNoDifference(reopened.groups[1]?.tabs, [])
        expectNoDifference(reopened.groups[2]?.selected, second)
        expectNoDifference(reopened.stepping(.back, in: 2)?.groups[2]?.selected, first)
    }

    @Test(arguments: [(false, ["Plan", "Draft"]), (true, ["Draft"])]) func closingManyTabsLeavesTheOneThatWasAskedAndEveryPinnedOne(following: Bool, closes: [String]) {
        let asked = WorkbenchTab("Notes")
        let group = WorkbenchTabGroup([WorkbenchTab("Plan"), asked, WorkbenchTab("Log", kind: .pinned), WorkbenchTab("Draft")])
        expectNoDifference(group.closable(besides: asked.id, following: following).map(\.document), closes)
    }

    @Test func undoingASplitBringsItsTabBackAndKeepsWhatWasOpenedOrClosedSince() throws {
        let (plan, notes, log, draft) = (WorkbenchTab("Plan"), WorkbenchTab("Notes"), WorkbenchTab("Log"), WorkbenchTab("Draft"))
        let before = WorkbenchTabLayout(pane: 1, tabs: [plan, notes, log])
        let after = before.moving(notes.id, to: .split(2, beside: 1, placement: .trailing)).opening(draft, in: 2).closing(plan.id, in: 1)
        let undone = after.restoring(before.arrangement)
        expectNoDifference(undone.window.tree.leaves, [1])
        expectNoDifference(undone.groups.mapValues { $0.tabs.map(\.document) }, [1: ["Notes", "Log", "Draft"]])
    }

    @Test func aClosedTabReturnsToItsPlaceWithTheLastOneFirst() throws {
        let tabs = ["Plan", "Notes", "Log"].map { WorkbenchTab($0) }
        let closed = WorkbenchTabLayout(pane: 1, tabs: tabs).closing(tabs[2].id, in: 1).closing(tabs[0].id, in: 1)
        let layouts = [closed] + Array(sequence(first: closed) { $0.reopening() }.dropFirst())
        expectNoDifference(layouts.map { $0.groups[1]?.tabs.map(\.document) }, [["Notes"], ["Plan", "Notes"], ["Plan", "Notes", "Log"]])
        expectNoDifference(layouts.last?.closed, [])
    }

    @Test(
        arguments: [(.leftToRight, 20, "Plan"), (.leftToRight, 60, "Notes"), (.leftToRight, 170, nil), (.rightToLeft, 170, "Plan"), (.rightToLeft, 120, "Notes"), (.rightToLeft, 20, nil)]
            as [(LayoutDirection, CGFloat, String?)]) func aTabFromAnotherBarLandsBeforeTheOneItIsHeldAheadOf(direction: LayoutDirection, x: CGFloat, next: String?)
    {
        let centers: [String: CGFloat] = direction == .leftToRight ? ["Plan": 50, "Notes": 100, "Log": 150] : ["Plan": 150, "Notes": 100, "Log": 50]
        expectNoDifference(["Plan", "Unmeasured", "Notes", "Log"].first(centeredPast: x, in: direction) { centers[$0] }, next)
    }

    @Test func evensTheSplitThatWasAskedForAndLeavesTheOthers() throws {
        let tree = SplitTree(pane: "list").inserting("editor", relativeTo: "list", placement: .trailing, ratio: 0.2).inserting("log", relativeTo: "editor", placement: .bottom, ratio: 0.8)
        let inner = try #require(tree.root.split?.second.split?.id)
        let frames = tree.equalized(inner).normalizedFrames(in: CGRect(x: 0, y: 0, width: 100, height: 100))
        expectNoDifference(frames, ["list": CGRect(x: 0, y: 0, width: 20, height: 100), "editor": CGRect(x: 20, y: 0, width: 80, height: 50), "log": CGRect(x: 20, y: 50, width: 80, height: 50)])
    }
}
