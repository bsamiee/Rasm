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
        .container(.init(.styled(style), children: children.map { node, weight in .init(node, weight: weight) }, activeIndex: activeIndex))
    }

    private static let arrangements = ContainerStyle.allCases.map(ContainerArrangement.styled) + [.split(.horizontal), .split(.vertical)]

    private static let trees = Gen.int(in: 0...999).array(of: 1...12)

    private func tree(_ codes: [Int], arrangements: [ContainerArrangement] = Self.arrangements) -> TilingNode<Int> {
        func joined(_ nodes: ArraySlice<TilingNode<Int>>, _ code: Int) -> TilingNode<Int> {
            let children = nodes.enumerated().map { index, node in TilingNode<Int>.Container.Child(node, weight: Double((code / 7 + index * 3) % 5)) }
            return .container(.init(arrangements[code % arrangements.count], children: children, activeIndex: code % 3))
        }
        let nodes = codes.enumerated().reduce(into: [TilingNode<Int>]()) { nodes, entry in
            nodes.append(leaf(entry.offset))
            let held = entry.element % 4
            nodes = held == 0 ? nodes : nodes.dropLast(held) + [joined(nodes.suffix(held), entry.element)]
        }
        return joined(nodes[...], codes[0])
    }

    private static let tiled = arrangements.filter { arrangement in [nil, .tiles].contains(arrangement.style?.kind) }
    private static let columnBounds = CGRect(x: 10, y: 20, width: 200, height: 320)

    private var column: TilingWorkspace<Int> { TilingWorkspace(root: tiles((leaf(1), 1), (leaf(2), 2), style: ContainerStyle(kind: .tiles, axis: .vertical))) }

    private func moved(_ old: [Int: CGRect]?, _ new: [Int: CGRect]?) -> [Int] {
        let (old, new) = (old ?? [:], new ?? [:])
        return Set(old.keys).union(new.keys).sorted().filter { id in
            let (before, after) = (old[id] ?? .null, new[id] ?? .null)
            return !before.insetBy(dx: -0.001, dy: -0.001).contains(after) || !after.insetBy(dx: -0.001, dy: -0.001).contains(before)
        }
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

    @Test func aSplitIsKeptInASavedTreeAndIsNoStyleToAskFor() throws {
        let tree = TilingNode.split(axis: .vertical, first: leaf(1), second: leaf(2))
        let saved = try JSONEncoder().encode(tree)
        #expect(String(decoding: saved, as: UTF8.self).contains(#""style":"v_split""#))
        expectNoDifference(try JSONDecoder().decode(TilingNode<Int>.self, from: saved), tree)
        expectNoDifference(["split", "h_split", "v_split"].map(ContainerStyle.init(rawValue:)), [nil, nil, nil])
    }

    // --- [AREAS]

    @Test func tilesCoverTheirAreaOnceAndLoseNoWindow() async {
        let bounds = CGRect(x: 100, y: 50, width: 1600, height: 900)
        await propertyCheck(
            input: Self.trees,
            perform: { codes in
                let frames = tree(codes, arrangements: Self.tiled).layout(in: bounds).frames
                let overlapping = frames.flatMap { first in
                    frames.filter { second in
                        let shared = first.value.intersection(second.value)
                        return first.key < second.key && shared.width * shared.height > 0.01
                    }.map { second in [first.key, second.key] }
                }
                expectNoDifference(frames.keys.sorted(), Array(codes.indices))
                expectNoDifference(overlapping, [])
                expectNoDifference(frames.filter { frame in !bounds.insetBy(dx: -0.001, dy: -0.001).contains(frame.value) }, [:])
                let covered = frames.values.reduce(CGFloat(0)) { total, frame in total + frame.width * frame.height }
                expectNoDifference(covered.rounded(), bounds.width * bounds.height)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func tilesShareWhatTheGapLeavesByTheirWeights() {
        expectNoDifference(rounded(column.root?.layout(in: Self.columnBounds, gap: 20).frames), [1: CGRect(x: 10, y: 20, width: 200, height: 100), 2: CGRect(x: 10, y: 140, width: 200, height: 200)])
    }

    // --- [DIVIDERS]

    @Test func aDividerLiesInTheMiddleOfTheGapAndNamesTheSideOfEachWindowItParts() throws {
        let divider = try #require(column.root?.layout(in: Self.columnBounds, gap: 20).divider(at: CGPoint(x: 50, y: 130)))
        expectNoDifference(divider.position, 130)
        expectNoDifference([1, 2, 3].map(divider.edge(for:)), [.down, .up, nil])
    }

    @Test func aDividerGivesTheFirstOfItsSidesTheShareItIsMovedTo() throws {
        let divider = try #require(column.root?.layout(in: Self.columnBounds, gap: 20).divider(at: CGPoint(x: 50, y: 130)))
        expectNoDifference(
            rounded(column.resizing(divider, to: 0.75).root?.layout(in: Self.columnBounds, gap: 20).frames),
            [1: CGRect(x: 10, y: 20, width: 200, height: 225), 2: CGRect(x: 10, y: 265, width: 200, height: 75)])
    }

    @Test func aDividerMovesOnlyTheWindowsItPartsAndRestoringItReturnsTheLayout() async {
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        await propertyCheck(
            input: Self.trees,
            perform: { codes in
                let workspace = TilingWorkspace(root: tree(codes, arrangements: Self.tiled))
                let layout = workspace.root?.layout(in: bounds)
                let frames = layout?.frames
                let dividers = codes.indices.flatMap { id in [Direction.right, .down].compactMap { edge in layout?.divider(for: id, touching: edge) } }
                dividers.forEach { divider in
                    let resized = workspace.resizing(divider, to: 0.3)
                    expectNoDifference(moved(frames, resized.root?.layout(in: bounds).frames).filter { id in divider.edge(for: id) == nil }, [])
                    expectNoDifference(moved(frames, resized.restoring(divider, from: workspace).root?.layout(in: bounds).frames), [])
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func draggingADividerStopsAtTheMinimumSizeOfEitherSide() throws {
        let workspace = TilingWorkspace(root: .split(axis: .horizontal, first: leaf(1), second: .split(axis: .horizontal, first: leaf(2), second: leaf(3))))
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 200)
        let origin = CGPoint(x: 400, y: 100)
        let divider = try #require(workspace.root?.layout(in: bounds, minimumSize: CGSize(width: 100, height: 100)).divider(at: origin))
        let width = { (x: Double) in rounded(workspace.resizing(divider, to: CGPoint(x: x, y: 100), from: origin).root?.layout(in: bounds).frames)?[1]?.width }
        expectNoDifference([0, 300, 800].map(width), [100, 300, 600])
    }

    // --- [NORMALIZATION]

    @Test func joiningNestedContainersIsDoneInOnePassAndMovesNoWindow() async {
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        await propertyCheck(
            input: Self.trees,
            perform: { codes in
                let node = tree(codes)
                let normalized = node.retaining()
                expectNoDifference(normalized?.retaining(), normalized)
                expectNoDifference(normalized?.activeWindow, node.activeWindow)
                expectNoDifference(rounded(normalized?.layout(in: bounds).frames), rounded(node.layout(in: bounds).frames))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func focusingAWindowMovesNoneOutsideAnAccordion() async {
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let arrangements = Self.arrangements.filter { arrangement in arrangement.style?.kind != .accordion }
        await propertyCheck(
            input: Self.trees,
            perform: { codes in
                let workspace = TilingWorkspace(root: tree(codes, arrangements: arrangements))
                let frames = workspace.root?.layout(in: bounds, gap: 10).frames
                codes.indices.forEach { id in expectNoDifference(workspace.focusing(id).root?.layout(in: bounds, gap: 10).frames, frames) }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func balancingWeighsEachChildByTheTilesItHoldsAlongTheAxis() {
        let vertical = tiles((leaf(2), 4), (leaf(3), 1), style: ContainerStyle(kind: .tiles, axis: .vertical))
        let workspace = TilingWorkspace(root: tiles((leaf(1), 1), (vertical, 4)))
        expectNoDifference(
            rounded(workspace.balancing().root?.layout(in: CGRect(x: 0, y: 0, width: 240, height: 300)).frames),
            [1: CGRect(x: 0, y: 0, width: 120, height: 300), 2: CGRect(x: 120, y: 0, width: 120, height: 150), 3: CGRect(x: 120, y: 150, width: 120, height: 150)])
    }

    @Test func removalWorkPerMemberStaysTheSameAsASkewedTreeGrows() {
        let operationsPerMember = { (count: Int) -> Int in
            let work = WorkCount()
            let leaves = (0..<count).map { value in TilingNode.stack(TileStack([CountedID(value: value, work: work)])) }
            let tree = leaves.dropFirst().enumerated().reduce(leaves[0]) { branch, entry in
                entry.offset.isMultiple(of: 2)
                    ? .container(.init(.styled(.accordion), children: [.init(branch, weight: 2), .init(entry.element, weight: 3)], activeIndex: 1))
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
            rounded(inserted.root?.layout(in: CGRect(x: 0, y: 0, width: 400, height: 300)).frames),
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
            rounded(edited.root?.layout(in: CGRect(x: 0, y: 0, width: 800, height: 100)).frames),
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
        expectNoDifference(stack.layout(in: bounds).frames, [1: bounds, 2: bounds])
    }

    @Test(arguments: [(0, 1), (1, 2), (4, 2), (-1, 3), (-4, 3)]) func cyclingAStackGoesRoundItsWindowsInTheirOrder(offset: Int, expected: Int) {
        let workspace = TilingWorkspace(root: .stack(TileStack([1, 2, 3], recent: [1, 3, 2])))
        expectNoDifference(workspace.cyclingStack(containing: 2, offset: offset).root?.activeWindow, expected)
    }

    @Test func closingTheWindowInFrontOfAStackShowsTheOneUsedBeforeIt() {
        let workspace = TilingWorkspace(root: .stack(TileStack([1, 2, 3]))).focusing(2).focusing(3).focusing(1)
        expectNoDifference([workspace, workspace.removing(1), workspace.removing(1).removing(3)].map(\.root?.activeWindow), [1, 3, 2])
    }

    @Test func aWindowDroppedOnAStackIsShownInItAndNoLongerFloats() {
        let apart = TilingWorkspace(root: .split(axis: .horizontal, first: leaf(1), second: leaf(2)))
        let stacked = TilingWorkspace(root: .stack(TileStack([1, 2], recent: [2, 1])))
        [apart, apart.togglingFloating(2), stacked.focusing(1).togglingFloating(2)].forEach { workspace in expectNoDifference(workspace.dropping(.centerStack, dragging: 2, onto: 1), stacked) }
    }

    @Test(
        arguments: [
            (.left, CGRect(x: 0, y: 0, width: 50, height: 200), CGRect(x: 50, y: 0, width: 50, height: 200)),
            (.right, CGRect(x: 50, y: 0, width: 50, height: 200), CGRect(x: 0, y: 0, width: 50, height: 200)),
            (.up, CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 0, y: 100, width: 100, height: 100)),
            (.down, CGRect(x: 0, y: 100, width: 100, height: 100), CGRect(x: 0, y: 0, width: 100, height: 100))
        ] as [(Direction, CGRect, CGRect)]) func anUnstackedWindowTakesTheHalfItIsSentTo(edge: Direction, frame: CGRect, rest: CGRect)
    {
        let workspace = TilingWorkspace(root: .stack(TileStack([1, 2]))).unstacking(2, toward: edge)
        expectNoDifference(rounded(workspace.root?.layout(in: CGRect(x: 0, y: 0, width: 100, height: 200)).frames), [1: rest, 2: frame])
    }

    @Test func decodingAWorkspaceRepairsInvalidWeightsActiveIndexAndRejectsEmptyContainers() throws {
        let sample = TilingWorkspace(root: tiles((leaf(1), 2), (leaf(2), 3), style: .accordion, activeIndex: 0))
        let encoded = String(decoding: try JSONEncoder().encode(sample), as: UTF8.self)
        let repaired = try JSONDecoder().decode(
            TilingWorkspace<Int>.self, from: Data(encoded.replacing("\"weight\":2", with: "\"weight\":-1").replacing("\"activeIndex\":0", with: "\"activeIndex\":7").utf8))
        expectNoDifference(repaired.root, tiles((leaf(1), 1), (leaf(2), 3), style: .accordion, activeIndex: 1))

        let emptyRoot = try JSONEncoder().encode(TilingWorkspace<Int>(root: .container(.init(.styled(.accordion), children: []))))
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(TilingWorkspace<Int>.self, from: emptyRoot) }
    }

    // --- [DROPS]

    @Test(arguments: [DropZone.centerSwap, .centerStack] + Direction.allCases.map(DropZone.split(edge:))) func aDropKeepsEveryWindowOnceAndFocusesTheDroppedOne(zone: DropZone) async {
        await propertyCheck(
            input: Self.trees, Gen.int(in: 0...143),
            perform: { codes, pick in
                let workspace = TilingWorkspace(root: tree(codes))
                let (id, target) = (pick % codes.count, pick / 12 % codes.count)
                let dropped = workspace.dropping(zone, dragging: id, onto: target)
                expectNoDifference(dropped.root?.windowIDs.sorted(), Array(codes.indices))
                expectNoDifference(dropped.root?.activeWindow, id == target ? workspace.root?.activeWindow : id)
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [FLOATING]

    @Test func floatingMarksToggleAndLeaveWithTheirWindow() {
        let workspace = TilingWorkspace(root: leaf(1), states: [1: .floating, 2: .floating, 3: .floating])
        expectNoDifference(workspace.tiled(), nil)
        expectNoDifference(workspace.togglingFloating(1).states, [2: .floating, 3: .floating])
        let removed = workspace.removing(3)
        expectNoDifference(removed.states, [1: .floating, 2: .floating])
        #expect(removed.contains(2) && !removed.contains(3))
    }
}
