internal import AppKit
private import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct WorkbenchTests {
    private static let tree = SplitTree(pane: "alpha").inserting("beta", relativeTo: "alpha", placement: .trailing, ratio: 0.75)
    private let controller = WorkbenchSplitViewController(tree: Self.tree) { pane in Text(pane) }

    init() { controller.loadViewIfNeeded() }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) static func aBatchSkipsAnOpeningThatHasBeenReplacedBeforeItsFirstTurn(reopens: Bool) async throws {
        let window = WorkbenchWindow<Int, String>()
        let commit = Deferred<Int, Never>()
        window.adopt([1: "Plan", 2: "Notes"], panels: [:])
        let first = window.occurrence(of: 1)
        window.requestClose([1, 2], .init(overlays: nil) { id in commit.resolve(id) })
        window.adopt(reopens ? [2: "Notes"] : [1: "Draft", 2: "Notes"], panels: [:])
        window.adopt([1: reopens ? "Plan" : "Draft", 2: "Notes"], panels: [:])
        let closed = try await commit.value()
        #expect(closed == 2)
        #expect(window.occurrence(of: 2) == nil)
        #expect(window.occurrence(of: 1)?.id == 1)
        #expect(window.occurrence(of: 1) != first)
        #expect(!window.isClosing(1))
    }

    @Test nonisolated static func aDropGoesToTheNearestEdgeAndToNoneInTheMiddle() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        #expect(Edge.nearest(to: CGPoint(x: 20, y: 200), in: bounds) == .leading)
        #expect(Edge.nearest(to: CGPoint(x: 380, y: 200), in: bounds) == .trailing)
        #expect(Edge.nearest(to: CGPoint(x: 200, y: 20), in: bounds) == .top)
        #expect(Edge.nearest(to: CGPoint(x: 200, y: 380), in: bounds) == .bottom)
        #expect(Edge.nearest(to: CGPoint(x: 200, y: 200), in: bounds) == nil)
    }

    @Test func aPaneKeepsItsViewThroughEveryEditThatKeepsThePane() {
        let view = controller.hostController(for: "alpha")
        let edits = [Self.tree.settingZoom("beta"), Self.tree.swapping("alpha", with: "beta"), Self.tree.inserting("gamma", relativeTo: "alpha", placement: .top), Self.tree.removing("beta")]
        let views = edits.map { edit in
            controller.applyTree(edit)
            return controller.hostController(for: "alpha")
        }
        let replaced = views.filter { shown in shown !== view }
        #expect(replaced.isEmpty)
    }

    @Test func aRemovedPaneGivesUpItsViewAndItsPlace() {
        controller.applyTree(Self.tree.removing("beta"))
        expectNoDifference(Array(controller.liveHosts.keys), ["alpha"])
        #expect(controller.children == [controller.hostController(for: "alpha")])
    }

    @Test func collapsedBranchesFollowAppKitItemOrder() throws {
        let split = try #require(Self.tree.root.split)
        let items = try #require((controller.children.first as? NSSplitViewController)?.splitViewItems)
        items.forEach { $0.canCollapse = true }
        controller.applyTree(Self.tree.resizing(splitID: split.id, ratio: split.ratio, collapsedBranch: .second))
        #expect(items.map(\.isCollapsed) == [false, true])
        controller.applyTree(Self.tree.resizing(splitID: split.id, ratio: split.ratio, collapsedBranch: .first))
        #expect(items.map(\.isCollapsed) == [true, false])
    }

    @Test func newRatiosKeepTheSplitsThatAreShown() {
        let splits = controller.children
        controller.applyTree(Self.tree.equalized())
        #expect(controller.children == splits)
    }

    @Test func eveningTheSplitsTellsTheOwnerOnce() {
        var told: [SplitTree<String>] = []
        controller.onTreeChanged = { tree in told.append(tree) }
        controller.equalizeSplitSizes(animated: false)
        controller.equalizeSplitSizes(animated: false)
        expectNoDifference(told, [Self.tree.equalized()])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) static func aTabMovedWhileItSavesClosesWhereItStandsAndOneOpenedAgainStays(isReopened: Bool) async throws {
        let (plan, notes, log) = (WorkbenchTab("Plan"), WorkbenchTab("Notes"), WorkbenchTab("Log"))
        var layout = WorkbenchTabLayout(pane: 1, tabs: [plan, notes, log]).moving(log.id, to: .split(2, beside: 1, placement: .trailing))
        let started = Deferred<Void, Never>()
        let written = Deferred<Void, Never>()
        let panels = [
            notes.id: WorkbenchPaneDescriptor(
                title: "Notes", isDirty: true,
                save: {
                    started.resolve()
                    _ = await written.outcome()
                })
        ]
        let window = WorkbenchWindow<WorkbenchTab<String>.ID, String>()
        func adopt(_ tabs: [WorkbenchTab<String>]) { window.adopt(Dictionary(uniqueKeysWithValues: tabs.map { tab in (tab.id, tab.document) }), panels: panels) }
        adopt(layout.orderedTabs)
        let overlays = OverlayController(host: PanelHost(offscreen: .detached, answer: { _ in .alertFirstButtonReturn }))
        let closing = WorkbenchWindow<WorkbenchTab<String>.ID, String>.Closing(overlays: overlays) { id in layout = layout.owner(of: id).map { owner in layout.closing(id, in: owner.pane) } ?? layout }
        let close = try #require(window.requestClose(notes.id, closing))
        #expect(window.isClosing(notes.id))
        try await started.value()
        layout = layout.moving(notes.id, to: .group(2))
        adopt(isReopened ? [plan, log] : layout.orderedTabs)
        adopt(layout.orderedTabs)
        #expect(window.isClosing(notes.id) != isReopened)
        written.resolve()
        let isClosed = await close.value
        #expect(!window.isClosing(notes.id))
        #expect(isClosed == !isReopened)
        expectNoDifference(layout.groups.mapValues { group in group.tabs.map(\.document) }, [1: ["Plan"], 2: isReopened ? ["Log", "Notes"] : ["Log"]])
    }
}
