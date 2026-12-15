internal import Algorithms
public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SplitPlacement: Hashable, Codable, CaseIterable, Sendable {
    case leading
    case trailing
    case top
    case bottom

    public var axis: LayoutAxis {
        switch self {
        case .leading, .trailing: .horizontal
        case .top, .bottom: .vertical
        }
    }

    fileprivate var placesTargetFirst: Bool {
        switch self {
        case .trailing, .bottom: true
        case .leading, .top: false
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SplitTree<PaneID: Hashable & Sendable>: Equatable, Sendable {
    // --- [TOPOLOGY]

    public enum Branch: Hashable, Codable, Sendable {
        case first
        case second
    }

    public struct Split: Equatable, Sendable {
        public let id: UUID
        public let axis: LayoutAxis
        public let ratio: Double
        public let first: Node
        public let second: Node
        public let collapsedBranch: Branch?

        public init(axis: LayoutAxis, first: Node, second: Node, ratio: Double = 0.5, id: UUID = UUID(), collapsedBranch: Branch? = nil) {
            self.id = id
            self.axis = axis
            self.ratio = ratio.isFinite ? min(max(ratio, SplitTree.ratioLimits.lowerBound), SplitTree.ratioLimits.upperBound) : 0.5
            self.first = first
            self.second = second
            self.collapsedBranch = collapsedBranch.flatMap { branch in
                switch branch == .first ? first : second {
                case .leaf: branch
                case .empty, .split: nil
                }
            }
        }

        fileprivate var visibleRatio: Double {
            switch collapsedBranch {
            case .first: 0
            case .second: 1
            case nil: ratio
            }
        }

        fileprivate func joining(_ first: Node, _ second: Node, collapse: Branch?) -> Node {
            switch (first, second) {
            case (.empty, _): second
            case (_, .empty): first
            default: .split(Self(axis: axis, first: first, second: second, ratio: ratio, id: id, collapsedBranch: collapse))
            }
        }

        fileprivate func joining(_ first: Node, _ second: Node) -> Node { joining(first, second, collapse: collapsedBranch) }

        fileprivate func partition(_ bounds: CGRect) -> (slice: CGRect, remainder: CGRect) {
            let horizontal = axis == .horizontal
            return bounds.divided(atDistance: visibleRatio * bounds.size[keyPath: axis.lanes.length], from: horizontal ? .minXEdge : .minYEdge)
        }
    }

    public indirect enum Node: Equatable, Sendable {
        case empty
        case leaf(PaneID)
        case split(Split)

        fileprivate func hasSameTopology(as other: Self) -> Bool {
            switch (self, other) {
            case (.empty, .empty): true
            case (.leaf(let lhs), .leaf(let rhs)): lhs == rhs
            case (.split(let lhs), .split(let rhs)): lhs.id == rhs.id && lhs.axis == rhs.axis && lhs.first.hasSameTopology(as: rhs.first) && lhs.second.hasSameTopology(as: rhs.second)
            case (.empty, .leaf), (.empty, .split), (.leaf, .empty), (.leaf, .split), (.split, .empty), (.split, .leaf): false
            }
        }

        fileprivate func fold<Value>(empty: Value, leaf: (PaneID) -> Value, split: (Split, Value, Value) -> Value) -> Value {
            switch self {
            case .empty: empty
            case .leaf(let id): leaf(id)
            case .split(let node): split(node, node.first.fold(empty: empty, leaf: leaf, split: split), node.second.fold(empty: empty, leaf: leaf, split: split))
            }
        }

        fileprivate func path(to pane: PaneID) -> [Branch]? {
            switch self {
            case .empty: nil
            case .leaf(let id): id == pane ? [] : nil
            case .split(let split): split.first.path(to: pane).map { [.first] + $0 } ?? split.second.path(to: pane).map { [.second] + $0 }
            }
        }

        fileprivate func nodes(visibleOnly: Bool = false) -> some Sequence<Self> {
            sequence(state: [self]) { pending in
                switch pending.popLast() {
                case .split(let split):
                    switch visibleOnly ? split.collapsedBranch : nil {
                    case .first: pending.append(split.second)
                    case .second: pending.append(split.first)
                    case nil:
                        pending.append(split.second)
                        pending.append(split.first)
                    }
                    return .split(split)
                case .empty: return .empty
                case .leaf(let pane): return .leaf(pane)
                case nil: return nil
                }
            }
        }
    }

    public static var ratioLimits: ClosedRange<Double> { Double.ulpOfOne...Double(1).nextDown }
    public static var unitBounds: CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }

    public let root: Node
    public let zoomedPane: PaneID?

    public static var empty: Self { Self() }

    public init() { self.init(admitted: .empty, zoomedPane: nil) }

    public init?(root: Node, zoomedPane: PaneID? = nil) {
        let nodes = Array(root.nodes())
        let leafIDs = nodes.compactMap { node -> PaneID? in
            switch node {
            case .leaf(let pane): pane
            case .empty, .split: nil
            }
        }
        let splitIDs = nodes.compactMap { node -> UUID? in
            switch node {
            case .split(let split): split.id
            case .empty, .leaf: nil
            }
        }
        switch (leafIDs.count == Set(leafIDs).count, splitIDs.count == Set(splitIDs).count) {
        case (true, true): self.init(admitted: root.fold(empty: .empty, leaf: Node.leaf, split: { split, first, second in split.joining(first, second) }), zoomedPane: zoomedPane)
        case (false, _), (_, false): return nil
        }
    }

    private init(admitted root: Node, zoomedPane: PaneID?) {
        self.root = root
        self.zoomedPane = zoomedPane.flatMap { pane in root.nodes().contains(.leaf(pane)) ? pane : nil }
    }

    public init(pane: PaneID) { self.init(admitted: .leaf(pane), zoomedPane: nil) }

    public var isEmpty: Bool { root == .empty }

    public var leaves: [PaneID] { leafIdentities(visibleOnly: false) }

    public var count: Int {
        root.nodes().count { node in
            switch node {
            case .leaf: true
            case .empty, .split: false
            }
        }
    }

    public func contains(_ pane: PaneID) -> Bool { root.nodes().contains(.leaf(pane)) }

    public func path(to pane: PaneID) -> [Branch]? { root.path(to: pane) }

    func enclosingSplitID(of pane: PaneID) -> UUID? {
        root.nodes().firstNonNil { node in
            switch node {
            case .split(let split) where split.first == .leaf(pane) || split.second == .leaf(pane): split.id
            default: nil
            }
        }
    }

    public func hasSameTopology(as other: Self) -> Bool { zoomedPane == other.zoomedPane && root.hasSameTopology(as: other.root) }

    // --- [EDITS]

    public func inserting(
        _ newPane: PaneID, relativeTo target: PaneID, placement: SplitPlacement, ratio: Double = 0.5, splitID: UUID = UUID(), allows: (PaneID, SplitPlacement) -> Bool = { _, _ in true }
    ) -> Self {
        let availableSplitID = !root.nodes().contains { node in
            switch node {
            case .split(let split): split.id == splitID
            case .leaf, .empty: false
            }
        }
        return switch (root, contains(newPane), availableSplitID && contains(target) && allows(target, placement)) {
        case (.empty, _, _): Self(pane: newPane)
        case (_, true, _), (_, _, false): self
        case (_, false, true):
            Self(
                admitted: root.fold(
                    empty: .empty,
                    leaf: { pane in
                        let pair: (Node, Node) = placement.placesTargetFirst ? (.leaf(pane), .leaf(newPane)) : (.leaf(newPane), .leaf(pane))
                        return pane == target ? .split(Split(axis: placement.axis, first: pair.0, second: pair.1, ratio: ratio, id: splitID)) : .leaf(pane)
                    }, split: { split, first, second in split.joining(first, second) }), zoomedPane: nil)
        }
    }

    public func removing(_ pane: PaneID) -> Self { retaining { $0 != pane } }

    func retaining(_ predicate: (PaneID) -> Bool) -> Self {
        Self(admitted: root.fold(empty: .empty, leaf: { predicate($0) ? .leaf($0) : .empty }, split: { split, first, second in split.joining(first, second) }), zoomedPane: zoomedPane)
    }

    public func resizing(splitID: UUID, ratio: Double, collapsedBranch: Branch? = nil) -> Self {
        Self(
            admitted: root.fold(
                empty: .empty, leaf: Node.leaf,
                split: { split, first, second in
                    let ratio = collapsedBranch == nil ? ratio : split.ratio
                    return split.id == splitID
                        ? .split(Split(axis: split.axis, first: first, second: second, ratio: ratio, id: splitID, collapsedBranch: collapsedBranch)) : split.joining(first, second)
                }), zoomedPane: zoomedPane)
    }

    func admittingCollapse(where canCollapse: (PaneID) -> Bool) -> Self {
        Self(
            admitted: root.fold(
                empty: .empty, leaf: Node.leaf,
                split: { split, first, second in
                    let collapsed = split.collapsedBranch.flatMap { branch in
                        switch branch == .first ? first : second {
                        case .leaf(let pane) where canCollapse(pane): branch
                        default: nil
                        }
                    }
                    return split.joining(first, second, collapse: collapsed)
                }), zoomedPane: zoomedPane)
    }

    public func swapping(_ firstPane: PaneID, with secondPane: PaneID) -> Self {
        let swapped = root.fold(
            empty: Node.empty, leaf: { pane in .leaf(pane == firstPane ? secondPane : pane == secondPane ? firstPane : pane) }, split: { split, first, second in split.joining(first, second) })
        return firstPane != secondPane && contains(firstPane) && contains(secondPane) ? Self(admitted: swapped, zoomedPane: zoomedPane) : self
    }

    public func equalized() -> Self {
        let equalized = root.fold(
            empty: (Node.empty, CGSize.zero), leaf: { pane in (Node.leaf(pane), CGSize(width: 1, height: 1)) },
            split: { split, first, second in
                let width = split.axis == .horizontal ? first.1.width + second.1.width : max(first.1.width, second.1.width)
                let height = split.axis == .vertical ? first.1.height + second.1.height : max(first.1.height, second.1.height)
                let weight = CGSize(width: width, height: height)
                let axis = split.axis.lanes.length
                let ratio = first.1[keyPath: axis] / max(1, weight[keyPath: axis])
                return (.split(Split(axis: split.axis, first: first.0, second: second.0, ratio: ratio, id: split.id)), weight)
            })
        return Self(admitted: equalized.0, zoomedPane: zoomedPane)
    }

    func insertion(beside target: PaneID?, allows: (PaneID, SplitPlacement) -> Bool) -> (PaneID, SplitPlacement)? {
        let anchors = ((target.flatMap { contains($0) ? [$0] : nil } ?? []) + leaves).uniqued()
        let placements = [SplitPlacement.trailing] + SplitPlacement.allCases.filter { $0 != .trailing }
        return product(anchors, placements).first { anchor, placement in allows(anchor, placement) }
    }

    func revealing(_ pane: PaneID, beside target: PaneID? = nil, allows: (PaneID, SplitPlacement) -> Bool = { _, _ in true }) -> Self {
        let visible = root.fold(
            empty: (Node.empty, false), leaf: { leaf in (.leaf(leaf), leaf == pane) },
            split: { split, first, second in
                let contains = first.1 || second.1
                let collapsed = (first.1 && split.collapsedBranch == .first) || (second.1 && split.collapsedBranch == .second)
                let updated = Split(axis: split.axis, first: first.0, second: second.0, ratio: split.ratio, id: split.id, collapsedBranch: collapsed ? nil : split.collapsedBranch)
                return (.split(updated), contains)
            })
        return switch (visible.1, isEmpty) {
        case (true, _): Self(admitted: visible.0, zoomedPane: zoomedPane == pane ? pane : nil)
        case (false, true): Self(pane: pane)
        case (false, false): insertion(beside: target, allows: allows).map { anchor, placement in inserting(pane, relativeTo: anchor, placement: placement) } ?? self
        }
    }

    public func settingZoom(_ pane: PaneID?) -> Self { Self(admitted: root, zoomedPane: pane) }

    // --- [GEOMETRY]

    public func normalizedFrames(in bounds: CGRect = unitBounds) -> OrderedDictionary<PaneID, CGRect> {
        zoomedPane.map { [$0: bounds] } ?? OrderedDictionary(uniqueKeysWithValues: Self.frameEntries(node: root, bounds: bounds))
    }

    var visiblePanes: [PaneID] { zoomedPane.map { [$0] } ?? leafIdentities(visibleOnly: true) }

    private func leafIdentities(visibleOnly: Bool) -> [PaneID] {
        root.nodes(visibleOnly: visibleOnly).compactMap { node in
            switch node {
            case .leaf(let pane): pane
            case .empty, .split: nil
            }
        }
    }

    public func orderedNeighbor(of pane: PaneID?, direction: NavigationDirection) -> PaneID? { FocusTrap.nextTarget(in: visiblePanes, current: pane, backward: direction == .back) }

    public func resizing(_ pane: PaneID, toward direction: MoveCommandDirection, by distance: CGFloat, in bounds: CGRect) -> Self {
        let edge: (axis: LayoutAxis, branch: Branch)? =
            switch direction {
            case .left: (.horizontal, .second)
            case .right: (.horizontal, .first)
            case .up: (.vertical, .second)
            case .down: (.vertical, .first)
            @unknown default: nil
            }
        switch (zoomedPane, distance.isFinite && !bounds.isEmpty, edge, path(to: pane)) {
        case (nil, true, let edge?, let path?):
            func divider(in node: Node, path: ArraySlice<Branch>, bounds: CGRect) -> (Split, CGFloat)? {
                switch (node, path.first) {
                case (.split(let split), let branch?) where split.collapsedBranch != branch:
                    let partition = split.partition(bounds)
                    let candidate = branch == edge.branch && split.axis == edge.axis && split.collapsedBranch == nil
                    let child = branch == .first ? (split.first, partition.slice) : (split.second, partition.remainder)
                    return divider(in: child.0, path: path.dropFirst(), bounds: child.1) ?? (candidate ? (split, bounds.size[keyPath: edge.axis.lanes.length]) : nil)
                default: return nil
                }
            }
            return divider(in: root, path: path[...], bounds: bounds).flatMap { split, extent in
                extent > 0 && extent.isFinite ? resizing(splitID: split.id, ratio: split.ratio + (edge.branch == .first ? distance : -distance) / extent) : nil
            } ?? self
        default: return self
        }
    }

    public func neighbor(of pane: PaneID, direction: MoveCommandDirection) -> PaneID? { Self.neighbor(of: pane, direction: direction, in: normalizedFrames()) }

    static func neighbor(of pane: PaneID, direction: MoveCommandDirection, in frames: OrderedDictionary<PaneID, CGRect>) -> PaneID? {
        frames[pane].flatMap { origin in origin.isEmpty ? nil : origin }.flatMap { origin in
            let axes: (lower: KeyPath<CGRect, CGFloat>, upper: KeyPath<CGRect, CGFloat>, midpoint: KeyPath<CGRect, CGFloat>)? =
                switch direction {
                case .left, .right: (\.minY, \.maxY, \.midY)
                case .up, .down: (\.minX, \.maxX, \.midX)
                @unknown default: nil
                }
            return axes.flatMap { axes in
                frames.lazy.filter { id, frame in id != pane && !frame.isEmpty }.compactMap { candidateID, candidate -> (id: PaneID, score: (Int, CGFloat, CGFloat))? in
                    let gap =
                        switch direction {
                        case .left: origin.minX - candidate.maxX
                        case .right: candidate.minX - origin.maxX
                        case .up: origin.minY - candidate.maxY
                        case .down: candidate.minY - origin.maxY
                        @unknown default: -CGFloat.infinity
                        }
                    let epsilon = max(abs(origin.maxX), abs(origin.maxY), abs(candidate.maxX), abs(candidate.maxY)).ulp
                    let intersects = min(candidate[keyPath: axes.upper], origin[keyPath: axes.upper]) > max(candidate[keyPath: axes.lower], origin[keyPath: axes.lower])
                    let offset = abs(candidate[keyPath: axes.midpoint] - origin[keyPath: axes.midpoint])
                    return gap >= -epsilon ? (candidateID, (intersects ? 0 : 1, gap <= epsilon ? 0 : gap, offset)) : nil
                }.min { lhs, rhs in lhs.score < rhs.score }?.id
            }
        }
    }

    private static func frameEntries(node: Node, bounds: CGRect) -> some Sequence<(PaneID, CGRect)> {
        sequence(state: [(node, bounds)]) { pending -> (Node, CGRect)? in
            switch pending.popLast() {
            case let entry?:
                switch entry.0 {
                case .split(let split):
                    let (first, second) = split.partition(entry.1)
                    pending.append((split.second, second))
                    pending.append((split.first, first))
                    return entry
                case .empty, .leaf: return entry
                }
            case nil: return nil
            }
        }.lazy.compactMap { node, rect in
            switch node {
            case .leaf(let pane): (pane, rect)
            case .empty, .split: nil
            }
        }
    }
}

extension SplitTree.Split: Codable where PaneID: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
        case axis
        case ratio
        case first
        case second
        case collapsedBranch
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(
                axis: fields.decode(LayoutAxis.self, forKey: .axis), first: fields.decode(SplitTree.Node.self, forKey: .first), second: fields.decode(SplitTree.Node.self, forKey: .second),
                ratio: fields.decode(Double.self, forKey: .ratio), id: fields.decode(UUID.self, forKey: .id), collapsedBranch: fields.decodeIfPresent(SplitTree.Branch.self, forKey: .collapsedBranch))
        }
    }
}

extension SplitTree.Node: Codable where PaneID: Codable {}

extension SplitTree: Codable where PaneID: Codable {
    private enum CodingKeys: String, CodingKey {
        case root
        case zoomedPane
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let root = try fields.decode(Node.self, forKey: .root)
            let zoomed = try fields.decodeIfPresent(PaneID.self, forKey: .zoomedPane)
            return switch Self(root: root, zoomedPane: zoomed) {
            case let admitted?: admitted
            case nil: throw DecodingError.dataCorruptedError(forKey: .root, in: fields, debugDescription: "Split tree contains repeated pane or divider identities.")
            }
        }
    }
}

public struct WorkbenchWindowState<Pane: Hashable & Sendable>: Equatable, Sendable {
    public let tree: SplitTree<Pane>
    public let activePane: Pane?

    public init(_ tree: SplitTree<Pane> = .empty, activePane: Pane? = nil) {
        self.tree = tree
        let visible = tree.visiblePanes
        self.activePane = activePane.flatMap { visible.contains($0) ? $0 : nil } ?? visible.first
    }

    func replacingTree(_ updated: SplitTree<Pane>, activating pane: Pane? = nil) -> Self {
        let visible = updated.visiblePanes
        let priorPosition = activePane.flatMap { tree.visiblePanes.firstIndex(of: $0) } ?? 0
        let fallback = visible.isEmpty ? nil : visible[min(priorPosition, visible.count - 1)]
        let preferred = [pane, activePane, fallback].compactMap(\.self).first(where: visible.contains)
        return Self(updated, activePane: preferred)
    }
}

extension WorkbenchWindowState: Codable where Pane: Codable {
    private enum CodingKeys: String, CodingKey {
        case tree
        case activePane
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(fields.decode(SplitTree<Pane>.self, forKey: .tree), activePane: fields.decodeIfPresent(Pane.self, forKey: .activePane))
        }
    }
}

struct SplitTreeHistory<PaneID: Hashable & Sendable>: Equatable, Sendable {
    let current: SplitTree<PaneID>
    let undoStack: [SplitTree<PaneID>]
    let redoStack: [SplitTree<PaneID>]
    let maxDepth: Int

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    init(initial: SplitTree<PaneID> = .empty, maxDepth: Int = 64, undoStack: [SplitTree<PaneID>] = [], redoStack: [SplitTree<PaneID>] = []) {
        current = initial
        self.maxDepth = max(1, maxDepth)
        self.undoStack = undoStack
        self.redoStack = redoStack
    }

    func committing(_ next: SplitTree<PaneID>) -> Self { next == current ? self : Self(initial: next, maxDepth: maxDepth, undoStack: Array((undoStack + [current]).suffix(maxDepth))) }

    func undoing() -> Self? { undoStack.last.map { Self(initial: $0, maxDepth: maxDepth, undoStack: Array(undoStack.dropLast()), redoStack: redoStack + [current]) } }

    func redoing() -> Self? { redoStack.last.map { Self(initial: $0, maxDepth: maxDepth, undoStack: undoStack + [current], redoStack: Array(redoStack.dropLast())) } }

    func admitting(_ transform: (SplitTree<PaneID>) -> SplitTree<PaneID>) -> Self {
        let admitted = transform(current)
        func admittingStack(_ stack: [SplitTree<PaneID>]) -> [SplitTree<PaneID>] {
            let revisions = chain(stack.map(transform), CollectionOfOne(admitted))
            return revisions.adjacentPairs().compactMap { previous, next in previous == next ? nil : previous }
        }
        return Self(initial: admitted, maxDepth: maxDepth, undoStack: admittingStack(undoStack), redoStack: admittingStack(redoStack))
    }
}
