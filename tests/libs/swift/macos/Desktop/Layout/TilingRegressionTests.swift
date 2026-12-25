internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import PropertyBased
internal import Synchronization
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct TilingRegressionTests {
    private final class WorkCount: Sendable { let operations = Mutex(0) }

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

    private func leaf(_ id: Int) -> TilingNode<Int> { .stack(TileStack([id])) }

    private func tiles(_ children: (TilingNode<Int>, Double)..., style: ContainerStyle = .tiles, activeIndex: Int = 0) -> TilingNode<Int> {
        .container(.init(style: style, children: children.map { node, weight in .init(node, weight: weight) }, activeIndex: activeIndex))
    }

    private static let trees = Gen.int(in: 0...999).array(of: 1...12)

    private func tree(_ codes: [Int], styles: [ContainerStyle] = ContainerStyle.allCases) -> TilingNode<Int> {
        func joined(_ nodes: ArraySlice<TilingNode<Int>>, _ code: Int) -> TilingNode<Int> {
            let children = nodes.enumerated().map { index, node in TilingNode<Int>.Container.Child(node, weight: Double((code / 7 + index * 3) % 5)) }
            return .container(.init(style: styles[code % styles.count], children: children, activeIndex: code % 3))
        }
        let nodes = codes.enumerated().reduce(into: [TilingNode<Int>]()) { nodes, entry in
            nodes.append(leaf(entry.offset))
            let held = entry.element % 4
            nodes = held == 0 ? nodes : nodes.dropLast(held) + [joined(nodes.suffix(held), entry.element)]
        }
        return joined(nodes[...], codes[0])
    }

    private func rounded(_ frames: [Int: CGRect]?) -> [Int: CGRect]? { frames?.mapValues { frame in frame.pixelAligned(scale: 1_000) } }

    // --- [STYLES]

    @Test func containerStyleTokensRemainStableAndVerticalTokensRoundTrip() throws {
        let horizontal = Data("\"tiles\"".utf8)
        let vertical = Data("\"v_accordion\"".utf8)
        expectNoDifference(try JSONDecoder().decode(ContainerStyle.self, from: horizontal), .tiles)
        expectNoDifference(try JSONEncoder().encode(ContainerStyle.tiles), horizontal)
        let decoded = try JSONDecoder().decode(ContainerStyle.self, from: vertical)
        expectNoDifference(decoded, ContainerStyle(kind: .accordion, axis: .vertical))
        expectNoDifference(try JSONEncoder().encode(decoded), vertical)
    }

    // --- [DIVIDERS]

    @Test func verticalContainersAllocateAlongTheirAxisAndResizeAdjacentTiles() throws {
        let workspace = TilingWorkspace(root: tiles((leaf(1), 1), (leaf(2), 2), style: ContainerStyle(kind: .tiles, axis: .vertical)))
        let bounds = CGRect(x: 10, y: 20, width: 200, height: 320)
        expectNoDifference(rounded(workspace.root?.frames(in: bounds, gap: 20)), [1: CGRect(x: 10, y: 20, width: 200, height: 100), 2: CGRect(x: 10, y: 140, width: 200, height: 200)])

        let divider = try #require(workspace.root?.divider(at: CGPoint(x: 50, y: 130), in: bounds, gap: 20))
        expectNoDifference(divider.axis, .vertical)
        expectNoDifference(divider.position, 130)
        expectNoDifference([divider.edge(for: 1), divider.edge(for: 2), divider.edge(for: 3)], [.down, .up, nil])
        let resized = workspace.resizing(divider, to: 0.75)
        expectNoDifference(rounded(resized.root?.frames(in: bounds, gap: 20)), [1: CGRect(x: 10, y: 20, width: 200, height: 225), 2: CGRect(x: 10, y: 265, width: 200, height: 75)])
        let restored = resized.restoring(divider, from: workspace)
        expectNoDifference(rounded(restored.root?.frames(in: bounds, gap: 20)), rounded(workspace.root?.frames(in: bounds, gap: 20)))
    }

    @Test func draggingADividerStopsAtTheMinimumSizeOfEitherSide() throws {
        let workspace = TilingWorkspace(root: .split(axis: .horizontal, first: leaf(1), second: .split(axis: .horizontal, first: leaf(2), second: leaf(3))))
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 200)
        let origin = CGPoint(x: 400, y: 100)
        let divider = try #require(workspace.root?.divider(at: origin, in: bounds, minimumSize: CGSize(width: 100, height: 100)))
        let width = { (x: Double) in self.rounded(workspace.resizing(divider, to: CGPoint(x: x, y: 100), from: origin).root?.frames(in: bounds))?[1]?.width }
        expectNoDifference([0, 300, 800].map(width), [100, 300, 600])
    }

    // --- [NORMALIZATION]

    @Test func joiningNestedContainersIsDoneInOnePassAndMovesNoWindow() async {
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        await propertyCheck(
            input: Self.trees,
            perform: { codes in
                let node = self.tree(codes)
                let normalized = node.retaining()
                expectNoDifference(normalized?.retaining(), normalized)
                expectNoDifference(normalized?.activeWindow, node.activeWindow)
                expectNoDifference(self.rounded(normalized?.frames(in: bounds)), self.rounded(node.frames(in: bounds)))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func focusingAWindowMovesNoneOutsideAnAccordion() async {
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let styles = ContainerStyle.allCases.filter { style in style.kind != .accordion }
        await propertyCheck(
            input: Self.trees,
            perform: { codes in
                let workspace = TilingWorkspace(root: self.tree(codes, styles: styles))
                let frames = workspace.root?.frames(in: bounds, gap: 10)
                codes.indices.forEach { id in expectNoDifference(workspace.focusing(id).root?.frames(in: bounds, gap: 10), frames) }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func balancingWeighsEachChildByTheTilesItHoldsAlongTheAxis() {
        let vertical = tiles((leaf(2), 4), (leaf(3), 1), style: ContainerStyle(kind: .tiles, axis: .vertical))
        let workspace = TilingWorkspace(root: tiles((leaf(1), 1), (vertical, 4)))
        expectNoDifference(
            rounded(workspace.balancing().root?.frames(in: CGRect(x: 0, y: 0, width: 240, height: 300))),
            [1: CGRect(x: 0, y: 0, width: 120, height: 300), 2: CGRect(x: 120, y: 0, width: 120, height: 150), 3: CGRect(x: 120, y: 150, width: 120, height: 150)])
    }

    @Test func removalWorkPerMemberStaysTheSameAsASkewedTreeGrows() {
        let operationsPerMember = { (count: Int) -> Int in
            let work = WorkCount()
            let leaves = (0..<count).map { value in TilingNode.stack(TileStack([CountedID(value: value, work: work)])) }
            let tree = leaves.dropFirst().enumerated().reduce(leaves[0]) { branch, entry in
                entry.offset.isMultiple(of: 2)
                    ? .container(.init(style: .accordion, children: [.init(branch, weight: 2), .init(entry.element, weight: 3)], activeIndex: 1))
                    : .split(axis: .vertical, ratio: 0.4, first: branch, second: entry.element)
            }
            let absent = CountedID(value: -1, work: work)
            let built = work.operations.withLock { operations in operations }
            let kept = tree.retaining { member in member != absent }
            let operations = work.operations.withLock { operations in operations } - built
            expectNoDifference(kept?.windowIDs.map(\.value), Array(0..<count))
            return operations / count
        }
        expectNoDifference(operationsPerMember(64), operationsPerMember(16))
    }

    @Test func removingMixedBranchesPreservesSurvivorWeightsAndActiveMember() {
        let style = ContainerStyle(kind: .accordion, axis: .vertical)
        let workspace = TilingWorkspace(root: tiles((leaf(1), 3), (.stack(TileStack([2, 3, 4], recent: [3, 4, 2])), 5), (leaf(5), 7), style: style, activeIndex: 1))
        expectNoDifference(workspace.removing(1).removing(3).root, tiles((.stack(TileStack([2, 4], recent: [4, 2])), 5), (leaf(5), 7), style: style))
    }

    // --- [INSERTION]

    @Test func insertingBesideNestedTargetDoesNotAppendToUnrelatedContainer() {
        let nested = tiles((leaf(2), 1), (leaf(3), 2), style: ContainerStyle(kind: .tiles, axis: .vertical), activeIndex: 1)
        let inserted = TilingWorkspace(root: tiles((leaf(1), 1), (nested, 1))).inserting(4, beside: 2, axis: .vertical)
        expectNoDifference(inserted.root?.windowIDs, [1, 2, 4, 3])
        expectNoDifference(
            rounded(inserted.root?.frames(in: CGRect(x: 0, y: 0, width: 400, height: 300))),
            [
                1: CGRect(x: 0, y: 0, width: 200, height: 300), 2: CGRect(x: 200, y: 0, width: 200, height: 50), 4: CGRect(x: 200, y: 50, width: 200, height: 50),
                3: CGRect(x: 200, y: 100, width: 200, height: 200)
            ])
    }

    @Test func sameAxisInsertionCreatesAnAdjacentSiblingWithoutResizingOtherTiles() {
        let edited = TilingWorkspace(root: tiles((leaf(1), 3), (leaf(2), 5))).inserting(3, beside: 1, axis: .horizontal, ratio: 1.0 / 3)
        expectNoDifference(edited.root?.windowIDs, [1, 3, 2])
        expectNoDifference(edited.root?.activeWindow, 3)
        expectNoDifference(
            rounded(edited.root?.frames(in: CGRect(x: 0, y: 0, width: 800, height: 100))),
            [1: CGRect(x: 0, y: 0, width: 100, height: 100), 3: CGRect(x: 100, y: 0, width: 200, height: 100), 2: CGRect(x: 300, y: 0, width: 500, height: 100)])
    }

    @Test func missingInsertionTargetStillAddsTheWindowToTheWorkspace() { expectNoDifference(TilingWorkspace(root: leaf(1)).inserting(2, beside: 99).root?.windowIDs, [1, 2]) }

    // --- [STACKS]

    @Test func stackCapacityRefusesTheWholeDropAndStackMembersShareBounds() {
        let stack = TilingNode.stack(TileStack([1, 2], recent: [2, 1]))
        let workspace = TilingWorkspace(root: .split(axis: .horizontal, first: stack, second: leaf(3)), stackLimit: 2)
        #expect(throws: TilingWorkspace<Int>.Refusal.stackCapacity) { try workspace.placing(3, at: .centerStack, of: 1) }
        expectNoDifference(workspace.dropping(.centerStack, dragging: 3, onto: 1), workspace)
        let bounds = CGRect(x: 10, y: 20, width: 180, height: 210)
        expectNoDifference(stack.frames(in: bounds), [1: bounds, 2: bounds])
    }

    @Test func stackFocusCyclesAndUnstacksWithoutLosingWindows() {
        let workspace = TilingWorkspace(root: .split(axis: .horizontal, first: leaf(1), second: leaf(2))).dropping(.centerStack, dragging: 2, onto: 1)
        expectNoDifference(workspace.root, .stack(TileStack([1, 2], recent: [2, 1])))
        let focused = workspace.focusing(1)
        expectNoDifference(focused.root, .stack(TileStack([1, 2], recent: [1, 2])))
        expectNoDifference(focused.cyclingStack(containing: 1, offset: -1), workspace)
        expectNoDifference(focused.togglingFloating(2).dropping(.centerStack, dragging: 2, onto: 1), workspace)
        expectNoDifference(
            rounded(workspace.unstacking(2, toward: .down).root?.frames(in: CGRect(x: 0, y: 0, width: 100, height: 200))),
            [1: CGRect(x: 0, y: 0, width: 100, height: 100), 2: CGRect(x: 0, y: 100, width: 100, height: 100)])
    }

    @Test func floatingMarksToggleAndLeaveWithTheirWindow() {
        let workspace = TilingWorkspace(root: leaf(1), states: [1: .floating, 2: .floating, 3: .floating])
        expectNoDifference(workspace.tiled(), nil)
        expectNoDifference(workspace.togglingFloating(1).states, [2: .floating, 3: .floating])
        let removed = workspace.removing(3)
        expectNoDifference(removed.states, [1: .floating, 2: .floating])
        #expect(removed.contains(2) && !removed.contains(3))
    }
}
