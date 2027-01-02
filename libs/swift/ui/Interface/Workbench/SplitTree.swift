internal import Algorithms
public import CasePaths
public import CoreGraphics
public import Desktop
public import Foundation
public import OrderedCollections
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct SplitTree<PaneID: Hashable & Sendable>: Equatable, Sendable {
    public enum Branch: CaseIterable, Hashable, Codable, Sendable {
        case first
        case second
    }

    public struct Split: Equatable, Identifiable, Sendable {
        public let id: Tagged<Self, UUID>
        public let axis: LayoutAxis
        public let ratio: Double
        public let first: Node
        public let second: Node
        public let collapsedBranch: Branch?

        public init(axis: LayoutAxis, first: Node, second: Node, ratio: Double = 0.5, id: ID = ID(), collapsedBranch: Branch? = nil) {
            self.id = id
            self.axis = axis
            self.ratio = ratio.isFinite ? ratio[within: SplitTree.ratioLimits] : 0.5
            self.first = first
            self.second = second
            self.collapsedBranch = collapsedBranch.flatMap { branch in (branch == .first ? first : second).leaf == nil ? nil : branch }
        }

        public subscript(branch: Branch) -> Node { branch == .first ? first : second }

        fileprivate var visibleRatio: Double {
            switch collapsedBranch {
            case .first: 0
            case .second: 1
            case nil: ratio
            }
        }

        fileprivate func joining(_ first: Node, _ second: Node, collapse: Branch?, ratio: Double? = nil) -> Node {
            switch (first, second) {
            case (.empty, _): second
            case (_, .empty): first
            case (.leaf, .leaf), (.leaf, .split), (.split, .leaf), (.split, .split):
                .split(Self(axis: axis, first: first, second: second, ratio: ratio ?? self.ratio, id: id, collapsedBranch: collapse))
            }
        }

        fileprivate func joining(_ first: Node, _ second: Node, ratio: Double? = nil) -> Node { joining(first, second, collapse: collapsedBranch, ratio: ratio) }

        fileprivate func partition(_ bounds: CGRect) -> (slice: CGRect, remainder: CGRect) {
            let horizontal = axis == .horizontal
            return bounds.divided(atDistance: visibleRatio * bounds.size[keyPath: axis.length], from: horizontal ? .minXEdge : .minYEdge)
        }
    }

    @CasePathable @dynamicMemberLookup public indirect enum Node: Equatable, Sendable {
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

        fileprivate func ancestors(of pane: PaneID, visibleOnly: Bool = false) -> [(split: Split, branch: Branch)]? {
            switch self {
            case .empty: nil
            case .leaf(let id): id == pane ? [] : nil
            case .split(let split):
                Branch.allCases.firstNonNil { branch in
                    var ancestors = visibleOnly && split.collapsedBranch == branch ? nil : split[branch].ancestors(of: pane, visibleOnly: visibleOnly)
                    ancestors?.append((split, branch))
                    return ancestors
                }
            }
        }

        fileprivate func replacing(_ transform: (PaneID) -> Self, allowingCollapse canCollapse: (PaneID) -> Bool = { _ in true }) -> Self {
            fold(empty: .empty, leaf: transform) { split, first, second in
                let collapsed = split.collapsedBranch.flatMap { branch in (branch == .first ? first : second).leaf.map(canCollapse) == true ? branch : nil }
                return split.joining(first, second, collapse: collapsed)
            }
        }

        fileprivate func nodes(visibleOnly: Bool = false) -> some Sequence<Self> { nodes(tracking: (), visibleOnly: visibleOnly) { _, _ in ((), ()) }.lazy.map(\.0) }

        fileprivate func nodes<State>(tracking state: State, visibleOnly: Bool = false, descend: @escaping (Split, State) -> (State, State)) -> some Sequence<(Self, State)> {
            sequence(state: [(self, state)]) { pending -> (Self, State)? in
                switch pending.popLast() {
                case (.split(let split), let value)?:
                    let (first, second) = descend(split, value)
                    switch visibleOnly ? split.collapsedBranch : nil {
                    case .first: pending.append((split.second, second))
                    case .second: pending.append((split.first, first))
                    case nil:
                        pending.append((split.second, second))
                        pending.append((split.first, first))
                    }
                    return (.split(split), value)
                case let next: return next
                }
            }
        }
    }

    public static var ratioLimits: ClosedRange<Double> { Double.ulpOfOne...Double(1).nextDown }
    public static var unitBounds: CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }
    public static var empty: Self { Self() }

    public let root: Node
    public let zoomedPane: PaneID?

    public init() { self.init(admitted: .empty, zoomedPane: nil) }
    public init(pane: PaneID) { self.init(admitted: .leaf(pane), zoomedPane: nil) }

    public init?(root: Node, zoomedPane: PaneID? = nil) {
        let panes = root.nodes().compactMap(\.leaf)
        let splits = root.nodes().compactMap(\.split?.id)
        switch (Set(panes).count, Set(splits).count) {
        case (panes.count, splits.count): self.init(admitted: root.replacing(Node.leaf), zoomedPane: zoomedPane)
        default: return nil
        }
    }

    private init(admitted root: Node, zoomedPane: PaneID?) {
        self.root = root
        self.zoomedPane = zoomedPane.flatMap { pane in root.nodes().contains(.leaf(pane)) ? pane : nil }
    }

    // --- [TOPOLOGY]

    public var isEmpty: Bool { root == .empty }
    public var leaves: [PaneID] { leafIdentities(visibleOnly: false) }
    public var count: Int { root.nodes().count { node in node.leaf != nil } }

    var visiblePanes: [PaneID] { zoomedPane.map { [$0] } ?? leafIdentities(visibleOnly: true) }

    public func contains(_ pane: PaneID) -> Bool { root.nodes().contains(.leaf(pane)) }
    public func path(to pane: PaneID) -> [Branch]? { root.ancestors(of: pane)?.reversed().map(\.branch) }
    public func hasSameTopology(as other: Self) -> Bool { zoomedPane == other.zoomedPane && root.hasSameTopology(as: other.root) }

    private func leafIdentities(visibleOnly: Bool) -> [PaneID] { root.nodes(visibleOnly: visibleOnly).compactMap(\.leaf) }

    // --- [EDITS]

    public func inserting(_ newPane: PaneID, relativeTo target: PaneID, placement: Edge, ratio: Double = 0.5, splitID: Split.ID = Split.ID(), allows: (PaneID, Edge) -> Bool = { _, _ in true }) -> Self
    {
        switch root {
        case .empty: return Self(pane: newPane)
        case _ where root.nodes().contains(where: { $0.leaf == newPane || $0.split?.id == splitID }) || !contains(target) || !allows(target, placement): return self
        case .leaf, .split:
            let (first, second) = placement == .leading || placement == .top ? (newPane, target) : (target, newPane)
            let split = Split(axis: placement.isHorizontal ? .horizontal : .vertical, first: .leaf(first), second: .leaf(second), ratio: ratio, id: splitID)
            return Self(admitted: root.replacing { $0 == target ? .split(split) : .leaf($0) }, zoomedPane: nil)
        }
    }

    public func removing(_ pane: PaneID) -> Self { retaining { $0 != pane } }

    func retaining(_ predicate: (PaneID) -> Bool, allowingCollapse canCollapse: (PaneID) -> Bool = { _ in true }) -> Self {
        Self(admitted: root.replacing({ predicate($0) ? .leaf($0) : .empty }, allowingCollapse: canCollapse), zoomedPane: zoomedPane)
    }

    public func resizing(splitID: Split.ID, ratio: Double, collapsedBranch: Branch? = nil) -> Self {
        Self(
            admitted: root.fold(
                empty: .empty, leaf: Node.leaf,
                split: { split, first, second in
                    split.id == splitID ? split.joining(first, second, collapse: collapsedBranch, ratio: collapsedBranch == nil ? ratio : nil) : split.joining(first, second)
                }), zoomedPane: zoomedPane)
    }

    public func resizing(_ pane: PaneID, toward direction: MoveCommandDirection, by distance: CGFloat, in bounds: CGRect) -> Self {
        resizeOptions(for: pane, by: distance, in: bounds)[direction].map { resizing(splitID: $0.id, ratio: $0.ratio) } ?? self
    }

    func resizeOptions(for pane: PaneID, by distance: CGFloat, in bounds: CGRect) -> [MoveCommandDirection: (id: Split.ID, ratio: Double)] {
        let ancestors = zoomedPane == nil && distance.isFinite && !bounds.isEmpty ? root.ancestors(of: pane, visibleOnly: true) ?? [] : []
        let path = ancestors.reversed()
        let frames = path.lazy.reductions(bounds) { frame, step in
            let partition = step.split.partition(frame)
            return step.branch == .first ? partition.slice : partition.remainder
        }
        let dividers = zip(path, frames).compactMap { step, frame -> (MoveCommandDirection, (split: Split, ratio: Double))? in
            let split = step.split
            let extent = frame.size[keyPath: split.axis.length]
            return split.collapsedBranch == nil
                ? extent.positiveFinite.map { length in
                    let first = step.branch == .first
                    let direction: MoveCommandDirection = split.axis == .horizontal ? (first ? .right : .left) : (first ? .down : .up)
                    return (direction, (split, (split.ratio + (first ? distance : -distance) / length)[within: Self.ratioLimits]))
                } : nil
        }
        return Dictionary(dividers, uniquingKeysWith: { _, nearest in nearest }).compactMapValues { split, ratio in split.ratio == ratio ? nil : (split.id, ratio) }
    }

    public func swapping(_ firstPane: PaneID, with secondPane: PaneID) -> Self {
        firstPane != secondPane && contains(firstPane) && contains(secondPane)
            ? Self(admitted: root.replacing { pane in .leaf(pane == firstPane ? secondPane : pane == secondPane ? firstPane : pane) }, zoomedPane: zoomedPane) : self
    }

    public func equalized(_ splitID: Split.ID? = nil) -> Self {
        let equalized = root.fold(
            empty: (node: Node.empty, weight: CGSize.zero), leaf: { pane in (.leaf(pane), CGSize(width: 1, height: 1)) },
            split: { split, first, second in
                let axis = split.axis.length
                let crossAxis = split.axis.opposite.length
                let firstLength = first.weight[keyPath: axis]
                let length = firstLength + second.weight[keyPath: axis]
                let breadth = max(first.weight[keyPath: crossAxis], second.weight[keyPath: crossAxis])
                let weight = split.axis == .horizontal ? CGSize(width: length, height: breadth) : CGSize(width: breadth, height: length)
                let isAsked = splitID == nil || split.id == splitID
                let share = splitID == nil ? Double(firstLength / length) : 0.5
                return (split.joining(first.node, second.node, ratio: isAsked ? share : nil), weight)
            })
        return Self(admitted: equalized.node, zoomedPane: zoomedPane)
    }

    func insertion(beside target: PaneID?, allows: (PaneID, Edge) -> Bool) -> (PaneID, Edge)? {
        let anchors = ((target.flatMap { contains($0) ? [$0] : nil } ?? []) + leaves).uniqued()
        let placements: [Edge] = [.trailing, .leading, .top, .bottom]
        return product(anchors, placements).first { anchor, placement in allows(anchor, placement) }
    }

    func revealing(_ pane: PaneID, beside target: PaneID? = nil, ratio: Double = 0.5, allows: (PaneID, Edge) -> Bool = { _, _ in true }) -> Self {
        switch root {
        case .empty: Self(pane: pane)
        case _ where root.nodes(visibleOnly: true).contains(.leaf(pane)): zoomedPane == nil || zoomedPane == pane ? self : settingZoom(nil)
        case _ where contains(pane): Self(admitted: root.replacing(Node.leaf, allowingCollapse: { $0 != pane }), zoomedPane: zoomedPane == pane ? pane : nil)
        case .leaf, .split: insertion(beside: target, allows: allows).map { anchor, placement in inserting(pane, relativeTo: anchor, placement: placement, ratio: ratio) } ?? self
        }
    }

    public func settingZoom(_ pane: PaneID?) -> Self { Self(admitted: root, zoomedPane: pane) }

    // --- [GEOMETRY]

    public func normalizedFrames(in bounds: CGRect = unitBounds) -> OrderedDictionary<PaneID, CGRect> {
        let frames = root.nodes(tracking: bounds) { split, bounds in split.partition(bounds) }
        return zoomedPane.map { [$0: bounds] } ?? OrderedDictionary(uniqueKeysWithValues: frames.lazy.compactMap { node, rect in node.leaf.map { ($0, rect) } })
    }

    public func neighbor(of pane: PaneID, direction: MoveCommandDirection) -> PaneID? { Self.neighbor(of: pane, direction: direction, in: normalizedFrames()) }
    public func orderedNeighbor(of pane: PaneID?, direction: NavigationDirection) -> PaneID? { FocusTrap.nextTarget(in: visiblePanes, current: pane, backward: direction == .back) }

    static func neighbor(of pane: PaneID, direction: MoveCommandDirection, in frames: OrderedDictionary<PaneID, CGRect>) -> PaneID? {
        switch (Direction(direction), frames[pane]) {
        case (let heading?, let source?) where !source.isEmpty:
            let origin = source.facing(heading)
            return frames.lazy.filter { id, frame in id != pane && !frame.isEmpty }.compactMap { id, frame -> (id: PaneID, score: (Int, CGFloat, CGFloat))? in
                let candidate = frame.facing(heading)
                let gap = candidate.minX - origin.maxX
                let epsilon = max(abs(source.maxX), abs(source.maxY), abs(frame.maxX), abs(frame.maxY)).ulp
                let overlaps = min(candidate.maxY, origin.maxY) > max(candidate.minY, origin.minY)
                return gap >= -epsilon ? (id, (overlaps ? 0 : 1, gap <= epsilon ? 0 : gap, abs(candidate.midY - origin.midY))) : nil
            }.min { lhs, rhs in lhs.score < rhs.score }?.id
        case (_, _): return nil
        }
    }
}

extension SplitTree.Split: Codable where PaneID: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(
            axis: fields.decode(LayoutAxis.self, forKey: .axis), first: fields.decode(SplitTree.Node.self, forKey: .first), second: fields.decode(SplitTree.Node.self, forKey: .second),
            ratio: fields.decode(Double.self, forKey: .ratio), id: fields.decode(ID.self, forKey: .id), collapsedBranch: fields.decodeIfPresent(SplitTree.Branch.self, forKey: .collapsedBranch))
    }
}

extension SplitTree.Node: Codable where PaneID: Codable {}

extension SplitTree: Codable where PaneID: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let root = try fields.decode(Node.self, forKey: .root)
        let zoomed = try fields.decodeIfPresent(PaneID.self, forKey: .zoomedPane)
        self =
            switch Self(root: root, zoomedPane: zoomed) {
            case let admitted?: admitted
            case nil: throw DecodingError.dataCorruptedError(forKey: .root, in: fields, debugDescription: "Split tree contains repeated pane or divider identities.")
            }
    }
}

public struct WorkbenchLayout<Pane: Hashable & Sendable>: Equatable, Sendable {
    public let tree: SplitTree<Pane>
    public let activePane: Pane?

    public init(_ tree: SplitTree<Pane> = .empty, activePane: Pane? = nil) { self.init(tree, preferring: activePane, fallback: 0) }

    private init(_ tree: SplitTree<Pane>, preferring pane: Pane?, then current: Pane? = nil, fallback: @autoclosure () -> Int) {
        self.tree = tree
        let visible = tree.visiblePanes
        activePane = [pane, current].compacted().first(where: visible.contains) ?? (visible.isEmpty ? nil : visible[min(fallback(), visible.count - 1)])
    }

    func replacingTree(_ updated: SplitTree<Pane>, activating pane: Pane? = nil) -> Self {
        Self(updated, preferring: pane, then: activePane, fallback: activePane.flatMap { tree.visiblePanes.firstIndex(of: $0) } ?? 0)
    }
}

extension WorkbenchLayout: Codable where Pane: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(fields.decode(SplitTree<Pane>.self, forKey: .tree), activePane: fields.decodeIfPresent(Pane.self, forKey: .activePane))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Direction {
    fileprivate init?(_ direction: MoveCommandDirection) {
        switch direction {
        case .left: self = .left
        case .right: self = .right
        case .up: self = .up
        case .down: self = .down
        @unknown default: return nil
        }
    }
}
