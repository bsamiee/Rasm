internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Synchronization
internal import Testing
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct TilingRegressionTests {
    private func leaf(_ id: Int) -> TilingNode<Int> {
        .leaf(members: [id], mruOrder: [id], activeIndex: 0)
    }

    private final class WorkCount: Sendable {
        let operations = Mutex(0)
    }

    private struct CountedID: Hashable, Sendable {
        let value: Int
        let work: WorkCount

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.work.operations.withLock { $0 += 1 }
            return lhs.value == rhs.value
        }

        func hash(into hasher: inout Hasher) {
            work.operations.withLock { $0 += 1 }
            hasher.combine(value)
        }
    }

    @Test
    func absentRemovalVisitsSkewedMixedTreeWithinLinearMemberWorkBudget() {
        let work = WorkCount()
        let count = 16
        let ids = (0..<count).map { CountedID(value: $0, work: work) }
        let leaves = ids.map { TilingNode<CountedID>.leaf(members: [$0], mruOrder: [$0], activeIndex: 0) }
        let tree = leaves.dropFirst().enumerated().reduce(leaves[0]) { branch, entry in
            entry.offset.isMultiple(of: 2)
                ? .container(style: .accordion, weights: [2, 3], children: [branch, entry.element], activeIndex: 1)
                : .split(axis: .vertical, ratio: 0.4, first: branch, second: entry.element)
        }
        let result = tree.removing(CountedID(value: -1, work: work))
        let operations = work.operations.withLock { $0 }
        let budget = count * 64
        #expect(operations < budget, "Removal performed \(operations) ID comparisons and hashes for \(count) members")
        expectNoDifference(result?.windowIDs.map(\.value), Array(0..<count))
    }

    @Test
    func legacyContainerStyleTokensRemainStableAndVerticalTokensRoundTrip() throws {
        let legacy = Data("\"tiles\"".utf8)
        let vertical = Data("\"v_accordion\"".utf8)
        expectNoDifference(try JSONDecoder().decode(ContainerStyle.self, from: legacy), .tiles)
        expectNoDifference(try JSONEncoder().encode(ContainerStyle.tiles), legacy)
        let decoded = try JSONDecoder().decode(ContainerStyle.self, from: vertical)
        expectNoDifference(decoded.kind, .accordion)
        expectNoDifference(decoded.axis, .vertical)
        expectNoDifference(try JSONEncoder().encode(decoded), vertical)
    }

    @Test
    func verticalContainersAllocateAlongTheirAxisAndResizeAdjacentTiles() throws {
        let node = TilingNode<Int>.container(
            axis: .vertical,
            style: .tiles,
            weights: [1, 2],
            children: [leaf(1), leaf(2)],
            activeIndex: 0,
        )
        let bounds = CGRect(x: 10, y: 20, width: 200, height: 320)
        let frames = node.resolveFrames(in: bounds, gap: 20)
        expectNoDifference(frames[1], CGRect(x: 10, y: 20, width: 200, height: 100))
        expectNoDifference(frames[2], CGRect(x: 10, y: 140, width: 200, height: 200))
        expectNoDifference(node.axisWeight(for: .vertical), 2)
        expectNoDifference(node.axisWeight(for: .horizontal), 1)

        let hit = try #require(node.splitBoundaryHit(at: CGPoint(x: 50, y: 130), in: bounds, gap: 20))
        expectNoDifference(hit.axis, .vertical)
        expectNoDifference(hit.position, 130)
        let resized = node.updatingSplitRatio(at: hit.path, ratio: 0.75).resolveFrames(in: bounds, gap: 20)
        expectNoDifference(resized[1], CGRect(x: 10, y: 20, width: 200, height: 225))
        expectNoDifference(resized[2], CGRect(x: 10, y: 265, width: 200, height: 75))
    }

    @Test
    func normalizationFlattensSameAxisWithoutChangingProportionalAllocation() throws {
        let nested = TilingNode<Int>.container(
            axis: .horizontal,
            style: .tiles,
            weights: [2, 3],
            children: [leaf(1), leaf(2)],
            activeIndex: 1,
        )
        let node = TilingNode<Int>.container(
            axis: .horizontal,
            style: .tiles,
            weights: [3, 5],
            children: [nested, leaf(3)],
            activeIndex: 0,
        )
        let normalized = try #require(node.normalized())
        guard case .container(let style, _, let children, let activeIndex) = normalized else {
            Issue.record("Normalization must retain the three-tile container")
            return
        }
        expectNoDifference(style.axis, .horizontal)
        expectNoDifference(children, [leaf(1), leaf(2), leaf(3)])
        expectNoDifference(activeIndex, 1)
        expectNoDifference(normalized.normalized(), normalized)
        let frames = normalized.resolveFrames(in: CGRect(x: 0, y: 0, width: 800, height: 200))
        let tolerance: Double = 1e-9
        let width1Error: Double = abs((frames[1]?.width ?? 0) - 120)
        let width2Error: Double = abs((frames[2]?.width ?? 0) - 180)
        let width3Error: Double = abs((frames[3]?.width ?? 0) - 500)
        #expect(width1Error < tolerance)
        #expect(width2Error < tolerance)
        #expect(width3Error < tolerance)

        let wrapper = TilingNode<Int>.container(axis: .vertical, style: .tiles, weights: [7], children: [nested], activeIndex: 0)
        let wrapped = TilingNode<Int>.container(axis: .horizontal, style: .tiles, weights: [3, 5], children: [wrapper, leaf(3)], activeIndex: 0)
        expectNoDifference(wrapped.normalized(), normalized)
    }

    @Test
    func normalizationKeepsPerpendicularContainersAndBalancesTheirAxisWeights() {
        let vertical = TilingNode<Int>.container(
            axis: .vertical,
            style: .tiles,
            weights: [4, 1],
            children: [leaf(2), leaf(3)],
            activeIndex: 0,
        )
        let node = TilingNode<Int>.container(
            axis: .horizontal,
            style: .tiles,
            weights: [1, 4],
            children: [leaf(1), vertical],
            activeIndex: 0,
        )
        let frames = node.normalized()?.balanced().resolveFrames(
            in: CGRect(x: 0, y: 0, width: 240, height: 300)
        )
        expectNoDifference(frames?[1], CGRect(x: 0, y: 0, width: 120, height: 300))
        expectNoDifference(frames?[2], CGRect(x: 120, y: 0, width: 120, height: 150))
        expectNoDifference(frames?[3], CGRect(x: 120, y: 150, width: 120, height: 150))
    }

    @Test
    func removingMixedBranchesPreservesSurvivorWeightsAndActiveMember() {
        let active = TilingNode<Int>.leaf(members: [2, 3, 4], mruOrder: [3, 4, 2], activeIndex: 1)
        let node = TilingNode<Int>.container(
            axis: .vertical,
            style: .accordion,
            weights: [3, 5, 7],
            children: [leaf(1), active, leaf(5)],
            activeIndex: 1,
        )
        let pruned = node.removing(1)?.removing(3)
        guard case .container(_, let weights, let children, let index)? = pruned else {
            Issue.record("Removing a sibling must retain the accordion")
            return
        }
        expectNoDifference(weights, [5, 7])
        expectNoDifference(index, 0)
        expectNoDifference(children, [.leaf(members: [2, 4], mruOrder: [4, 2], activeIndex: 1), leaf(5)])
    }

    @Test
    func insertingBesideNestedTargetDoesNotAppendToUnrelatedContainer() {
        let nested = TilingNode<Int>.container(
            axis: .vertical,
            style: .tiles,
            weights: [1, 2],
            children: [leaf(2), leaf(3)],
            activeIndex: 1,
        )
        let node = TilingNode<Int>.container(
            axis: .horizontal,
            style: .tiles,
            weights: [1, 1],
            children: [leaf(1), nested],
            activeIndex: 0,
        )
        let inserted = TilingWorkspace<Int>(root: node).inserting(4, beside: 2, axis: .vertical)
        let frames = inserted.root?.resolveFrames(in: CGRect(x: 0, y: 0, width: 400, height: 300))
        expectNoDifference(inserted.root?.windowIDs, [1, 2, 4, 3])
        expectNoDifference(frames?[1], CGRect(x: 0, y: 0, width: 200, height: 300))
        expectNoDifference(frames?[2], CGRect(x: 200, y: 0, width: 200, height: 50))
        expectNoDifference(frames?[4], CGRect(x: 200, y: 50, width: 200, height: 50))
        expectNoDifference(frames?[3], CGRect(x: 200, y: 100, width: 200, height: 200))
    }

    @Test
    func sameAxisInsertionCreatesAnAdjacentSiblingWithoutResizingOtherTiles() {
        let node = TilingNode<Int>.container(
            axis: .horizontal,
            style: .tiles,
            weights: [3, 5],
            children: [leaf(1), leaf(2)],
            activeIndex: 0,
        )
        let edited = node.inserting(3, beside: 1, axis: .horizontal, ratio: 1.0 / 3)
        guard case .container(_, _, let children, let active) = edited else {
            Issue.record("Same-axis insertion must retain the container")
            return
        }
        expectNoDifference(children, [leaf(1), leaf(3), leaf(2)])
        expectNoDifference(active, 1)
        let frames = edited.resolveFrames(in: CGRect(x: 0, y: 0, width: 800, height: 100))
        let tolerance: Double = 1e-9
        let width1Error: Double = abs((frames[1]?.width ?? 0) - 100)
        let width3Error: Double = abs((frames[3]?.width ?? 0) - 200)
        let width2Error: Double = abs((frames[2]?.width ?? 0) - 500)
        #expect(width1Error < tolerance)
        #expect(width3Error < tolerance)
        #expect(width2Error < tolerance)
    }

    @Test
    func missingInsertionTargetStillAddsTheWindowToTheWorkspace() {
        let workspace = TilingWorkspace<Int>(root: leaf(1)).inserting(2, beside: 99)
        expectNoDifference(workspace.root?.windowIDs, [1, 2])
        expectNoDifference(workspace.state(of: 2), .tiled)
    }

    @Test
    func stackCapacityRefusesTheWholeDropAndStackMembersShareBounds() {
        let stack = TilingNode<Int>.leaf(members: [1, 2], mruOrder: [2, 1], activeIndex: 1)
        let workspace = TilingWorkspace<Int>(
            root: .split(axis: .horizontal, ratio: 0.5, first: stack, second: leaf(3)),
            policy: TilingPolicy(maxLeafMembers: 2),
        )
        expectNoDifference(workspace.stacking(3, onto: 1), workspace)
        let bounds = CGRect(x: 10, y: 20, width: 180, height: 210)
        expectNoDifference(stack.resolveFrames(in: bounds), [1: bounds, 2: bounds])
    }

    @Test
    func stackFocusCyclesAndUnstacksWithoutLosingWindows() {
        let workspace = TilingWorkspace<Int>(root: .split(axis: .horizontal, ratio: 0.5, first: leaf(1), second: leaf(2)))
            .applyingDrop(.centerStack, dragged: 2, onto: 1)
        expectNoDifference(workspace.root, .leaf(members: [1, 2], mruOrder: [2, 1], activeIndex: 1))
        let focused = workspace.focusingMember(1)
        expectNoDifference(focused.root, .leaf(members: [1, 2], mruOrder: [1, 2], activeIndex: 0))
        let cycled = focused.cyclingStack(containing: 1, offset: -1)
        expectNoDifference(cycled.root, .leaf(members: [1, 2], mruOrder: [2, 1], activeIndex: 1))
        let unstacked = cycled.unstacking(2, axis: .vertical)
        let frames = unstacked.root?.resolveFrames(in: CGRect(x: 0, y: 0, width: 100, height: 200))
        expectNoDifference(frames?[1], CGRect(x: 0, y: 0, width: 100, height: 100))
        expectNoDifference(frames?[2], CGRect(x: 0, y: 100, width: 100, height: 100))
    }

    @Test
    func oldStateSetsBecomeExclusiveAndTransitionsPreserveStateOfSurvivors() {
        let workspace = TilingWorkspace<Int>(root: leaf(1), floating: [1, 2], fullscreen: [2], minimized: [2, 3], hidden: [3, 4])
        expectNoDifference(workspace.states, [1: .floating, 2: .fullscreen, 3: .minimized, 4: .hidden])
        expectNoDifference(workspace.togglingFloating(1).state(of: 1), .tiled)
        let removed = workspace.removing(3)
        expectNoDifference(removed.states, [1: .floating, 2: .fullscreen, 4: .hidden])
        expectNoDifference(removed.state(of: 3), nil)
    }
}
