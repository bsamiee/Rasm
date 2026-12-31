internal import Algorithms
internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import OrderedCollections
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct SplitTreeTests {
    private static let window = CGRect(x: 0, y: 0, width: 100, height: 100)
    private static let column = SplitTree(pane: "A").inserting("B", relativeTo: "A", placement: .trailing, ratio: 0.25).inserting("C", relativeTo: "B", placement: .bottom, ratio: 0.2)

    // --- [SPLITS]

    @Test func equalizingManyPanesPreservesEachPanesShare() {
        let count = 12
        let tree = (1..<count).reduce(SplitTree(pane: 0)) { tree, pane in tree.inserting(pane, relativeTo: pane - 1, placement: .trailing) }
        let frames = tree.equalized().normalizedFrames(in: CGRect(x: 0, y: 0, width: count * 100, height: 200))
        expectNoDifference(frames.count, count)
        #expect(frames.values.allSatisfy { abs($0.width - 100) < 1e-6 })
    }

    @Test func anyEditsLeaveEachPaneItsOwnPartOfTheWindow() async {
        await propertyCheck(
            input: Gen.int(in: 0...399).array(of: 1...20),
            perform: { codes in
                let (tree, panes) = codes.enumerated().reduce((SplitTree(pane: 0), [0])) { state, step in
                    let (tree, panes) = state
                    let place = step.element / 4 % panes.count
                    let placement = Edge.allCases[step.element % 4]
                    let position = [.trailing, .bottom].contains(placement) ? place + 1 : place
                    return step.element < 300 || panes.count == 1
                        ? (
                            tree.inserting(step.offset + 1, relativeTo: panes[place], placement: placement, ratio: Double(step.element) / 400),
                            Array(panes[..<position]) + [step.offset + 1] + Array(panes[position...])
                        ) : (tree.removing(panes[place]), panes.filter { pane in pane != panes[place] })
                }
                let window = CGRect(x: 0, y: 0, width: 1000, height: 800)
                let frames = tree.normalizedFrames(in: window)
                expectNoDifference(Array(frames.keys), panes)
                #expect(abs(frames.values.reduce(0) { area, frame in area + frame.width * frame.height } - 800_000) < 1e-3)
                #expect(frames.values.filter { frame in !window.insetBy(dx: -1e-6, dy: -1e-6).contains(frame) } == [])
                let shared = frames.values.combinations(ofCount: 2).map { pair in pair[0].intersection(pair[1]) }
                let covered = shared.filter { overlap in overlap.width * overlap.height > 1e-3 }
                #expect(covered.isEmpty)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func panesStackedInAColumnCountAsOneWhenTheirRowIsEvened() {
        let frames = Self.column.equalized().normalizedFrames(in: Self.window)
        expectNoDifference(frames, ["A": CGRect(x: 0, y: 0, width: 50, height: 100), "B": CGRect(x: 50, y: 0, width: 50, height: 50), "C": CGRect(x: 50, y: 50, width: 50, height: 50)])
    }

    @Test func newRatiosKeepTheTopologyOfATreeAndEveryOtherEditChangesIt() {
        let tree = Self.column
        let edits = [tree.equalized(), tree.settingZoom("B"), tree.swapping("A", with: "B"), tree.removing("C")]
        expectNoDifference(edits.map { edit in tree.hasSameTopology(as: edit) }, [true, false, false, false])
    }

    @Test func aZoomedPaneFillsTheWindowUntilItIsRemoved() {
        let zoomed = Self.column.settingZoom("B")
        expectNoDifference(zoomed.normalizedFrames(in: Self.window), ["B": Self.window])
        expectNoDifference(zoomed.removing("B").normalizedFrames(in: Self.window), ["A": CGRect(x: 0, y: 0, width: 25, height: 100), "C": CGRect(x: 25, y: 0, width: 75, height: 100)])
    }

    @Test func aStoredTreeReadsBackWithItsRatiosZoomAndCollapsedPane() throws {
        let inner = try #require(Self.column.root.split?.second.split?.id)
        let tree = Self.column.resizing(splitID: inner, ratio: 0.2, collapsedBranch: .second).settingZoom("A")
        expectNoDifference(try JSONDecoder().decode(SplitTree<String>.self, from: JSONEncoder().encode(tree)), tree)
    }

    @Test(arguments: [("A", [.first]), ("C", [.second, .second]), ("Z", nil)] as [(String, [SplitTree<String>.Branch]?)]) func aPathLeadsFromTheWindowToItsPane(
        pane: String, path: [SplitTree<String>.Branch]?
    ) { expectNoDifference(Self.column.path(to: pane), path) }

    @Test(arguments: [("A", ["A", "D", "B", "C"]), ("B", ["A", "B", "C"])]) func aSplitItsOwnerForbidsLeavesTheTreeAsItIs(target: String, panes: [String]) {
        let split = Self.column.inserting("D", relativeTo: target, placement: .trailing) { pane, _ in pane == "A" }
        expectNoDifference(split.leaves, panes)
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

    @Test func evensTheSplitThatWasAskedForAndLeavesTheOthers() throws {
        let tree = SplitTree(pane: "list").inserting("editor", relativeTo: "list", placement: .trailing, ratio: 0.2).inserting("log", relativeTo: "editor", placement: .bottom, ratio: 0.8)
        let inner = try #require(tree.root.split?.second.split?.id)
        let frames = tree.equalized(inner).normalizedFrames(in: CGRect(x: 0, y: 0, width: 100, height: 100))
        expectNoDifference(frames, ["list": CGRect(x: 0, y: 0, width: 20, height: 100), "editor": CGRect(x: 20, y: 0, width: 80, height: 50), "log": CGRect(x: 20, y: 50, width: 80, height: 50)])
    }

    // --- [TABS]

    @Test func openingATabOfAHiddenGroupShowsThatGroupAndStepsBackToTheTabBefore() throws {
        let (notes, preview) = (WorkbenchTab("Notes"), WorkbenchTab("Preview", kind: .preview))
        let tree = SplitTree(pane: 1).inserting(2, relativeTo: 1, placement: .bottom)
        let layout = try #require(WorkbenchTabLayout(window: WorkbenchLayout(tree), groups: [1: WorkbenchTabGroup(), 2: WorkbenchTabGroup([notes, preview])]))
        let opened = layout.replacingWindow(WorkbenchLayout(tree.removing(2))).opening(preview, in: 1)
        expectNoDifference(opened.window.tree.leaves, [1, 2])
        expectNoDifference(opened.groups.mapValues(\.tabs), [1: [], 2: [notes, preview]])
        expectNoDifference(opened.window.activePane, 2)
        let back = try #require(opened.stepping(.back, in: 2))
        expectNoDifference([opened, back].map { layout in layout.groups[2]?.selected }, [preview, notes])
    }

    @Test(arguments: [(nil, ["Plan", "Draft"]), (.forward, ["Draft"]), (.back, ["Plan"])] as [(NavigationDirection?, [String])]) func closingManyTabsLeavesTheOneThatWasAskedAndEveryPinnedOne(
        direction: NavigationDirection?, closes: [String]
    ) {
        let asked = WorkbenchTab("Notes")
        let help = WorkbenchTab("Help")
        let group = WorkbenchTabGroup([WorkbenchTab("Plan"), asked, WorkbenchTab("Log", kind: .pinned), help, WorkbenchTab("Draft")])
        let panels = [help.id: WorkbenchPaneDescriptor(title: "Help", isPinned: true)]
        expectNoDifference(group.closable(besides: asked.id, toward: direction, panels: panels).map(\.document), closes)
    }

    @Test func undoingASplitBringsItsTabBackAndKeepsWhatWasOpenedOrClosedSince() throws {
        let (plan, notes, log, draft) = (WorkbenchTab("Plan"), WorkbenchTab("Notes"), WorkbenchTab("Log"), WorkbenchTab("Draft"))
        let before = WorkbenchTabLayout(pane: 1, tabs: [plan, notes, log])
        let after = before.moving(notes.id, to: .split(2, beside: 1, placement: .trailing)).opening(draft, in: 2).closing(plan.id, in: 1)
        let undone = after.restoring(before.arrangement)
        expectNoDifference(undone.window.tree.leaves, [1])
        expectNoDifference(undone.groups.mapValues { $0.tabs.map(\.document) }, [1: ["Notes", "Log", "Draft"]])
    }

    @Test(arguments: [(nil, 2), (0, 22), (-1, 22), (3, 19), (30, 0)] as [(Int?, Int)]) func closingRemembersOnlyTheMostRecentTabs(limit: Int?, first: Int) {
        let tabs = (0...22).map { WorkbenchTab($0) }
        let closed = tabs.dropLast().reduce(WorkbenchTabLayout(pane: 1, tabs: tabs)) { layout, tab in layout.closing(tab.id, in: 1, remembering: limit) }
        expectNoDifference(closed.closed.map(\.tab.document), Array(first..<22))
        expectNoDifference(closed.orderedTabs.map(\.document), [22])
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
}
