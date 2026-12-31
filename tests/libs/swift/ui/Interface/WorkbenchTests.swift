internal import AppKit
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct WorkbenchTests {
    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aBatchSkipsAnOpeningThatHasBeenReplacedBeforeItsFirstTurn(reopens: Bool) async {
        let window = WorkbenchWindow<Int, String>()
        let (commits, commit) = AsyncStream<Int>.makeStream()
        window.adopt([1: "Plan", 2: "Notes"], panels: [:])
        let first = window.occurrence(of: 1)
        window.requestClose([1, 2], .init(overlays: nil) { id in commit.yield(id) })
        window.adopt(reopens ? [2: "Notes"] : [1: "Draft", 2: "Notes"], panels: [:])
        window.adopt([1: reopens ? "Plan" : "Draft", 2: "Notes"], panels: [:])
        let closed = await commits.first { @Sendable _ in true }
        #expect(closed == 2)
        #expect(window.occurrence(of: 2) == nil)
        #expect(window.occurrence(of: 1)?.id == 1)
        #expect(window.occurrence(of: 1) != first)
        #expect(!window.isClosing(1))
    }

    private static let tree = SplitTree(pane: "alpha").inserting("beta", relativeTo: "alpha", placement: .trailing, ratio: 0.75)

    @MainActor private static func shown() -> WorkbenchSplitViewController<String, Text> {
        let controller = WorkbenchSplitViewController(tree: tree) { pane in Text(pane) }
        controller.loadViewIfNeeded()
        return controller
    }

    @Test func aDropGoesToTheNearestEdgeAndToNoneInTheMiddle() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        #expect(Edge.nearest(to: CGPoint(x: 20, y: 200), in: bounds) == .leading)
        #expect(Edge.nearest(to: CGPoint(x: 380, y: 200), in: bounds) == .trailing)
        #expect(Edge.nearest(to: CGPoint(x: 200, y: 20), in: bounds) == .top)
        #expect(Edge.nearest(to: CGPoint(x: 200, y: 380), in: bounds) == .bottom)
        #expect(Edge.nearest(to: CGPoint(x: 200, y: 200), in: bounds) == nil)
    }

    @MainActor @Test func aPaneKeepsItsViewThroughEveryEditThatKeepsThePane() {
        let controller = Self.shown()
        let view = controller.hostController(for: "alpha")
        let edits = [Self.tree.settingZoom("beta"), Self.tree.swapping("alpha", with: "beta"), Self.tree.inserting("gamma", relativeTo: "alpha", placement: .top), Self.tree.removing("beta")]
        let views = edits.map { edit in
            controller.applyTree(edit)
            return controller.hostController(for: "alpha")
        }
        let replaced = views.filter { shown in shown !== view }
        #expect(replaced.isEmpty)
    }

    @MainActor @Test func aRemovedPaneGivesUpItsViewAndItsPlace() {
        let controller = Self.shown()
        controller.applyTree(Self.tree.removing("beta"))
        expectNoDifference(Array(controller.liveHosts.keys), ["alpha"])
        #expect(controller.children == [controller.hostController(for: "alpha")])
    }

    @MainActor @Test func newRatiosKeepTheSplitsThatAreShown() {
        let controller = Self.shown()
        let splits = controller.children
        controller.applyTree(Self.tree.equalized())
        #expect(controller.children == splits)
    }

    @MainActor @Test func eveningTheSplitsTellsTheOwnerOnce() {
        let controller = Self.shown()
        var told: [SplitTree<String>] = []
        controller.onTreeChanged = { tree in told.append(tree) }
        controller.equalizeSplitSizes(animated: false)
        controller.equalizeSplitSizes(animated: false)
        expectNoDifference(told, [Self.tree.equalized()])
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func aTabMovedWhileItSavesClosesWhereItStandsAndOneOpenedAgainStays(isReopened: Bool) async throws {
        let (plan, notes, log) = (WorkbenchTab("Plan"), WorkbenchTab("Notes"), WorkbenchTab("Log"))
        var layout = WorkbenchTabLayout(pane: 1, tabs: [plan, notes, log]).moving(log.id, to: .split(2, beside: 1, placement: .trailing))
        let (started, start) = AsyncStream<Void>.makeStream()
        let (written, finish) = AsyncStream<Void>.makeStream()
        let save: @MainActor @Sendable () async throws(any Error) -> Void = {
            start.yield()
            _ = await written.first { @Sendable _ in true }
        }
        let panels = [notes.id: WorkbenchPaneDescriptor(title: "Notes", isDirty: true, save: save)]
        let window = WorkbenchWindow<WorkbenchTab<String>.ID, String>()
        func adopt(_ tabs: [WorkbenchTab<String>]) { window.adopt(Dictionary(uniqueKeysWithValues: tabs.map { tab in (tab.id, tab.document) }), panels: panels) }
        adopt(layout.orderedTabs)
        let overlays = OverlayController(host: PanelHost(offscreen: .detached, answer: { _ in .alertFirstButtonReturn }))
        let closing = WorkbenchWindow<WorkbenchTab<String>.ID, String>.Closing(overlays: overlays) { id in layout = layout.owner(of: id).map { owner in layout.closing(id, in: owner.pane) } ?? layout }
        let close = try #require(window.requestClose(notes.id, closing))
        #expect(window.isClosing(notes.id))
        _ = await started.first { @Sendable _ in true }
        layout = layout.moving(notes.id, to: .group(2))
        adopt(isReopened ? [plan, log] : layout.orderedTabs)
        adopt(layout.orderedTabs)
        #expect(window.isClosing(notes.id) != isReopened)
        finish.yield()
        let isClosed = await close.value
        #expect(!window.isClosing(notes.id))
        #expect(isClosed == !isReopened)
        expectNoDifference(layout.groups.mapValues { group in group.tabs.map(\.document) }, [1: ["Plan"], 2: isReopened ? ["Log", "Notes"] : ["Log"]])
    }
}
