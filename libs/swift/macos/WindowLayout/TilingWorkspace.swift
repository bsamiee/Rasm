public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [MODELS] --------------------------------------------------------------------------

public struct ContainerStyle: RawRepresentable, Hashable, Codable, Sendable, CaseIterable {
    // --- [PROPERTIES]

    public enum Kind: String, Codable, Sendable, Hashable, CaseIterable {
        case tiles
        case accordion
        case tabbed
        case stacked
    }

    public let kind: Kind
    public let axis: LayoutAxis
    public var rawValue: String {
        axis == .horizontal ? kind.rawValue : "v_" + kind.rawValue
    }

    // --- [INITIALIZATION]

    public static let tiles = Self(kind: .tiles)
    public static let accordion = Self(kind: .accordion)
    public static let tabbed = Self(kind: .tabbed)
    public static let stacked = Self(kind: .stacked)
    public static let allCases = Kind.allCases.flatMap { kind in
        [Self(kind: kind), Self(kind: kind, axis: .vertical)]
    }

    public init(kind: Kind, axis: LayoutAxis = .horizontal) {
        (self.kind, self.axis) = (kind, axis)
    }

    public init?(rawValue: String) {
        let axis: LayoutAxis = rawValue.hasPrefix("v_") ? .vertical : .horizontal
        let name =
            rawValue.hasPrefix("v_") || rawValue.hasPrefix("h_")
            ? String(rawValue.dropFirst(2)) : rawValue
        guard let kind = Kind(rawValue: name) else { return nil }
        self.init(kind: kind, axis: axis)
    }
}

public struct TilingPolicy: Hashable, Codable, Sendable {
    public let maxLeafMembers: Int

    public init(maxLeafMembers: Int = 32) {
        self.maxLeafMembers = max(1, maxLeafMembers)
    }

    private enum CodingKeys: String, CodingKey { case maxLeafMembers }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(maxLeafMembers: try fields.decode(Int.self, forKey: .maxLeafMembers))
    }
}

public let maxLeafMembers = TilingPolicy().maxLeafMembers

public indirect enum TilingNode<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [CASES]

    case split(axis: LayoutAxis, ratio: Double, first: Self, second: Self)
    case container(style: ContainerStyle, weights: [Double], children: [Self], activeIndex: Int)
    case leaf(members: [WindowID], mruOrder: [WindowID], activeIndex: Int)

    public static func container(
        axis: LayoutAxis,
        style: ContainerStyle,
        weights: [Double],
        children: [Self],
        activeIndex: Int,
    ) -> Self {
        .container(
            style: ContainerStyle(kind: style.kind, axis: axis),
            weights: weights,
            children: children,
            activeIndex: activeIndex,
        )
    }

    // --- [QUERIES]

    public var windowIDs: [WindowID] {
        nodes().flatMap { node -> [WindowID] in
            switch node {
                case .leaf(let members, _, _): members
                case .split, .container: []
            }
        }
    }

    public func contains(_ id: WindowID) -> Bool {
        nodes().contains { node in
            switch node {
                case .leaf(let members, _, _): members.contains(id)
                case .split, .container: false
            }
        }
    }

    public func axisWeight(for axis: LayoutAxis) -> Double {
        let weights = fold { node, children -> (horizontal: Double, vertical: Double) in node.axisWeights(children) }
        return axis == .horizontal ? weights.horizontal : weights.vertical
    }

    // --- [NORMALIZATION]

    public func normalized(policy: TilingPolicy = .init()) -> Self? {
        removing(nil, policy: policy)
    }

    public func removing(_ id: WindowID, policy: TilingPolicy = .init()) -> Self? {
        removing(Optional(id), policy: policy)
    }

    private func removing(_ id: WindowID?, policy: TilingPolicy) -> Self? {
        let normalized: NormalizedNode? = fold { node, children in
            switch node {
                case .leaf(let members, let mruOrder, let activeIndex):
                    let retained = Array(members.filter { $0 != id }.uniqued { $0 }.prefix(policy.maxLeafMembers))
                    let allowed = Set(retained)
                    let mru = (mruOrder + retained).filter(allowed.contains).uniqued { $0 }
                    let active = members.isEmpty ? nil : members[min(max(0, activeIndex), members.count - 1)]
                    let selected = active.flatMap { allowed.contains($0) ? $0 : nil } ?? mru.first
                    return selected.map { member in
                        .node(
                            .leaf(
                                members: retained,
                                mruOrder: [member] + mru.filter { $0 != member },
                                activeIndex: retained.firstIndex(of: member) ?? 0,
                            )
                        )
                    }
                case .split(let axis, let ratio, _, _):
                    return switch (children[0], children[1]) {
                        case (let first?, let second?):
                            .node(.split(axis: axis, ratio: Self.validRatio(ratio), first: first.materialized(), second: second.materialized()))
                        case (let only?, nil), (nil, let only?): only
                        case (nil, nil): nil
                    }
                case .container(let style, let weights, _, let activeIndex):
                    return Self.normalizingContainer(style: style, weights: weights, children: children, activeIndex: activeIndex)
            }
        }
        return normalized?.materialized()
    }

    private enum NormalizedNode {
        case node(TilingNode<WindowID>)
        case tiles(style: ContainerStyle, children: [(node: Self, weight: Double)], activeIndex: Int)

        func materialized() -> TilingNode<WindowID> {
            let style: ContainerStyle
            let children: [(node: Self, weight: Double)]
            let activeIndex: Int
            switch self {
                case .node(let node): return node
                case .tiles(let kind, let members, let active):
                    (style, children, activeIndex) = (kind, members, active)
            }
            let initial = children.enumerated().map { index, child in
                (node: child.node, weight: child.weight, selected: index == activeIndex)
            }
            let members = sequence(state: Array(initial.reversed())) { pending -> (node: TilingNode?, weight: Double, selected: Bool)? in
                guard let item = pending.popLast() else { return nil }
                switch item.node {
                    case .node(let node): return (node, item.weight, item.selected)
                    case .tiles(_, let nested, let active):
                        let fractions = TilingNode<WindowID>.fractions(nested.map(\.weight))
                        pending.append(
                            contentsOf: zip(nested, fractions).enumerated().reversed().map { index, pair in
                                (pair.0.node, max(Double.leastNonzeroMagnitude, item.weight * pair.1), item.selected && index == active)
                            }
                        )
                        return (nil, item.weight, false)
                }
            }.compactMap { item in item.node.map { node in (node: node, weight: item.weight, selected: item.selected) } }
            return .container(
                style: style,
                weights: members.map(\.weight),
                children: members.map(\.node),
                activeIndex: members.firstIndex { member in member.selected } ?? 0,
            )
        }
    }

    private static func normalizingContainer(
        style: ContainerStyle,
        weights: [Double],
        children: [NormalizedNode?],
        activeIndex: Int,
    ) -> NormalizedNode? {
        let safeWeights = validWeights(weights, count: children.count)
        let originalActive = min(max(0, activeIndex), max(0, children.count - 1))
        let groups = children.enumerated().compactMap { index, child -> (index: Int, node: NormalizedNode, weight: Double)? in
            child.map { (index, $0, safeWeights[index]) }
        }
        guard let active = groups.indices.min(by: { lhs, rhs in abs(groups[lhs].index - originalActive) < abs(groups[rhs].index - originalActive) }) else { return nil }
        let nodes = groups.map(\.node)
        return switch (style.kind, nodes.count, nodes.first) {
            case (.tiles, 1, .node(let node)): .node(node)
            case (.tiles, 1, .tiles(let inner, let nested, let selected)) where inner != style:
                .tiles(style: inner, children: nested, activeIndex: selected)
            case (.tiles, _, _):
                .tiles(
                    style: style,
                    children: groups.map { group in
                        let node: NormalizedNode =
                            switch group.node {
                                case .tiles(let inner, _, _) where inner == style: group.node
                                case .node, .tiles: .node(group.node.materialized())
                            }
                        return (node, group.weight)
                    },
                    activeIndex: active,
                )
            case (.accordion, _, _), (.tabbed, _, _), (.stacked, _, _):
                .node(.container(style: style, weights: groups.map(\.weight), children: nodes.map { node in node.materialized() }, activeIndex: active))
        }
    }

    public func balanced() -> Self {
        let result: (node: Self, weight: (horizontal: Double, vertical: Double)) = fold { node, children in
            let weights = children.map(\.weight)
            let next: Self =
                switch node {
                    case .leaf: node
                    case .split(let axis, _, _, _):
                        .split(
                            axis: axis,
                            ratio: Self.fractions(weights.map { weight in axis == .horizontal ? weight.horizontal : weight.vertical })[0],
                            first: children[0].node,
                            second: children[1].node,
                        )
                    case .container(let style, _, _, let activeIndex):
                        .container(
                            style: style,
                            weights: weights.map { weight in style.axis == .horizontal ? weight.horizontal : weight.vertical },
                            children: children.map(\.node),
                            activeIndex: activeIndex,
                        )
                }
            return (next, node.axisWeights(weights))
        }
        return result.node
    }

    private func axisWeights(_ weights: [(horizontal: Double, vertical: Double)]) -> (horizontal: Double, vertical: Double) {
        let axis: LayoutAxis
        switch self {
            case .leaf(let members, _, _): return members.isEmpty ? (0, 0) : (1, 1)
            case .split(let direction, _, _, _): axis = direction
            case .container(let style, _, _, _) where style.kind == .tiles: axis = style.axis
            case .container: return weights.isEmpty ? (0, 0) : (1, 1)
        }
        return weights.reduce((horizontal: 0.0, vertical: 0.0)) { total, next in
            switch axis {
                case .horizontal: (total.horizontal + next.horizontal, max(total.vertical, next.vertical))
                case .vertical: (max(total.horizontal, next.horizontal), total.vertical + next.vertical)
            }
        }
    }

    // --- [LAYOUT]

    public func resolveFrames(in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24) -> [WindowID: CGRect] {
        let placements = sequence(state: [(node: self, rect: bounds)]) { pending in
            pending.popLast().map { item in
                let areas = item.node.childBounds(in: item.rect, gap: gap, accordionOffset: accordionOffset)
                pending.append(contentsOf: zip(item.node.children, areas).reversed().map { node, rect in (node: node, rect: rect) })
                return item
            }
        }
        let pairs = placements.lazy.filter { item in item.rect.width > 0 && item.rect.height > 0 }.flatMap { item -> [(WindowID, CGRect)] in
            switch item.node {
                case .leaf(let members, _, _): members.map { ($0, item.rect) }
                case .split, .container: []
            }
        }
        return Dictionary(pairs) { _, rhs in rhs }
    }

    public func splitBoundaryHit(
        at point: CGPoint,
        in bounds: CGRect,
        gap: Double = 0,
        path: [Int] = [],
    ) -> (path: [Int], axis: LayoutAxis, position: Double)? {
        let visits = sequence(state: [(node: self, rect: bounds, path: path)]) { pending in
            pending.popLast().map { item in
                let areas = item.node.childBounds(in: item.rect, gap: gap, accordionOffset: 24)
                let descendants = zip(item.node.children, areas).enumerated().compactMap { index, pair -> (node: Self, rect: CGRect, path: [Int])? in
                    pair.1.contains(point) ? (node: pair.0, rect: pair.1, path: item.path + [index]) : nil
                }
                pending.append(contentsOf: descendants.reversed())
                return (item, areas)
            }
        }
        return visits.lazy.compactMap { item, areas -> (path: [Int], axis: LayoutAxis, position: Double)? in
            guard item.rect.contains(point) else { return nil }
            let axis: LayoutAxis
            let paths: [[Int]]
            switch item.node {
                case .split(let splitAxis, _, _, _):
                    (axis, paths) = (splitAxis, [item.path])
                case .container(let style, _, _, _) where style.kind == .tiles:
                    (axis, paths) = (style.axis, areas.dropLast().indices.map { item.path + [~$0] })
                case .leaf, .container: return nil
            }
            let tolerance = min(12, min(item.rect.width, item.rect.height) / 10)
            let coordinate = axis == .horizontal ? point.x : point.y
            let positions = zip(areas, areas.dropFirst()).map { first, second in
                axis == .horizontal ? (first.maxX + second.minX) / 2 : (first.maxY + second.minY) / 2
            }
            return zip(paths, positions)
                .filter { entry in abs(coordinate - entry.1) <= tolerance }
                .min { lhs, rhs in abs(coordinate - lhs.1) < abs(coordinate - rhs.1) }
                .map { path, position in (path, axis, position) }
        }.first { _ in true }
    }

    private func childBounds(in bounds: CGRect, gap: Double, accordionOffset: Double) -> [CGRect] {
        let style: ContainerStyle
        let weights: [Double]
        let active: Int
        switch self {
            case .leaf: return []
            case .split(let axis, let ratio, _, _):
                let ratio = Self.validRatio(ratio)
                (style, weights, active) = (ContainerStyle(kind: .tiles, axis: axis), [ratio, 1 - ratio], 0)
            case .container(let kind, let values, let children, let activeIndex):
                guard !children.isEmpty else { return [] }
                (style, weights, active) = (kind, Self.validWeights(values, count: children.count), min(max(0, activeIndex), children.count - 1))
        }
        let length = style.axis == .horizontal ? bounds.width : bounds.height
        let origin = style.axis == .horizontal ? bounds.minX : bounds.minY
        let count = weights.count
        let spacing = style.kind == .tiles ? min(max(0, gap), length / Double(max(1, count - 1))) : 0
        let spans: [Double] =
            switch style.kind {
                case .tiles:
                    {
                        let available = max(0, length - spacing * Double(count - 1))
                        let leading = Self.fractions(weights).dropLast().map { $0 * available }
                        return leading + [max(0, available - leading.reduce(0, +))]
                    }()
                case .accordion:
                    Self.accordionSpans(length: length, count: count, active: active, offset: accordionOffset)
                case .tabbed, .stacked:
                    Array(repeating: length, count: count)
            }
        let origins =
            style.kind == .tabbed || style.kind == .stacked
            ? Array(repeating: origin, count: count)
            : DisplayFrame.cumulativeOffsets(for: spans, start: origin, gap: spacing)
        return zip(origins, spans).map { start, span in
            switch style.axis {
                case .horizontal: CGRect(x: start, y: bounds.minY, width: span, height: bounds.height)
                case .vertical: CGRect(x: bounds.minX, y: start, width: bounds.width, height: span)
            }
        }
    }

    private static func accordionSpans(length: Double, count: Int, active: Int, offset: Double) -> [Double] {
        let strip = min(max(0, offset), length / Double(max(2, count * 2)))
        return (0..<count).map { $0 == active ? length - strip * Double(count - 1) : strip }
    }

    // --- [EDITS]

    public func inserting(
        _ id: WindowID,
        beside target: WindowID? = nil,
        axis: LayoutAxis = .horizontal,
        ratio: Double = 0.5,
    ) -> Self {
        guard !contains(id) else { return self }
        let incoming = Self.single(id)
        let clamped = min(max(0.05, Self.validRatio(ratio)), 0.95)
        let divide: (Self) -> Self? = { leaf in .split(axis: axis, ratio: clamped, first: leaf, second: incoming) }
        return switch (target.flatMap { editingMember($0, divide) }, self) {
            case (let edited?, _): edited
            case (nil, .container(let style, let weights, let children, _)):
                .container(style: style, weights: Self.validWeights(weights, count: children.count) + [1], children: children + [incoming], activeIndex: children.count)
            case (nil, .split), (nil, .leaf):
                nodes().lazy.compactMap { node -> WindowID? in
                    switch node {
                        case .leaf(let members, _, _): members.first
                        case .split, .container: nil
                    }
                }.first { _ in true }.flatMap { editingMember($0, divide) } ?? incoming
        }
    }

    public func swapping(_ first: WindowID, with second: WindowID) -> Self {
        guard first != second, contains(first), contains(second) else { return self }
        func replace(_ id: WindowID) -> WindowID {
            switch id {
                case first: second
                case second: first
                default: id
            }
        }
        return fold { node, children in
            switch node {
                case .leaf(let members, let order, let index):
                    .leaf(members: members.map(replace), mruOrder: order.map(replace), activeIndex: index)
                case .split, .container:
                    node.replacingChildren(children)
            }
        }
    }

    public func updatingSplitRatio(at path: [Int], ratio: Double) -> Self {
        let clamped = min(max(0.05, Self.validRatio(ratio)), 0.95)
        let steps = path.reduce(into: [(node: Self, index: Int)]()) { ancestors, index in
            let parent = ancestors.last.map(\.node) ?? self
            guard parent.children.indices.contains(index) else { return }
            ancestors.append((parent.children[index], index))
        }
        let containerBoundary = path.last.map { $0 < 0 } ?? false
        guard steps.count == path.count - (containerBoundary ? 1 : 0) else { return self }
        let node = steps.last?.node ?? self
        let updated: Self =
            switch (node, containerBoundary ? path.last : nil) {
                case (.split(let axis, _, let first, let second), nil):
                    .split(axis: axis, ratio: clamped, first: first, second: second)
                case (.container(let style, let weights, let children, let active), let boundary?)
                where
                    style.kind == .tiles && children.indices.dropLast().contains(~boundary):
                    Self.resizingContainer(style: style, weights: weights, children: children, active: active, boundary: ~boundary, ratio: clamped)
                case (.split, _), (.container, _), (.leaf, _): node
            }
        return zip([self] + steps.dropLast().map(\.node), steps).reversed().reduce(updated) { child, entry in
            entry.0.replacingChild(at: entry.1.index, with: child)
        }
    }

    private static func resizingContainer(style: ContainerStyle, weights: [Double], children: [Self], active: Int, boundary: Int, ratio: Double) -> Self {
        let safe = fractions(validWeights(weights, count: children.count))
        let combined = safe[boundary] + safe[boundary + 1]
        let next = safe.enumerated().map { index, weight in
            switch index {
                case boundary: combined * ratio
                case boundary + 1: combined * (1 - ratio)
                default: weight
            }
        }
        return .container(style: style, weights: next, children: children, activeIndex: active)
    }

    // --- [TRAVERSAL]

    fileprivate static func single(_ id: WindowID) -> Self {
        .leaf(members: [id], mruOrder: [id], activeIndex: 0)
    }

    fileprivate func leaf(containing id: WindowID) -> Self? {
        nodes().first { node in
            switch node {
                case .leaf(let members, _, _): members.contains(id)
                case .split, .container: false
            }
        }
    }

    fileprivate func editingMember(_ id: WindowID, _ edit: (Self) -> Self?) -> Self? {
        fold { node, edited -> Self? in
            switch node {
                case .leaf(let members, _, _) where members.contains(id): edit(node)
                case .leaf: nil
                case .split, .container:
                    edited.firstIndex { $0 != nil }.flatMap { index in
                        edited[index].map { node.activatingChild(at: index, replacingWith: $0, containing: id) }
                    }
            }
        }
    }

    private var children: [Self] {
        switch self {
            case .split(_, _, let first, let second): [first, second]
            case .container(_, _, let children, _): children
            case .leaf: []
        }
    }

    private func replacingChildren(_ children: [Self]) -> Self {
        switch self {
            case .split(let axis, let ratio, _, _):
                .split(axis: axis, ratio: ratio, first: children[0], second: children[1])
            case .container(let style, let weights, _, let activeIndex):
                .container(style: style, weights: weights, children: children, activeIndex: activeIndex)
            case .leaf: self
        }
    }

    private func activatingChild(at index: Int, replacingWith replacement: Self, containing target: WindowID) -> Self {
        guard case .container(let style, let weights, let children, _) = self else {
            return replacingChild(at: index, with: replacement)
        }
        let updated = children.enumerated().map { entry in entry.offset == index ? replacement : entry.element }
        let safe = Self.validWeights(weights, count: children.count)
        guard style.kind == .tiles, case .leaf = children[index],
            case .split(let axis, let ratio, let first, let second) = replacement,
            axis == style.axis
        else { return .container(style: style, weights: safe, children: updated, activeIndex: index) }

        let weight = safe[index]
        let apportioned = [max(Double.leastNonzeroMagnitude, weight * ratio), max(Double.leastNonzeroMagnitude, weight * (1 - ratio))]
        let nextWeights = Array(safe.prefix(index)) + apportioned + Array(safe.dropFirst(index + 1))
        let nextChildren = Array(children.prefix(index)) + [first, second] + Array(children.dropFirst(index + 1))
        let active = first.contains(target) ? index + 1 : index
        return .container(style: style, weights: nextWeights, children: nextChildren, activeIndex: active)
    }

    private func replacingChild(at index: Int, with replacement: Self) -> Self {
        replacingChildren(children.enumerated().map { entry in entry.offset == index ? replacement : entry.element })
    }

    private func nodes() -> some Sequence<Self> {
        sequence(state: [self]) { pending in
            pending.popLast().map { node in
                pending.append(contentsOf: node.children.reversed())
                return node
            }
        }
    }

    private func fold<Value>(_ combine: (Self, [Value]) -> Value) -> Value {
        let visits = sequence(state: [(node: self, expanded: false)]) { pending in
            pending.popLast().map { item in
                if !item.expanded {
                    pending.append((item.node, true))
                    pending.append(contentsOf: item.node.children.reversed().map { (node: $0, expanded: false) })
                }
                return item
            }
        }
        return visits.lazy.filter(\.expanded).reduce(into: [Value]()) { results, item in
            let count = item.node.children.count
            let value = combine(item.node, Array(results.suffix(count)))
            results.removeLast(count)
            results.append(value)
        }[0]
    }

    private static func validRatio(_ ratio: Double) -> Double {
        ratio.isFinite ? (ratio > 0 && ratio < 1 ? ratio : min(max(0.05, ratio), 0.95)) : 0.5
    }

    private static func validWeights(_ weights: [Double], count: Int) -> [Double] {
        weights.count == count ? weights.map { weight in weight.isFinite && weight > 0 ? weight : 1 } : Array(repeating: 1, count: count)
    }

    private static func fractions(_ weights: [Double]) -> [Double] {
        guard let largest = weights.max(), largest > 0 else { return weights.map { _ in 1 / Double(weights.count) } }
        let scaled = weights.map { $0 / largest }
        let sum = scaled.reduce(0, +)
        return scaled.map { $0 / sum }
    }
}

extension TilingNode: Codable where WindowID: Codable {}

public struct TilingWorkspace<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public private(set) var root: TilingNode<WindowID>?
    public private(set) var states: [WindowID: WindowTreeState]
    public private(set) var frozenFocus: WindowID?
    public let policy: TilingPolicy

    public var floating: Set<WindowID> { Set(states.lazy.filter { entry in entry.value == .floating }.map(\.key)) }
    public var fullscreen: Set<WindowID> { Set(states.lazy.filter { entry in entry.value == .fullscreen }.map(\.key)) }
    public var minimized: Set<WindowID> { Set(states.lazy.filter { entry in entry.value == .minimized }.map(\.key)) }
    public var hidden: Set<WindowID> { Set(states.lazy.filter { entry in entry.value == .hidden }.map(\.key)) }

    // --- [INITIALIZATION]

    public init(
        root: TilingNode<WindowID>? = nil,
        floating: Set<WindowID> = [],
        fullscreen: Set<WindowID> = [],
        minimized: Set<WindowID> = [],
        hidden: Set<WindowID> = [],
        frozenFocus: WindowID? = nil,
        policy: TilingPolicy = .init(),
    ) {
        let overrides: [(Set<WindowID>, WindowTreeState)] = [(floating, .floating), (hidden, .hidden), (minimized, .minimized), (fullscreen, .fullscreen)]
        self.init(
            root: root,
            states: Dictionary(overrides.flatMap { ids, state in ids.map { ($0, state) } }) { _, next in next },
            frozenFocus: frozenFocus,
            policy: policy,
        )
    }

    public init(
        root: TilingNode<WindowID>?,
        states: [WindowID: WindowTreeState],
        frozenFocus: WindowID? = nil,
        policy: TilingPolicy = .init(),
    ) {
        let normalized = root?.normalized(policy: policy)
        self.root = normalized
        self.states = Dictionary((normalized?.windowIDs ?? []).map { ($0, WindowTreeState.tiled) }) { _, next in next }
            .merging(states.filter { entry in entry.value != .tiled }) { _, next in next }
        self.frozenFocus = frozenFocus
        self.policy = policy
    }

    // --- [GEOMETRY]

    public static func smartSplitAxis(for rect: CGRect, cursor: CGPoint? = nil) -> LayoutAxis {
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
        return switch ((0.25...0.75).contains(nx) && (0.25...0.75).contains(ny), ny < nx, ny < (1 - nx)) {
            case (true, _, _): prefersStackCenter ? .centerStack : .centerSwap
            case (false, true, true): .split(edge: .minY)
            case (false, true, false): .split(edge: .maxX)
            case (false, false, false): .split(edge: .maxY)
            case (false, false, true): .split(edge: .minX)
        }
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
            hypot(lhs.rect.midX - origin.midX, lhs.rect.midY - origin.midY) + 1e-6
                < hypot(rhs.rect.midX - origin.midX, rhs.rect.midY - origin.midY)
        }?.id
    }

    // --- [TRANSITIONS]

    public func state(of id: WindowID) -> WindowTreeState? { states[id] }

    public func balancing() -> Self { replacingRoot(root?.balanced()) }

    public func togglingFloating(_ id: WindowID) -> Self {
        let next = states.filter { entry in entry.key != id }
        let updated = states[id] == .floating ? next : next.merging([id: .floating]) { _, value in value }
        return Self(root: root, states: updated, frozenFocus: frozenFocus, policy: policy)
    }

    public func inserting(_ id: WindowID, beside target: WindowID? = nil, axis: LayoutAxis = .horizontal, ratio: Double = 0.5) -> Self {
        replacingRoot(root?.inserting(id, beside: target, axis: axis, ratio: ratio) ?? .single(id))
    }

    public func removing(_ id: WindowID) -> Self {
        Self(
            root: root?.removing(id, policy: policy),
            states: states.filter { entry in entry.key != id },
            frozenFocus: frozenFocus == id ? nil : frozenFocus,
            policy: policy,
        )
    }

    public func swapping(_ first: WindowID, with second: WindowID) -> Self {
        replacingRoot(root?.swapping(first, with: second))
    }

    public func moving(_ id: WindowID, direction: DisplayDirection, in bounds: CGRect, gap: Double = 0) -> Self {
        neighbor(of: id, direction: direction, in: bounds, gap: gap).map { swapping(id, with: $0) } ?? self
    }

    public func promoting(_ id: WindowID) -> Self {
        guard let root, root.contains(id) else { return self }
        let leaf = TilingNode<WindowID>.single(id)
        return replacingRoot(
            root.removing(id, policy: policy).map { remaining in
                .split(axis: .horizontal, ratio: 0.5, first: leaf, second: remaining)
            } ?? leaf
        )
    }

    public func flattening(style: ContainerStyle = .tiles) -> Self {
        guard let root else { return self }
        let children = root.windowIDs.map(TilingNode<WindowID>.single)
        return replacingRoot(.container(style: style, weights: children.map { _ in 1 }, children: children, activeIndex: 0))
    }

    public func updatingSplitRatio(at path: [Int], ratio: Double) -> Self {
        replacingRoot(root?.updatingSplitRatio(at: path, ratio: ratio))
    }

    public func settingContainerStyle(_ style: ContainerStyle) -> Self {
        guard let root else { return self }
        return switch root {
            case .container(_, let weights, let children, let activeIndex):
                replacingRoot(.container(style: style, weights: weights, children: children, activeIndex: activeIndex))
            case .split, .leaf: flattening(style: style)
        }
    }

    // --- [STACKS_AND_DROPS]

    public func focusingMember(_ id: WindowID) -> Self {
        guard
            let edited = root?.editingMember(
                id,
                { leaf in
                    guard case .leaf(let members, let order, _) = leaf, let index = members.firstIndex(of: id) else { return nil }
                    return .leaf(members: members, mruOrder: [id] + order.filter { $0 != id }, activeIndex: index)
                },
            )
        else { return self }
        return replacingRoot(edited)
    }

    public func cyclingStack(containing id: WindowID, offset: Int) -> Self {
        guard case .leaf(let members, _, let index)? = root?.leaf(containing: id), !members.isEmpty else { return self }
        let next = ((index + offset % members.count) % members.count + members.count) % members.count
        return focusingMember(members[next])
    }

    public func stacking(_ id: WindowID, onto target: WindowID) -> Self {
        guard id != target, let root,
            case .leaf(let members, _, _)? = root.leaf(containing: target),
            !members.contains(id), members.count < policy.maxLeafMembers,
            let remainder = root.removing(id, policy: policy),
            let edited = remainder.editingMember(
                target,
                { leaf in
                    guard case .leaf(let members, let order, _) = leaf else { return nil }
                    return .leaf(members: members + [id], mruOrder: [id] + order, activeIndex: members.count)
                },
            )
        else { return self }
        return replacingRoot(edited, tiling: id)
    }

    public func unstacking(_ id: WindowID, axis: LayoutAxis = .horizontal) -> Self {
        guard case .leaf(let members, _, _)? = root?.leaf(containing: id),
            let target = members.first(where: { $0 != id })
        else { return self }
        return insertingSplit(id, beside: target, axis: axis)
    }

    public func insertingSplit(_ id: WindowID, beside target: WindowID, axis: LayoutAxis, beforeTarget: Bool = false) -> Self {
        guard id != target, let remainder = root?.removing(id, policy: policy),
            let edited = remainder.editingMember(
                target,
                { leaf in
                    beforeTarget
                        ? .split(axis: axis, ratio: 0.5, first: .single(id), second: leaf)
                        : .split(axis: axis, ratio: 0.5, first: leaf, second: .single(id))
                },
            )
        else { return self }
        return replacingRoot(edited, tiling: id)
    }

    public func applyingDrop(_ drop: DropZone, dragged id: WindowID, onto target: WindowID) -> Self {
        switch drop {
            case .centerSwap: swapping(id, with: target)
            case .centerStack: stacking(id, onto: target)
            case .split(let edge):
                insertingSplit(id, beside: target, axis: edge.axis, beforeTarget: edge == .minX || edge == .minY)
        }
    }

    private func replacingRoot(_ nextRoot: TilingNode<WindowID>?, tiling id: WindowID? = nil) -> Self {
        Self(root: nextRoot, states: states.filter { entry in entry.key != id }, frozenFocus: frozenFocus, policy: policy)
    }
}

extension TilingWorkspace: Codable where WindowID: Codable {
    private enum CodingKeys: String, CodingKey { case root, states, frozenFocus, policy }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            root: try fields.decodeIfPresent(TilingNode<WindowID>.self, forKey: .root),
            states: try fields.decode([WindowID: WindowTreeState].self, forKey: .states),
            frozenFocus: try fields.decodeIfPresent(WindowID.self, forKey: .frozenFocus),
            policy: try fields.decode(TilingPolicy.self, forKey: .policy),
        )
    }
}
