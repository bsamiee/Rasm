internal import AppKit
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct WorkbenchTests {
    @Test func dropZoneResolvesFiveRegionsDeterministically() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        #expect(SplitDropZone.resolve(point: CGPoint(x: 20, y: 200), in: bounds) == .leading)
        #expect(SplitDropZone.resolve(point: CGPoint(x: 380, y: 200), in: bounds) == .trailing)
        #expect(SplitDropZone.resolve(point: CGPoint(x: 200, y: 20), in: bounds) == .top)
        #expect(SplitDropZone.resolve(point: CGPoint(x: 200, y: 380), in: bounds) == .bottom)
        #expect(SplitDropZone.resolve(point: CGPoint(x: 200, y: 200), in: bounds) == .center)
    }

    private static let tree = SplitTree(pane: "alpha").inserting("beta", relativeTo: "alpha", placement: .trailing, ratio: 0.75)

    @MainActor private static func shown() -> WorkbenchSplitViewController<String, Text> {
        let controller = WorkbenchSplitViewController(tree: tree) { pane in Text(pane) }
        controller.loadViewIfNeeded()
        return controller
    }

    @MainActor @Test func aPaneKeepsItsViewThroughEveryEditThatKeepsThePane() {
        let controller = Self.shown()
        let view = controller.hostController(for: "alpha")
        let edits = [Self.tree.settingZoom("beta"), Self.tree.swapping("alpha", with: "beta"), Self.tree.inserting("gamma", relativeTo: "alpha", placement: .top), Self.tree.removing("beta")]
        let views = edits.map { edit in
            controller.applyTree(edit)
            return controller.hostController(for: "alpha")
        }
        #expect(views.filter { shown in shown !== view } == [])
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
}
