public import CoreGraphics
public import Foundation
public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayoutAxis: String, Hashable, Codable, Sendable {
    case horizontal
    case vertical
}

public enum SplitPlacement: Hashable, Codable, Sendable {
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

    public var placesTargetFirst: Bool {
        switch self {
            case .trailing, .bottom: true
            case .leading, .top: false
        }
    }
}

public enum SplitDirection: Hashable, Sendable {
    case left
    case right
    case up
    case down
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SplitTree<PaneID: Hashable & Sendable>: Equatable, Sendable {
    public enum Branch: Hashable, Codable, Sendable {
        case first
        case second
    }

    public struct Split: Equatable, Sendable {
        public let id: UUID
        public var axis: LayoutAxis
        public var ratio: Double
        public var first: Node
        public var second: Node

        public init(
            axis: LayoutAxis,
            first: Node,
            second: Node,
            ratio: Double = 0.5,
            id: UUID = UUID(),
        ) {
            self.id = id
            self.axis = axis
            self.ratio = SplitTree.clampRatio(ratio)
            self.first = first
            self.second = second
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
                case (.split(let lhs), .split(let rhs)):
                    lhs.id == rhs.id && lhs.axis == rhs.axis
                        && lhs.first.hasSameTopology(as: rhs.first)
                        && lhs.second.hasSameTopology(as: rhs.second)
                case (.empty, .leaf), (.empty, .split), (.leaf, .empty), (.leaf, .split), (.split, .empty), (.split, .leaf): false
            }
        }
    }

    public static var minimumRatio: Double { 0.1 }
    public static var maximumRatio: Double { 0.9 }
    public static var unitBounds: CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }
    private static var geometryEpsilon: Double { 0.0001 }

    public let root: Node
    public let zoomedPane: PaneID?

    public static var empty: Self {
        Self(root: .empty)
    }

    public init(root: Node = .empty, zoomedPane: PaneID? = nil) {
        self.root = root
        self.zoomedPane = zoomedPane.flatMap { pane in
            Self.nodeContains(root, pane: pane) ? pane : nil
        }
    }

    public init(pane: PaneID) {
        self.root = .leaf(pane)
        self.zoomedPane = nil
    }

    public var isEmpty: Bool {
        root == .empty
    }

    public var leaves: [PaneID] {
        Self.collectLeaves(from: root)
    }

    public var count: Int {
        leaves.count
    }

    public func contains(_ pane: PaneID) -> Bool {
        Self.nodeContains(root, pane: pane)
    }

    public func path(to pane: PaneID) -> [Branch]? {
        Self.findPath(to: pane, in: root)
    }

    public func hasSameTopology(as other: Self) -> Bool {
        zoomedPane == other.zoomedPane && root.hasSameTopology(as: other.root)
    }

    public static func clampRatio(_ value: Double) -> Double {
        min(max(value, minimumRatio), maximumRatio)
    }

    public func inserting(
        _ newPane: PaneID,
        relativeTo target: PaneID,
        placement: SplitPlacement,
        ratio: Double = 0.5,
    ) -> Self {
        guard !contains(newPane) else { return self }
        if case .empty = root {
            return Self(root: .leaf(newPane), zoomedPane: nil)
        }
        guard contains(target) else { return self }
        let nextRoot = Self.insert(newPane, relativeTo: target, placement: placement, ratio: ratio, into: root)
        return Self(root: nextRoot, zoomedPane: nil)
    }

    public func removing(_ pane: PaneID) -> Self {
        let nextRoot = Self.remove(pane, from: root)
        let nextZoom = zoomedPane == pane ? nil : zoomedPane
        return Self(root: nextRoot, zoomedPane: nextZoom)
    }

    public func resizing(splitID: UUID, ratio: Double) -> Self {
        Self(root: Self.resize(splitID: splitID, ratio: Self.clampRatio(ratio), in: root), zoomedPane: zoomedPane)
    }

    public func swapping(_ firstPane: PaneID, with secondPane: PaneID) -> Self {
        guard firstPane != secondPane, contains(firstPane), contains(secondPane) else { return self }
        return Self(root: Self.swap(firstPane, secondPane, in: root), zoomedPane: zoomedPane)
    }

    public func equalized() -> Self {
        Self(root: Self.equalize(root).node, zoomedPane: zoomedPane)
    }

    public func settingZoom(_ pane: PaneID?) -> Self {
        guard let pane, contains(pane) else {
            return Self(root: root, zoomedPane: nil)
        }
        return Self(root: root, zoomedPane: pane)
    }

    public func normalizedFrames(in bounds: CGRect = unitBounds) -> OrderedDictionary<PaneID, CGRect> {
        if let zoomedPane, contains(zoomedPane) {
            return [zoomedPane: bounds]
        }
        return OrderedDictionary(uniqueKeysWithValues: Self.frameEntries(node: root, bounds: bounds))
    }

    public func neighbor(of pane: PaneID, direction: SplitDirection) -> PaneID? {
        let frames = normalizedFrames()
        guard let origin = frames[pane] else { return nil }
        let (lower, upper, midpoint): (KeyPath<CGRect, CGFloat>, KeyPath<CGRect, CGFloat>, KeyPath<CGRect, CGFloat>) =
            switch direction {
                case .left, .right: (\.minY, \.maxY, \.midY)
                case .up, .down: (\.minX, \.maxX, \.midX)
            }
        let scored: [(id: PaneID, hasOverlap: Bool, primaryGap: Double, secondaryOffset: Double)] = frames.compactMap { candidateID, candidate in
            guard candidateID != pane else { return nil }
            let primaryGap =
                switch direction {
                    case .left: origin.minX - candidate.maxX
                    case .right: candidate.minX - origin.maxX
                    case .up: origin.minY - candidate.maxY
                    case .down: candidate.minY - origin.maxY
                }
            guard primaryGap >= -Self.geometryEpsilon else { return nil }
            let hasOverlap = min(candidate[keyPath: upper], origin[keyPath: upper]) > max(candidate[keyPath: lower], origin[keyPath: lower])
            let secondaryOffset = abs(candidate[keyPath: midpoint] - origin[keyPath: midpoint])
            return (candidateID, hasOverlap, primaryGap <= Self.geometryEpsilon ? 0 : primaryGap, secondaryOffset)
        }
        return scored.min { lhs, rhs in
            (lhs.hasOverlap ? 0 : 1, lhs.primaryGap, lhs.secondaryOffset)
                < (rhs.hasOverlap ? 0 : 1, rhs.primaryGap, rhs.secondaryOffset)
        }?.id
    }

    private static func collectLeaves(from node: Node) -> [PaneID] {
        switch node {
            case .empty: []
            case .leaf(let id): [id]
            case .split(let split): collectLeaves(from: split.first) + collectLeaves(from: split.second)
        }
    }

    private static func findPath(to pane: PaneID, in node: Node) -> [Branch]? {
        switch node {
            case .empty:
                nil
            case .leaf(let id):
                id == pane ? [] : nil
            case .split(let split):
                findPath(to: pane, in: split.first).map { suffix in [.first] + suffix }
                    ?? findPath(to: pane, in: split.second).map { suffix in [.second] + suffix }
        }
    }

    private static func nodeContains(_ node: Node, pane: PaneID) -> Bool {
        switch node {
            case .empty: false
            case .leaf(let id): id == pane
            case .split(let split): nodeContains(split.first, pane: pane) || nodeContains(split.second, pane: pane)
        }
    }

    private static func insert(
        _ newPane: PaneID,
        relativeTo target: PaneID,
        placement: SplitPlacement,
        ratio: Double,
        into node: Node,
    ) -> Node {
        switch node {
            case .empty:
                return .leaf(newPane)
            case .leaf(let id):
                guard id == target else { return node }
                let newLeaf: Node = .leaf(newPane)
                let pair = placement.placesTargetFirst ? (node, newLeaf) : (newLeaf, node)
                return .split(Split(axis: placement.axis, first: pair.0, second: pair.1, ratio: ratio))
            case .split(var split):
                split.first = insert(newPane, relativeTo: target, placement: placement, ratio: ratio, into: split.first)
                split.second = insert(newPane, relativeTo: target, placement: placement, ratio: ratio, into: split.second)
                return .split(split)
        }
    }

    private static func remove(_ pane: PaneID, from node: Node) -> Node {
        switch node {
            case .empty:
                return .empty
            case .leaf(let id):
                return id == pane ? .empty : node
            case .split(let split):
                let first = remove(pane, from: split.first)
                let second = remove(pane, from: split.second)
                switch (first, second) {
                    case (.empty, .empty): return .empty
                    case (.empty, _): return second
                    case (_, .empty): return first
                    default:
                        var updated = split
                        updated.first = first
                        updated.second = second
                        return .split(updated)
                }
        }
    }

    private static func resize(splitID: UUID, ratio: Double, in node: Node) -> Node {
        switch node {
            case .empty, .leaf:
                return node
            case .split(var split):
                guard split.id != splitID else {
                    split.ratio = ratio
                    return .split(split)
                }
                split.first = resize(splitID: splitID, ratio: ratio, in: split.first)
                split.second = resize(splitID: splitID, ratio: ratio, in: split.second)
                return .split(split)
        }
    }

    private static func swap(_ a: PaneID, _ b: PaneID, in node: Node) -> Node {
        switch node {
            case .empty:
                return .empty
            case .leaf(let id):
                switch id {
                    case a: return .leaf(b)
                    case b: return .leaf(a)
                    default: return node
                }
            case .split(var split):
                split.first = swap(a, b, in: split.first)
                split.second = swap(a, b, in: split.second)
                return .split(split)
        }
    }

    private static func equalize(_ node: Node) -> (node: Node, horizontalWeight: Int, verticalWeight: Int) {
        switch node {
            case .empty:
                return (.empty, 0, 0)
            case .leaf:
                return (node, 1, 1)
            case .split(var split):
                let first = equalize(split.first)
                let second = equalize(split.second)
                let horizontalSum = first.horizontalWeight + second.horizontalWeight
                let verticalSum = first.verticalWeight + second.verticalWeight
                let (horizontal, vertical, firstWeight, totalWeight) =
                    switch split.axis {
                        case .horizontal:
                            (horizontalSum, max(first.verticalWeight, second.verticalWeight), first.horizontalWeight, horizontalSum)
                        case .vertical:
                            (max(first.horizontalWeight, second.horizontalWeight), verticalSum, first.verticalWeight, verticalSum)
                    }
                split.first = first.node
                split.second = second.node
                split.ratio = clampRatio(Double(firstWeight) / Double(max(1, totalWeight)))
                return (.split(split), horizontal, vertical)
        }
    }

    private static func frameEntries(node: Node, bounds: CGRect) -> [(PaneID, CGRect)] {
        switch node {
            case .empty:
                return []
            case .leaf(let id):
                return [(id, bounds)]
            case .split(let split):
                let (firstRect, secondRect): (CGRect, CGRect) =
                    switch split.axis {
                        case .horizontal:
                            (
                                CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width * split.ratio, height: bounds.height),
                                CGRect(
                                    x: bounds.minX + bounds.width * split.ratio,
                                    y: bounds.minY,
                                    width: bounds.width * (1 - split.ratio),
                                    height: bounds.height,
                                ),
                            )
                        case .vertical:
                            (
                                CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height * split.ratio),
                                CGRect(
                                    x: bounds.minX,
                                    y: bounds.minY + bounds.height * split.ratio,
                                    width: bounds.width,
                                    height: bounds.height * (1 - split.ratio),
                                ),
                            )
                    }
                return frameEntries(node: split.first, bounds: firstRect)
                    + frameEntries(node: split.second, bounds: secondRect)
        }
    }
}

extension SplitTree.Split: Codable where PaneID: Codable {}
extension SplitTree.Node: Codable where PaneID: Codable {}
extension SplitTree: Codable where PaneID: Codable {}

public struct SplitTreeHistory<PaneID: Hashable & Sendable>: Equatable, Sendable {
    public static var defaultMaxDepth: Int { 64 }

    public private(set) var current: SplitTree<PaneID>
    public private(set) var undoStack: [SplitTree<PaneID>] = []
    public private(set) var redoStack: [SplitTree<PaneID>] = []
    public let maxDepth: Int

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public init(initial: SplitTree<PaneID> = .empty, maxDepth: Int = Self.defaultMaxDepth) {
        self.current = initial
        self.maxDepth = max(1, maxDepth)
    }

    public mutating func commit(_ next: SplitTree<PaneID>) {
        guard next != current else { return }
        undoStack.append(current)
        if undoStack.count > maxDepth {
            undoStack.removeFirst(undoStack.count - maxDepth)
        }
        current = next
        redoStack.removeAll()
    }

    @discardableResult
    public mutating func undo() -> Bool {
        step(from: \.undoStack, to: \.redoStack)
    }

    @discardableResult
    public mutating func redo() -> Bool {
        step(from: \.redoStack, to: \.undoStack)
    }

    private mutating func step(
        from source: WritableKeyPath<Self, [SplitTree<PaneID>]>,
        to destination: WritableKeyPath<Self, [SplitTree<PaneID>]>,
    ) -> Bool {
        guard let target = self[keyPath: source].popLast() else { return false }
        self[keyPath: destination].append(current)
        current = target
        return true
    }
}

public struct SplitPaneDecisionHooks<PaneID: Hashable & Sendable>: Sendable {
    public var shouldSplitPane: (@MainActor (PaneID, SplitPlacement) -> Bool)?
    public var shouldClosePane: (@MainActor (PaneID) async -> Bool)?

    public init(
        shouldSplitPane: (@MainActor (PaneID, SplitPlacement) -> Bool)? = nil,
        shouldClosePane: (@MainActor (PaneID) async -> Bool)? = nil,
    ) {
        self.shouldSplitPane = shouldSplitPane
        self.shouldClosePane = shouldClosePane
    }
}
