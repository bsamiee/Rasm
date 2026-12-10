public import CoreGraphics
public import Foundation
public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum SplitAxis: String, Hashable, Codable, Sendable {
    case horizontal
    case vertical
}

public enum SplitPlacement: Hashable, Codable, Sendable {
    case leading
    case trailing
    case top
    case bottom

    public var axis: SplitAxis {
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
        public var axis: SplitAxis
        public var ratio: Double
        public var first: Node
        public var second: Node

        public init(
            axis: SplitAxis,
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
        let scored: [(id: PaneID, primaryGap: Double, secondaryOffset: Double)] = frames.compactMap { candidateID, candidateFrame in
            guard candidateID != pane else { return nil }
            let (isDirectionalMatch, primaryGap, secondaryOffset): (Bool, Double, Double) =
                switch direction {
                    case .left:
                        (
                            candidateFrame.maxX <= origin.minX + Self.geometryEpsilon,
                            origin.minX - candidateFrame.maxX,
                            abs(candidateFrame.midY - origin.midY),
                        )
                    case .right:
                        (
                            candidateFrame.minX >= origin.maxX - Self.geometryEpsilon,
                            candidateFrame.minX - origin.maxX,
                            abs(candidateFrame.midY - origin.midY),
                        )
                    case .up:
                        (
                            candidateFrame.maxY <= origin.minY + Self.geometryEpsilon,
                            origin.minY - candidateFrame.maxY,
                            abs(candidateFrame.midX - origin.midX),
                        )
                    case .down:
                        (
                            candidateFrame.minY >= origin.maxY - Self.geometryEpsilon,
                            candidateFrame.minY - origin.maxY,
                            abs(candidateFrame.midX - origin.midX),
                        )
                }
            guard isDirectionalMatch else { return nil }
            return (candidateID, max(0, primaryGap), secondaryOffset)
        }
        return scored.min { lhs, rhs in
            if abs(lhs.primaryGap - rhs.primaryGap) > Self.geometryEpsilon {
                return lhs.primaryGap < rhs.primaryGap
            }
            return lhs.secondaryOffset < rhs.secondaryOffset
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
                if split.id == splitID {
                    split.ratio = ratio
                } else {
                    split.first = resize(splitID: splitID, ratio: ratio, in: split.first)
                    split.second = resize(splitID: splitID, ratio: ratio, in: split.second)
                }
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

    private static func equalize(_ node: Node) -> (node: Node, weight: Int) {
        switch node {
            case .empty:
                return (.empty, 0)
            case .leaf:
                return (node, 1)
            case .split(var split):
                let firstResult = equalize(split.first)
                let secondResult = equalize(split.second)
                let total = max(1, firstResult.weight + secondResult.weight)
                split.first = firstResult.node
                split.second = secondResult.node
                split.ratio = clampRatio(Double(firstResult.weight) / Double(total))
                return (.split(split), total)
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

public struct SplitPaneDecisionHooks<TabID: Hashable & Sendable, PaneID: Hashable & Sendable>: Sendable {
    public var shouldCloseTab: (@MainActor (TabID) async -> Bool)?
    public var shouldSplitPane: (@MainActor (PaneID, SplitPlacement) -> Bool)?
    public var shouldClosePane: (@MainActor (PaneID) async -> Bool)?

    public init(
        shouldCloseTab: (@MainActor (TabID) async -> Bool)? = nil,
        shouldSplitPane: (@MainActor (PaneID, SplitPlacement) -> Bool)? = nil,
        shouldClosePane: (@MainActor (PaneID) async -> Bool)? = nil,
    ) {
        self.shouldCloseTab = shouldCloseTab
        self.shouldSplitPane = shouldSplitPane
        self.shouldClosePane = shouldClosePane
    }
}
