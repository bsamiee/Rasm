internal import AppKit
internal import CustomDump
internal import Foundation
internal import OrderedCollections
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct WorkbenchTests {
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
        let leavesMatch = tree.leaves == ["A", "B", "C"]
        let pathToC = tree.path(to: "C")
        let pathMatches = pathToC == [.second, .second]
        let missingPathIsNil = tree.path(to: "Z") == nil
        #expect(leavesMatch)
        #expect(pathMatches)
        #expect(missingPathIsNil)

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

    @Test func splitTreeHistoryUndoRedoAndBoundedDepth() {
        var history = SplitTreeHistory(initial: SplitTree(pane: "A"), maxDepth: 2)
        history = history.committing(history.current.inserting("B", relativeTo: "A", placement: .trailing))
        history = history.committing(history.current.inserting("C", relativeTo: "B", placement: .bottom))
        history = history.committing(history.current.swapping("A", with: "C"))

        expectNoDifference(history.undoStack.count, 2)
        let undone = history.undoing()
        #expect(undone != nil)
        history = undone ?? history
        expectNoDifference(history.current.leaves, ["A", "B", "C"])
        let redone = history.redoing()
        #expect(redone != nil)
        history = redone ?? history
        expectNoDifference(history.current.leaves, ["C", "B", "A"])
    }

    @Test func dropZoneResolvesFiveRegionsDeterministically() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        let leading = SplitDropZone.resolve(point: CGPoint(x: 20, y: 200), in: bounds) == .leading
        let trailing = SplitDropZone.resolve(point: CGPoint(x: 380, y: 200), in: bounds) == .trailing
        let top = SplitDropZone.resolve(point: CGPoint(x: 200, y: 20), in: bounds) == .top
        let bottom = SplitDropZone.resolve(point: CGPoint(x: 200, y: 380), in: bounds) == .bottom
        let center = SplitDropZone.resolve(point: CGPoint(x: 200, y: 200), in: bounds) == .center
        #expect(leading)
        #expect(trailing)
        #expect(top)
        #expect(bottom)
        #expect(center)
    }

    @Test func reopeningAHiddenTabRestoresItsGroupAndPreservesNavigation() throws {
        let first = WorkbenchTab("Notes")
        let second = WorkbenchTab("Preview", kind: .preview)
        let tree = SplitTree(pane: 1).inserting(2, relativeTo: 1, placement: .bottom)
        let layout = try #require(WorkbenchTabLayout(window: WorkbenchWindowState(tree), groups: [1: WorkbenchTabGroup(), 2: WorkbenchTabGroup([first, second])]))
        let hidden = layout.replacingWindow(WorkbenchWindowState(tree.removing(2)))
        let reopened = hidden.opening(second, in: 1)
        expectNoDifference(reopened.window.activePane, 2)
        expectNoDifference(reopened.window.tree.leaves, [1, 2])
        expectNoDifference(reopened.groups[1]?.tabs, [])
        expectNoDifference(reopened.groups[2]?.selected, second)
        expectNoDifference(reopened.stepping(.back, in: 2)?.groups[2]?.selected, first)
    }

    @MainActor @Test func workbenchControllerRetainsLiveHostsWithoutLeakingStacksAndHonorsHooks() async throws {
        let initialTree = SplitTree(pane: "alpha").inserting("beta", relativeTo: "alpha", placement: .trailing)
        let controller = WorkbenchSplitViewController(tree: initialTree) { paneID in Text(paneID) }
        controller.loadViewIfNeeded()
        expectNoDifference(controller.view.subviews.count, 1)

        let alphaHost = controller.hostController(for: "alpha")
        let betaHost = controller.hostController(for: "beta")
        #expect(alphaHost.sizingOptions.isEmpty)

        controller.applyTree(initialTree.settingZoom("alpha"))
        #expect(controller.liveHosts["alpha"] === alphaHost)
        #expect(controller.liveHosts["beta"] === betaHost)

        controller.applyTree(initialTree.removing("beta"))
        #expect(controller.liveHosts["alpha"] === alphaHost)
        expectNoDifference(controller.liveHosts["beta"], nil)
        #expect(controller.hostController(for: "alpha") === alphaHost)
        expectNoDifference(controller.view.subviews.count, 1)

        let permitsSplit = { (pane: String, _: SplitPlacement) in pane == "alpha" }
        let withGamma = controller.tree.inserting("gamma", relativeTo: "alpha", placement: .trailing, allows: permitsSplit)
        let allowedSplit = withGamma != controller.tree
        controller.applyTree(withGamma)
        let vetoedSplit = withGamma.inserting("delta", relativeTo: "gamma", placement: .bottom, allows: permitsSplit) != withGamma
        let alpha = PanelDescriptor(title: "Alpha", shouldClose: { false })
        let gamma = PanelDescriptor(title: "Gamma", shouldClose: { true })
        let vetoedClose = await alpha.permitsClose { _ in true }
        let allowedClose = await gamma.permitsClose { _ in true }
        controller.applyTree(allowedClose ? controller.tree.removing("gamma") : controller.tree)
        #expect(allowedSplit)
        #expect(!vetoedSplit)
        #expect(!vetoedClose)
        #expect(allowedClose)

        var emittedTree: SplitTree<String>?
        controller.onTreeChanged = { next in emittedTree = next }
        let asymmetric = SplitTree(pane: "alpha").inserting("beta", relativeTo: "alpha", placement: .trailing, ratio: 0.75).inserting("gamma", relativeTo: "beta", placement: .bottom, ratio: 0.25)
        controller.applyTree(asymmetric)
        let rootController = try #require(controller.children.first as? NSSplitViewController)
        let splitID: UUID? =
            switch asymmetric.root {
            case .split(let split): split.id
            case .leaf, .empty: nil
            }
        controller.applyTree(asymmetric.resizing(splitID: try #require(splitID), ratio: 0.6))
        #expect(controller.children.first === rootController)
        controller.equalizeSplitSizes(animated: false)
        #expect(controller.children.first === rootController)
        expectNoDifference(emittedTree?.normalizedFrames(), asymmetric.equalized().normalizedFrames())
    }
}
