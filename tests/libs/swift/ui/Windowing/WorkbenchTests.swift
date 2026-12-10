import AppKit
import Foundation
import OrderedCollections
import SwiftUI
import Testing
@testable import Windowing

@Suite("Windowing Workbench")
struct WorkbenchTests {
    // --- [OPERATIONS] ------------------------------------------------------------------

    @Test
    func splitTreeMutationsEqualizeZoomAndPreserveNormalizedArea() throws {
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
        let frameCountThree = frames.count == 3
        #expect(frameCountThree)
        let totalArea = frames.values.reduce(0.0) { sum, rect in sum + Double(rect.width * rect.height) }
        let totalAreaUnit = abs(totalArea - 1) < 0.001
        #expect(totalAreaUnit)
        if let frameA = frames["A"], let frameB = frames["B"], let frameC = frames["C"] {
            let widthAOk = abs(frameA.width - 1.0 / 3.0) < 0.01
            let widthBOk = abs(frameB.width - 2.0 / 3.0) < 0.01
            let heightCOk = abs(frameC.height - 0.5) < 0.01
            #expect(widthAOk)
            #expect(widthBOk)
            #expect(heightCOk)
        } else {
            Issue.record("Expected normalized frames for all three panes")
        }

        let zoomed = equalized.settingZoom("B")
        let zoomedFrames = zoomed.normalizedFrames()
        let singleZoomedFrame = zoomedFrames.count == 1
        let zoomedUnitBounds = zoomedFrames["B"] == SplitTree<String>.unitBounds
        #expect(singleZoomedFrame)
        #expect(zoomedUnitBounds)

        let encoded = try JSONEncoder().encode(zoomed)
        let decoded = try JSONDecoder().decode(SplitTree<String>.self, from: encoded)
        let codableRoundTripMatches = decoded == zoomed
        #expect(codableRoundTripMatches)

        let afterRemovingZoomed = zoomed.removing("B")
        let zoomedCleared = afterRemovingZoomed.zoomedPane == nil
        let remainingLeavesMatch = afterRemovingZoomed.leaves == ["A", "C"]
        #expect(zoomedCleared)
        #expect(remainingLeavesMatch)
    }

    @Test
    func splitTreeSpatialNeighborFindsAdjacentPanesAcrossTSplit() {
        let tree = SplitTree(pane: "left")
            .inserting("topRight", relativeTo: "left", placement: .trailing, ratio: 0.5)
            .inserting("bottomRight", relativeTo: "topRight", placement: .bottom, ratio: 0.5)

        let rightNeighbor = tree.neighbor(of: "left", direction: .right) == "topRight"
        let downNeighbor = tree.neighbor(of: "topRight", direction: .down) == "bottomRight"
        let upNeighbor = tree.neighbor(of: "bottomRight", direction: .up) == "topRight"
        let leftNeighbor = tree.neighbor(of: "bottomRight", direction: .left) == "left"
        let noLeftNeighbor = tree.neighbor(of: "left", direction: .left) == nil
        #expect(rightNeighbor)
        #expect(downNeighbor)
        #expect(upNeighbor)
        #expect(leftNeighbor)
        #expect(noLeftNeighbor)
    }

    @Test
    func splitTreeHistoryUndoRedoAndBoundedDepth() {
        var history = SplitTreeHistory(initial: SplitTree(pane: "A"), maxDepth: 2)
        history.commit(history.current.inserting("B", relativeTo: "A", placement: .trailing))
        history.commit(history.current.inserting("C", relativeTo: "B", placement: .bottom))
        history.commit(history.current.swapping("A", with: "C"))

        let undoStackBounded = history.undoStack.count == 2
        #expect(undoStackBounded)
        let didUndo = history.undo()
        #expect(didUndo)
        let undoneLeavesMatch = history.current.leaves == ["A", "B", "C"]
        #expect(undoneLeavesMatch)
        let didRedo = history.redo()
        #expect(didRedo)
        let redoneLeavesMatch = history.current.leaves == ["C", "B", "A"]
        #expect(redoneLeavesMatch)
    }

    @Test
    func dropZoneResolvesFiveRegionsDeterministically() {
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

    @MainActor
    @Test
    func workbenchControllerRetainsLiveHostsWithoutLeakingStacksAndHonorsHooks() async {
        let initialTree = SplitTree(pane: "alpha").inserting("beta", relativeTo: "alpha", placement: .trailing)
        let controller = WorkbenchSplitViewController(tree: initialTree) { paneID in
            Text(paneID)
        }
        controller.loadViewIfNeeded()
        let singleContainerAfterLoad = controller.view.subviews.count == 1
        #expect(singleContainerAfterLoad)

        let alphaHost = controller.hostController(for: "alpha")
        let betaHost = controller.hostController(for: "beta")
        #expect(alphaHost.sizingOptions.isEmpty)

        controller.applyTree(initialTree.settingZoom("alpha"))
        let alphaRetainedOnZoom = controller.liveHosts["alpha"] === alphaHost
        #expect(alphaRetainedOnZoom)

        controller.applyTree(initialTree.removing("beta"))
        let alphaRetainedOnRemove = controller.liveHosts["alpha"] === alphaHost
        let betaPrunedOnRemove = controller.liveHosts["beta"] == nil
        let hostLookupMatches = controller.hostController(for: "alpha") === alphaHost
        let singleContainerAfterRebuilds = controller.view.subviews.count == 1
        #expect(alphaRetainedOnRemove)
        #expect(betaPrunedOnRemove)
        #expect(hostLookupMatches)
        #expect(singleContainerAfterRebuilds)

        controller.decisionHooks = SplitPaneDecisionHooks(
            shouldSplitPane: { pane, _ in pane == "alpha" },
            shouldClosePane: { pane in pane != "alpha" },
        )
        let allowedSplit = controller.requestSplit("gamma", relativeTo: "alpha", placement: .trailing)
        let vetoedSplit = controller.requestSplit("delta", relativeTo: "gamma", placement: .bottom)
        let vetoedClose = await controller.requestClose("alpha")
        let allowedClose = await controller.requestClose("gamma")
        #expect(allowedSplit)
        #expect(!vetoedSplit)
        #expect(!vetoedClose)
        #expect(allowedClose)

        var emittedTree: SplitTree<String>?
        controller.onTreeChanged = { next in emittedTree = next }
        let asymmetric = SplitTree(pane: "alpha")
            .inserting("beta", relativeTo: "alpha", placement: .trailing, ratio: 0.75)
            .inserting("gamma", relativeTo: "beta", placement: .bottom, ratio: 0.25)
        controller.applyTree(asymmetric)
        controller.equalizeSplitSizes(animated: false)
        let emittedFrameCount = emittedTree?.normalizedFrames().count == 3
        #expect(emittedFrameCount)
        #expect(!WorkbenchStrings.loading.isEmpty)
        #expect(!WorkbenchStrings.closeNamed("Tab").isEmpty)
        _ = betaHost
    }
}
