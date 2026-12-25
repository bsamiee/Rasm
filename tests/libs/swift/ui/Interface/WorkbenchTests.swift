internal import AppKit
internal import CustomDump
internal import Foundation
internal import OrderedCollections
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

    @MainActor @Test func workbenchControllerRetainsLiveHostsWithoutLeakingStacksAndHonorsHooks() throws {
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
        #expect(withGamma != controller.tree)
        controller.applyTree(withGamma)
        #expect(withGamma.inserting("delta", relativeTo: "gamma", placement: .bottom, allows: permitsSplit) == withGamma)
        controller.applyTree(controller.tree.removing("gamma"))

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
