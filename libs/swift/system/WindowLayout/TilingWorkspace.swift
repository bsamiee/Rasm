public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public enum SplitAxis: String, Hashable, Codable, Sendable {
    case horizontal
    case vertical

    public var opposite: Self {
        switch self {
            case .horizontal: .vertical
            case .vertical: .horizontal
        }
    }
}

public enum ContainerStyle: String, Hashable, Codable, Sendable, CaseIterable {
    case tiles
    case accordion
    case tabbed
    case stacked
}

public enum DropZone: Hashable, Codable, Sendable {
    case centerSwap
    case centerStack
    case split(edge: LayoutEdge)
}

public enum WindowTreeState: String, Hashable, Codable, Sendable {
    case tiled
    case floating
    case fullscreen
    case minimized
    case hidden
}

// --- [CONSTANTS] -----------------------------------------------------------------------

public let maxLeafMembers = 32

// --- [MODELS] --------------------------------------------------------------------------

public indirect enum TilingNode<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [CASES]

    case split(axis: SplitAxis, ratio: Double, first: Self, second: Self)
    case container(style: ContainerStyle, weights: [Double], children: [Self], activeIndex: Int)
    case leaf(members: [WindowID], mruOrder: [WindowID], activeIndex: Int)

    // --- [QUERIES]

    public var windowIDs: [WindowID] {
        switch self {
            case .split(_, _, let first, let second):
                first.windowIDs + second.windowIDs
            case .container(_, _, let children, _):
                children.flatMap(\.windowIDs)
            case .leaf(let members, _, _):
                members
        }
    }

    public func axisWeight(for axis: SplitAxis) -> Double {
        switch self {
            case .leaf(let members, _, _):
                members.isEmpty ? 0 : 1
            case .split(let splitAxis, _, let first, let second):
                if splitAxis == axis {
                    first.axisWeight(for: axis) + second.axisWeight(for: axis)
                } else {
                    max(first.axisWeight(for: axis), second.axisWeight(for: axis))
                }
            case .container(let style, _, let children, _):
                switch style {
                    case .tiles:
                        children.reduce(0) { sum, child in sum + child.axisWeight(for: axis) }
                    case .accordion, .tabbed, .stacked:
                        children.isEmpty ? 0 : 1
                }
        }
    }

    // --- [TRANSFORMS]

    public func normalized() -> Self? {
        switch self {
            case .leaf(let members, let mruOrder, let activeIndex):
                let unique = Array(members.prefix(maxLeafMembers)).uniqued { id in id }
                guard !unique.isEmpty else { return nil }
                let allowed = Set(unique)
                let cleanedMRU = mruOrder.filter { id in allowed.contains(id) }.uniqued { id in id }
                let clampedActive = min(max(0, activeIndex), unique.count - 1)
                return .leaf(members: unique, mruOrder: cleanedMRU.isEmpty ? unique : cleanedMRU, activeIndex: clampedActive)

            case .split(let axis, let ratio, let first, let second):
                return switch (first.normalized(), second.normalized()) {
                    case (let a?, let b?):
                        .split(axis: axis, ratio: min(max(0.05, ratio), 0.95), first: a, second: b)
                    case (let sole?, nil), (nil, let sole?):
                        sole
                    case (nil, nil):
                        nil
                }

            case .container(let style, let weights, let children, let activeIndex):
                let normalizedPairs = zip(children, paddedWeights(weights, count: children.count)).compactMap { child, weight -> (Self, Double)? in
                    child.normalized().map { valid in (valid, max(0.05, weight)) }
                }
                guard !normalizedPairs.isEmpty else { return nil }
                if normalizedPairs.count == 1, style == .tiles {
                    return normalizedPairs[0].0
                }
                return .container(
                    style: style,
                    weights: normalizedPairs.map(\.1),
                    children: normalizedPairs.map(\.0),
                    activeIndex: min(max(0, activeIndex), normalizedPairs.count - 1),
                )
        }
    }

    public func balanced() -> Self {
        switch self {
            case .leaf:
                return self
            case .split(let axis, _, let first, let second):
                let balancedFirst = first.balanced()
                let balancedSecond = second.balanced()
                let leftWeight = max(1, balancedFirst.axisWeight(for: axis))
                let rightWeight = max(1, balancedSecond.axisWeight(for: axis))
                let ratio = leftWeight / (leftWeight + rightWeight)
                return .split(axis: axis, ratio: ratio, first: balancedFirst, second: balancedSecond)
            case .container(let style, _, let children, let activeIndex):
                let balancedChildren = children.map { child in child.balanced() }
                let equalWeights = Array(repeating: 1.0, count: balancedChildren.count)
                return .container(style: style, weights: equalWeights, children: balancedChildren, activeIndex: activeIndex)
        }
    }

    // --- [LAYOUT]

    public func resolveFrames(in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24) -> [WindowID: CGRect] {
        guard bounds.width > 0, bounds.height > 0 else { return [:] }
        switch self {
            case .leaf(let members, _, let activeIndex):
                guard !members.isEmpty else { return [:] }
                let pairs = members.enumerated().map { index, id -> (WindowID, CGRect) in
                    if index == activeIndex {
                        return (id, bounds)
                    }
                    let offset = min(accordionOffset, bounds.width * 0.1)
                    return (id, CGRect(x: bounds.minX + offset, y: bounds.minY, width: max(1, bounds.width - offset), height: bounds.height))
                }
                return Dictionary(uniqueKeysWithValues: pairs)

            case .split(let axis, let ratio, let first, let second):
                let (firstRect, secondRect) = splitRect(bounds, axis: axis, ratio: ratio, gap: gap)
                return first.resolveFrames(in: firstRect, gap: gap, accordionOffset: accordionOffset)
                    .merging(second.resolveFrames(in: secondRect, gap: gap, accordionOffset: accordionOffset)) { _, rhs in rhs }

            case .container(let style, let weights, let children, let activeIndex):
                guard !children.isEmpty else { return [:] }
                switch style {
                    case .tiles:
                        let safeWeights = paddedWeights(weights, count: children.count)
                        let sum = safeWeights.reduce(0, +)
                        let totalGap = gap * Double(max(0, children.count - 1))
                        let available = max(0, bounds.width - totalGap)
                        let childWidths = safeWeights.map { weight in sum > 0 ? available * (weight / sum) : available / Double(children.count) }
                        let childOrigins = DisplayFrame.cumulativeOffsets(for: childWidths, start: bounds.minX, gap: gap)
                        let pairs = zip(children, zip(childOrigins, childWidths)).flatMap { child, xAndWidth in
                            child.resolveFrames(
                                in: CGRect(x: xAndWidth.0, y: bounds.minY, width: xAndWidth.1, height: bounds.height),
                                gap: gap,
                                accordionOffset: accordionOffset,
                            )
                        }
                        return Dictionary(pairs) { _, rhs in rhs }

                    case .tabbed, .stacked:
                        return Dictionary(
                            children.flatMap { child in child.resolveFrames(in: bounds, gap: gap, accordionOffset: accordionOffset) }
                        ) { _, rhs in rhs }

                    case .accordion:
                        let safeActive = min(max(0, activeIndex), children.count - 1)
                        let strip = min(accordionOffset, bounds.width / Double(max(2, children.count * 2)))
                        let reserved = strip * Double(max(0, children.count - 1))
                        let activeWidth = max(1, bounds.width - reserved)
                        let childWidths = children.indices.map { index in index == safeActive ? activeWidth : strip }
                        let childOrigins = DisplayFrame.cumulativeOffsets(for: childWidths, start: bounds.minX)
                        let pairs = zip(children, zip(childOrigins, childWidths)).flatMap { child, xAndWidth in
                            child.resolveFrames(
                                in: CGRect(x: xAndWidth.0, y: bounds.minY, width: xAndWidth.1, height: bounds.height),
                                gap: gap,
                                accordionOffset: accordionOffset,
                            )
                        }
                        return Dictionary(pairs) { _, rhs in rhs }
                }
        }
    }

    public func splitBoundaryHit(
        at point: CGPoint,
        in bounds: CGRect,
        gap: Double = 0,
        path: [Int] = [],
    ) -> (path: [Int], axis: SplitAxis, position: Double)? {
        guard bounds.contains(point) else { return nil }
        switch self {
            case .leaf:
                return nil
            case .split(let axis, let ratio, let first, let second):
                let tolerance = min(12, min(bounds.width, bounds.height) / 10)
                let (firstRect, secondRect) = splitRect(bounds, axis: axis, ratio: ratio, gap: gap)
                let boundary = axis == .horizontal ? firstRect.maxX + gap / 2 : firstRect.maxY + gap / 2
                let coord = axis == .horizontal ? point.x : point.y
                if abs(coord - boundary) <= tolerance {
                    return (path, axis, boundary)
                }
                return first.splitBoundaryHit(at: point, in: firstRect, gap: gap, path: path + [0])
                    ?? second.splitBoundaryHit(at: point, in: secondRect, gap: gap, path: path + [1])
            case .container:
                return nil
        }
    }

    public func inserting(_ id: WindowID, beside target: WindowID? = nil, axis: SplitAxis = .horizontal, ratio: Double = 0.5) -> Self {
        let clamped = min(max(0.05, ratio), 0.95)
        let incoming: Self = .leaf(members: [id], mruOrder: [id], activeIndex: 0)
        switch self {
            case .leaf(let members, _, _) where target.map(members.contains) ?? true:
                return .split(axis: axis, ratio: clamped, first: self, second: incoming)
            case .leaf:
                return self
            case .split(let splitAxis, let splitRatio, let first, let second):
                if let target, second.windowIDs.contains(target) {
                    return .split(axis: splitAxis, ratio: splitRatio, first: first, second: second.inserting(id, beside: target, axis: axis, ratio: clamped))
                }
                return .split(axis: splitAxis, ratio: splitRatio, first: first.inserting(id, beside: target, axis: axis, ratio: clamped), second: second)
            case .container(let style, let weights, let children, _):
                return .container(style: style, weights: weights + [1.0], children: children + [incoming], activeIndex: children.count)
        }
    }

    public func removing(_ id: WindowID) -> Self? {
        switch self {
            case .leaf(let members, let mruOrder, let activeIndex):
                Self.leaf(
                    members: members.filter { member in member != id },
                    mruOrder: mruOrder.filter { member in member != id },
                    activeIndex: activeIndex,
                )
                .normalized()
            case .split(let axis, let ratio, let first, let second):
                Self.split(axis: axis, ratio: ratio, first: first.removing(id) ?? first, second: second.removing(id) ?? second)
                    .removingEmptyBranches(excluding: id)
            case .container(let style, let weights, let children, let activeIndex):
                Self.container(
                    style: style,
                    weights: zip(children, paddedWeights(weights, count: children.count)).compactMap { child, weight in child.removing(id) == nil ? nil : weight },
                    children: children.compactMap { child in child.removing(id) },
                    activeIndex: activeIndex,
                )
                .normalized()
        }
    }

    public func swapping(_ first: WindowID, with second: WindowID) -> Self {
        func replace(_ id: WindowID) -> WindowID {
            switch id {
                case first: second
                case second: first
                default: id
            }
        }
        return switch self {
            case .leaf(let members, let mruOrder, let activeIndex):
                .leaf(members: members.map(replace), mruOrder: mruOrder.map(replace), activeIndex: activeIndex)
            case .split(let axis, let ratio, let left, let right):
                .split(axis: axis, ratio: ratio, first: left.swapping(first, with: second), second: right.swapping(first, with: second))
            case .container(let style, let weights, let children, let activeIndex):
                .container(style: style, weights: weights, children: children.map { child in child.swapping(first, with: second) }, activeIndex: activeIndex)
        }
    }

    public func updatingSplitRatio(at path: [Int], ratio: Double) -> Self {
        let clamped = min(max(0.05, ratio), 0.95)
        switch (self, path.first) {
            case (.split(let axis, _, let first, let second), nil):
                return .split(axis: axis, ratio: clamped, first: first, second: second)
            case (.split(let axis, let current, let first, let second), 0):
                return .split(axis: axis, ratio: current, first: first.updatingSplitRatio(at: Array(path.dropFirst()), ratio: clamped), second: second)
            case (.split(let axis, let current, let first, let second), 1):
                return .split(axis: axis, ratio: current, first: first, second: second.updatingSplitRatio(at: Array(path.dropFirst()), ratio: clamped))
            case (.container(let style, let weights, let children, let activeIndex), let childIdx?) where children.indices.contains(childIdx):
                var nextChildren = children
                nextChildren[childIdx] = children[childIdx].updatingSplitRatio(at: Array(path.dropFirst()), ratio: clamped)
                return .container(style: style, weights: weights, children: nextChildren, activeIndex: activeIndex)
            default:
                return self
        }
    }

    // --- [BRANCH_PRUNING]

    private func removingEmptyBranches(excluding removedID: WindowID) -> Self? {
        switch self {
            case .split(let axis, let ratio, let first, let second):
                let nextFirst = first.windowIDs.contains(removedID) ? first.removing(removedID) : first.normalized()
                let nextSecond = second.windowIDs.contains(removedID) ? second.removing(removedID) : second.normalized()
                return switch (nextFirst, nextSecond) {
                    case (let a?, let b?): .split(axis: axis, ratio: ratio, first: a, second: b)
                    case (let sole?, nil), (nil, let sole?): sole
                    case (nil, nil): nil
                }
            default:
                return normalized()
        }
    }

    private func splitRect(_ rect: CGRect, axis: SplitAxis, ratio: Double, gap: Double) -> (CGRect, CGRect) {
        let clamped = min(max(0.05, ratio), 0.95)
        switch axis {
            case .horizontal:
                let available = max(0, rect.width - gap)
                let firstW = available * clamped
                let secondW = available - firstW
                let first = CGRect(x: rect.minX, y: rect.minY, width: firstW, height: rect.height)
                let second = CGRect(x: rect.minX + firstW + gap, y: rect.minY, width: secondW, height: rect.height)
                return (first, second)
            case .vertical:
                let available = max(0, rect.height - gap)
                let firstH = available * clamped
                let secondH = available - firstH
                let first = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstH)
                let second = CGRect(x: rect.minX, y: rect.minY + firstH + gap, width: rect.width, height: secondH)
                return (first, second)
        }
    }

    private func paddedWeights(_ weights: [Double], count: Int) -> [Double] {
        weights.count == count ? weights : Array(repeating: 1.0, count: count)
    }
}

extension TilingNode: Codable where WindowID: Codable {}

public struct TilingWorkspace<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public let root: TilingNode<WindowID>?
    public let floating: Set<WindowID>
    public let fullscreen: Set<WindowID>
    public let minimized: Set<WindowID>
    public let hidden: Set<WindowID>
    public let frozenFocus: WindowID?

    // --- [INITIALIZATION]

    public init(
        root: TilingNode<WindowID>? = nil,
        floating: Set<WindowID> = [],
        fullscreen: Set<WindowID> = [],
        minimized: Set<WindowID> = [],
        hidden: Set<WindowID> = [],
        frozenFocus: WindowID? = nil,
    ) {
        self.root = root?.normalized()
        self.floating = floating
        self.fullscreen = fullscreen
        self.minimized = minimized
        self.hidden = hidden
        self.frozenFocus = frozenFocus
    }

    // --- [GEOMETRY]

    public static func smartSplitAxis(for rect: CGRect, cursor: CGPoint? = nil) -> SplitAxis {
        guard let cursor, rect.contains(cursor) else {
            return rect.width >= rect.height ? .horizontal : .vertical
        }
        let dx = abs(cursor.x - rect.midX) / max(1, rect.width)
        let dy = abs(cursor.y - rect.midY) / max(1, rect.height)
        return dx >= dy ? .horizontal : .vertical
    }

    public static func dropZone(at point: CGPoint, in rect: CGRect, prefersStackCenter: Bool = false) -> DropZone {
        guard rect.width > 0, rect.height > 0 else { return .centerSwap }
        let nx = (point.x - rect.minX) / rect.width
        let ny = (point.y - rect.minY) / rect.height
        if (0.25...0.75).contains(nx), (0.25...0.75).contains(ny) {
            return prefersStackCenter ? .centerStack : .centerSwap
        }
        let topDiag = ny < nx
        let antiDiag = ny < (1 - nx)
        return switch (topDiag, antiDiag) {
            case (true, true): .split(edge: .minY)
            case (true, false): .split(edge: .maxX)
            case (false, false): .split(edge: .maxY)
            case (false, true): .split(edge: .minX)
        }
    }

    // --- [TRANSITIONS]

    public func state(of id: WindowID) -> WindowTreeState? {
        switch (fullscreen.contains(id), minimized.contains(id), hidden.contains(id), floating.contains(id)) {
            case (true, _, _, _): .fullscreen
            case (false, true, _, _): .minimized
            case (false, false, true, _): .hidden
            case (false, false, false, true): .floating
            case (false, false, false, false): root?.windowIDs.contains(id) == true ? .tiled : nil
        }
    }

    public func balancing() -> Self {
        Self(
            root: root?.balanced(),
            floating: floating,
            fullscreen: fullscreen,
            minimized: minimized,
            hidden: hidden,
            frozenFocus: frozenFocus,
        )
    }

    public func togglingFloating(_ id: WindowID) -> Self {
        var nextFloating = floating
        if nextFloating.contains(id) {
            nextFloating.remove(id)
        } else {
            nextFloating.insert(id)
        }
        return Self(
            root: root,
            floating: nextFloating,
            fullscreen: fullscreen,
            minimized: minimized,
            hidden: hidden,
            frozenFocus: frozenFocus,
        )
    }

    public func inserting(_ id: WindowID, beside target: WindowID? = nil, axis: SplitAxis = .horizontal, ratio: Double = 0.5) -> Self {
        let nextRoot = root?.inserting(id, beside: target, axis: axis, ratio: ratio) ?? .leaf(members: [id], mruOrder: [id], activeIndex: 0)
        return replacingRoot(nextRoot)
    }

    public func removing(_ id: WindowID) -> Self {
        var nextFloating = floating
        nextFloating.remove(id)
        var nextFullscreen = fullscreen
        nextFullscreen.remove(id)
        var nextMinimized = minimized
        nextMinimized.remove(id)
        var nextHidden = hidden
        nextHidden.remove(id)
        return Self(
            root: root?.removing(id),
            floating: nextFloating,
            fullscreen: nextFullscreen,
            minimized: nextMinimized,
            hidden: nextHidden,
            frozenFocus: frozenFocus == id ? nil : frozenFocus,
        )
    }

    public func swapping(_ first: WindowID, with second: WindowID) -> Self {
        replacingRoot(root?.swapping(first, with: second))
    }

    public func neighbor(of id: WindowID, direction: DisplayDirection, in bounds: CGRect, gap: Double = 0) -> WindowID? {
        guard let root else { return nil }
        let frames = root.resolveFrames(in: bounds, gap: gap)
        guard let origin = frames[id] else { return nil }
        let candidates = root.windowIDs.compactMap { candidateID -> (id: WindowID, rect: CGRect)? in
            guard candidateID != id, let rect = frames[candidateID] else { return nil }
            let inDirection =
                switch direction {
                    case .left: rect.midX < origin.midX - 0.5
                    case .right: rect.midX > origin.midX + 0.5
                    case .up: rect.midY < origin.midY - 0.5
                    case .down: rect.midY > origin.midY + 0.5
                }
            return inDirection ? (candidateID, rect) : nil
        }
        return candidates.min { lhs, rhs in
            let dl = hypot(lhs.rect.midX - origin.midX, lhs.rect.midY - origin.midY)
            let dr = hypot(rhs.rect.midX - origin.midX, rhs.rect.midY - origin.midY)
            return dl + 1e-6 < dr
        }?.id
    }

    public func moving(_ id: WindowID, direction: DisplayDirection, in bounds: CGRect, gap: Double = 0) -> Self {
        guard let target = neighbor(of: id, direction: direction, in: bounds, gap: gap) else { return self }
        return swapping(id, with: target)
    }

    public func promoting(_ id: WindowID) -> Self {
        guard let root, root.windowIDs.contains(id) else { return self }
        let promotedLeaf: TilingNode<WindowID> = .leaf(members: [id], mruOrder: [id], activeIndex: 0)
        guard let remainder = root.removing(id) else { return replacingRoot(promotedLeaf) }
        return replacingRoot(.split(axis: .horizontal, ratio: 0.5, first: promotedLeaf, second: remainder))
    }

    public func flattening(style: ContainerStyle = .tiles) -> Self {
        let ids = root?.windowIDs ?? []
        guard !ids.isEmpty else { return self }
        let children: [TilingNode<WindowID>] = ids.map { id in .leaf(members: [id], mruOrder: [id], activeIndex: 0) }
        return replacingRoot(.container(style: style, weights: Array(repeating: 1.0, count: children.count), children: children, activeIndex: 0))
    }

    public func updatingSplitRatio(at path: [Int], ratio: Double) -> Self {
        replacingRoot(root?.updatingSplitRatio(at: path, ratio: ratio))
    }

    public func settingContainerStyle(_ style: ContainerStyle) -> Self {
        guard let root else { return self }
        return switch root {
            case .container(_, let weights, let children, let activeIndex):
                replacingRoot(.container(style: style, weights: weights, children: children, activeIndex: activeIndex))
            case .split, .leaf:
                flattening(style: style)
        }
    }

    // --- [ROOT_REPLACEMENT]

    private func replacingRoot(_ nextRoot: TilingNode<WindowID>?) -> Self {
        Self(
            root: nextRoot,
            floating: floating,
            fullscreen: fullscreen,
            minimized: minimized,
            hidden: hidden,
            frozenFocus: frozenFocus,
        )
    }
}

extension TilingWorkspace: Codable where WindowID: Codable {}
