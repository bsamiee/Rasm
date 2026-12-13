internal import Algorithms
public import CoreGraphics
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public enum DropZone: Hashable, Codable, Sendable {
    // --- [CASES]

    case centerSwap
    case centerStack
    case split(edge: DisplayDirection)

    // --- [GEOMETRY]

    package static let centerHalfFraction = 0.25

    public init(at point: CGPoint, in rect: CGRect, center: Self = .centerSwap) {
        let (x, y) = ((point.x - rect.minX) / rect.width, (point.y - rect.minY) / rect.height)
        let inCenter = abs(x - 0.5) <= Self.centerHalfFraction && abs(y - 0.5) <= Self.centerHalfFraction
        self =
            switch (rect.width > 0 && rect.height > 0, inCenter, y < x, y < 1 - x) {
            case (false, _, _, _): .centerSwap
            case (true, true, _, _): center
            case (true, false, true, true): .split(edge: .up)
            case (true, false, true, false): .split(edge: .right)
            case (true, false, false, false): .split(edge: .down)
            case (true, false, false, true): .split(edge: .left)
            }
    }
}

extension LayoutAxis {
    public init(splitting rect: CGRect, at cursor: CGPoint? = nil) {
        let spread: (horizontal: CGFloat, vertical: CGFloat) =
            cursor.flatMap { point in rect.contains(point) ? point : nil }.map { point in
                (horizontal: abs(point.x - rect.midX) / max(1, rect.width), vertical: abs(point.y - rect.midY) / max(1, rect.height))
            } ?? (horizontal: rect.width, vertical: rect.height)
        self = spread.horizontal >= spread.vertical ? .horizontal : .vertical
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ContainerStyle: RawRepresentable, Hashable, Codable, Sendable, CaseIterable {
    // --- [PROPERTIES]

    public enum Kind: String, Hashable, Codable, Sendable, CaseIterable {
        case tiles
        case accordion
        case tabbed
        case stacked
    }

    public let kind: Kind
    public let axis: LayoutAxis
    public var rawValue: String { axis == .horizontal ? kind.rawValue : "v_" + kind.rawValue }

    // --- [INITIALIZATION]

    public static let tiles = Self(kind: .tiles)
    public static let accordion = Self(kind: .accordion)
    public static let tabbed = Self(kind: .tabbed)
    public static let stacked = Self(kind: .stacked)
    public static let allCases = Kind.allCases.flatMap { kind in [Self(kind: kind), Self(kind: kind, axis: .vertical)] }

    public init(kind: Kind, axis: LayoutAxis = .horizontal) { (self.kind, self.axis) = (kind, axis) }

    public init?(rawValue: String) {
        switch (rawValue.prefix(2), Kind(rawValue: rawValue), Kind(rawValue: String(rawValue.dropFirst(2)))) {
        case (_, let kind?, _), ("h_", nil, let kind?): self.init(kind: kind)
        case ("v_", nil, let kind?): self.init(kind: kind, axis: .vertical)
        case (_, nil, _): return nil
        }
    }
}

public indirect enum TilingNode<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [CASES]

    case split(axis: LayoutAxis, ratio: Double, first: Self, second: Self)
    case container(style: ContainerStyle, weights: [Double], children: [Self], activeIndex: Int)
    case leaf(members: [WindowID], mruOrder: [WindowID], activeIndex: Int)

    // --- [QUERIES]

    public var windowIDs: [WindowID] { nodes.flatMap(\.members) }

    public func contains(_ id: WindowID) -> Bool { nodes.contains { node in node.members.contains(id) } }

    public func axisWeight(for axis: LayoutAxis) -> Double { fold { (node: Self, extents: [CGSize]) -> CGSize in node.extent(extents) }[keyPath: axis.lanes.length] }

    fileprivate var activeWindow: WindowID? {
        switch self {
        case .leaf(let members, _, let active): members.indices.contains(active) ? members[active] : members.first
        case .container(_, _, let children, let active): (children.indices.contains(active) ? children[active] : children.first)?.activeWindow
        case .split(_, _, let first, let second): first.activeWindow ?? second.activeWindow
        }
    }

    package var backgroundTabs: [WindowID: WindowID] {
        switch self {
        case .container(let style, _, let children, let active) where style.kind == .tabbed && children.indices.contains(active):
            children[active].activeWindow.map { selected in
                Dictionary(
                    children.enumerated().flatMap { index, child in index == active ? Array(child.backgroundTabs) : child.windowIDs.map { id in (key: id, value: selected) } },
                    uniquingKeysWith: { first, _ in first })
            } ?? [:]
        case .container, .split: Dictionary(children.flatMap(\.backgroundTabs), uniquingKeysWith: { first, _ in first })
        case .leaf: [:]
        }
    }

    // --- [NORMALIZATION]

    public func normalized(removing id: WindowID? = nil, maxLeafMembers limit: Int = .max) -> Self? { retaining(maxLeafMembers: limit) { member in member != id } }

    fileprivate func retaining(maxLeafMembers limit: Int, where includes: (WindowID) -> Bool) -> Self? {
        fold { (node: Self, children: [Self?]) -> Self? in
            switch node {
            case .leaf(let members, let mruOrder, let activeIndex): Self.normalizedLeaf(members, mruOrder: mruOrder, activeIndex: activeIndex, retaining: includes, limit: limit)
            case .split(let axis, let ratio, _, _):
                switch (children[0], children[1]) {
                case (let first?, let second?): .split(axis: axis, ratio: Self.validRatio(ratio), first: first, second: second)
                case (let only?, nil), (nil, let only?): only
                case (nil, nil): nil
                }
            case .container(let style, let weights, _, let activeIndex): Self.normalizedContainer(style, weights: weights, children: children, activeIndex: activeIndex)
            }
        }
    }

    public func balanced() -> Self {
        fold { (node: Self, children: [(node: Self, extent: CGSize)]) -> (node: Self, extent: CGSize) in
            let extents = children.map(\.extent)
            let rebuilt: Self =
                switch node {
                case .leaf: node
                case .split(let axis, _, _, _):
                    .split(axis: axis, ratio: Self.fractions(extents.map { (extent: CGSize) -> Double in extent[keyPath: axis.lanes.length] })[0], first: children[0].node, second: children[1].node)
                case .container(let style, _, _, let activeIndex):
                    .container(style: style, weights: extents.map { (extent: CGSize) -> Double in extent[keyPath: style.axis.lanes.length] }, children: children.map(\.node), activeIndex: activeIndex)
                }
            return (node: rebuilt, extent: node.extent(extents))
        }.node
    }

    private static func normalizedLeaf(_ members: [WindowID], mruOrder: [WindowID], activeIndex: Int, retaining includes: (WindowID) -> Bool, limit: Int) -> Self? {
        let retained = Array(members.filter(includes).uniqued().prefix(limit))
        let allowed = Set(retained)
        let order = Array(chain(members.dropFirst(Swift.min(Swift.max(activeIndex, 0), max(0, members.count - 1))).prefix(1), chain(mruOrder, retained)).lazy.filter(allowed.contains).uniqued())
        return order.first.map { active in .leaf(members: retained, mruOrder: order, activeIndex: retained.firstIndex(of: active) ?? 0) }
    }

    private static func normalizedContainer(_ style: ContainerStyle, weights: [Double], children: [Self?], activeIndex: Int) -> Self? {
        let shares = validWeights(weights, count: children.count)
        let anchor = Swift.min(Swift.max(activeIndex, 0), max(0, children.count - 1))
        let survivors = children.indices.compactMap { index in children[index].map { node in (index: index, node: node, weight: shares[index]) } }
        let active = survivors.indices.min { lhs, rhs in abs(survivors[lhs].index - anchor) < abs(survivors[rhs].index - anchor) } ?? 0
        let parts = survivors.map { survivor -> (entries: [(Self, Double)], active: Int) in
            switch survivor.node {
            case .container(let nestedStyle, let weights, let nested, let inner) where style.kind == .tiles && nestedStyle == style:
                (entries: zip(nested, fractions(weights)).map { child, share in (child, max(.leastNonzeroMagnitude, survivor.weight * share)) }, active: inner)
            case .split, .container, .leaf: (entries: [(survivor.node, survivor.weight)], active: 0)
            }
        }
        return switch (style.kind, survivors.count) {
        case (_, 0): nil
        case (.tiles, 1): survivors[0].node
        case (.tiles, _), (.accordion, _), (.tabbed, _), (.stacked, _):
            container(style, parts.flatMap(\.entries), activeIndex: parts.prefix(active).reduce(0) { total, part in total + part.entries.count } + parts[active].active)
        }
    }

    // --- [LAYOUT]

    public func resolveFrames(in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24, minimumSize: CGSize = .zero) -> [WindowID: CGRect] {
        let constraints = minimumSize == .zero ? nil : sizing(for: minimumSize, gap: gap)
        let placements = sequence(state: [(node: self, rect: bounds, constraints: constraints)]) { pending in
            pending.popLast().map { item in
                let areas = item.node.childBounds(in: item.rect, gap: gap, accordionOffset: accordionOffset, constraints: item.constraints?.children)
                pending.append(contentsOf: zip(item.node.children, areas).enumerated().map { index, child in (node: child.0, rect: child.1, constraints: item.constraints?.children[index]) })
                return item
            }
        }
        let frames = placements.lazy.filter { item in item.rect.width > 0 && item.rect.height > 0 }.flatMap { item in item.node.members.lazy.map { id in (id, item.rect) } }
        return Dictionary(frames) { _, latest in latest }
    }

    public func splitBoundaryHit(at point: CGPoint, in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24) -> (path: [Int], axis: LayoutAxis, position: Double)? {
        divider(at: point, in: bounds, gap: gap, accordionOffset: accordionOffset).map { divider in (divider.path, divider.axis, divider.position) }
    }

    public struct Divider: Equatable, Sendable {
        public let path: [Int]
        public let axis: LayoutAxis
        public let position: Double
        let before: (node: TilingNode, bounds: CGRect, minimum: CGSize)
        let after: (node: TilingNode, bounds: CGRect, minimum: CGSize)

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path == rhs.path && lhs.axis == rhs.axis && lhs.position == rhs.position && lhs.before.node == rhs.before.node && lhs.before.bounds == rhs.before.bounds
                && lhs.before.minimum == rhs.before.minimum && lhs.after.node == rhs.after.node && lhs.after.bounds == rhs.after.bounds && lhs.after.minimum == rhs.after.minimum
        }

        public func edge(for id: WindowID) -> DisplayDirection? {
            switch (before.node.contains(id), after.node.contains(id)) {
            case (true, false): axis.lanes.edges.far
            case (false, true): axis.lanes.edges.near
            case (_, _): nil
            }
        }

        fileprivate func ratio(movingTo point: CGPoint, from origin: CGPoint) -> Double? {
            let direction = axis.lanes.edges.far
            let leading = before.bounds.facing(direction)
            let trailing = after.bounds.facing(direction)
            let length = Double(leading.width + trailing.width)
            let inset = Double(trailing.minX - leading.maxX) / 2
            let coordinate = position + Double(point.applying(direction.outward).x - origin.applying(direction.outward).x)
            let minBefore = min(Double(leading.width), before.minimum[keyPath: axis.lanes.length])
            let minAfter = min(Double(trailing.width), after.minimum[keyPath: axis.lanes.length])
            return length > 0 ? min(max(minBefore, coordinate - Double(leading.minX) - inset), length - minAfter) / length : nil
        }
    }

    public func divider(
        at point: CGPoint, in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24, minimumSize: CGSize = .zero, for window: WindowID? = nil, touching edge: DisplayDirection? = nil
    ) -> Divider? {
        let constraints = minimumSize == .zero ? nil : sizing(for: minimumSize, gap: gap)
        let visits = sequence(state: [(node: self, rect: bounds, path: [Int](), constraints: constraints)].filter { root in root.rect.contains(point) }) { pending in
            pending.popLast().map { item in
                let (children, areas) = (item.node.children, item.node.childBounds(in: item.rect, gap: gap, accordionOffset: accordionOffset, constraints: item.constraints?.children))
                pending.append(
                    contentsOf: children.indices.reversed().filter { index in areas[index].contains(point) }.map { index in
                        (node: children[index], rect: areas[index], path: item.path + [index], constraints: item.constraints?.children[index])
                    })
                return (item: item, areas: areas)
            }
        }
        return visits.flatMap { visit -> [(hit: Divider, distance: Double)] in
            visit.item.node.tilingAxis.flatMap { axis -> [(hit: Divider, distance: Double)]? in
                let forward = axis.lanes.edges.far
                let coordinate = Double(point.applying(forward.outward).x)
                let tolerance = min(12, Double(min(visit.item.rect.width, visit.item.rect.height)) / 10)
                let children = visit.item.node.children
                return visit.areas.adjacentPairs().enumerated().compactMap { boundary, pair in
                    let hit = Divider(
                        path: visit.item.path + [~boundary], axis: axis, position: Double(pair.0.facing(forward).maxX + pair.1.facing(forward).minX) / 2,
                        before: (children[boundary], pair.0, visit.item.constraints?.children[boundary].minimum ?? .zero),
                        after: (children[boundary + 1], pair.1, visit.item.constraints?.children[boundary + 1].minimum ?? .zero))
                    let distance = abs(coordinate - hit.position)
                    let matching = window.map { id in hit.edge(for: id).map { direction in edge == nil || direction == edge } ?? false } ?? (edge == nil || edge?.axis == axis)
                    return distance <= tolerance && matching ? (hit: hit, distance: distance) : nil
                }
            } ?? []
        }.min { lhs, rhs in (lhs.distance, -lhs.hit.path.count) < (rhs.distance, -rhs.hit.path.count) }?.hit
    }

    private func childBounds(in bounds: CGRect, gap: Double, accordionOffset: Double, constraints: [Sizing]?) -> [CGRect] {
        let branch: (style: ContainerStyle, weights: [Double], active: Int) =
            switch self {
            case .split(let axis, let ratio, _, _): (style: ContainerStyle(kind: .tiles, axis: axis), weights: [Self.validRatio(ratio), 1 - Self.validRatio(ratio)], active: 0)
            case .container(let style, let weights, let children, let activeIndex):
                (style: style, weights: Self.validWeights(weights, count: children.count), active: Swift.min(Swift.max(activeIndex, 0), max(0, children.count - 1)))
            case .leaf: (style: .stacked, weights: [], active: 0)
            }
        let forward = branch.style.axis.lanes.edges.far
        let along = bounds.facing(forward)
        let (origin, length) = (Double(along.minX), Double(along.width))
        let count = Double(branch.weights.count)
        let strip = min(max(0, accordionOffset), length / max(2, count * 2))
        let tiling: (shares: [Double], spacing: Double)? =
            switch branch.style.kind {
            case .tiles: (shares: branch.weights, spacing: min(max(0, gap), length / max(1, count - 1)))
            case .accordion: (shares: branch.weights.indices.map { index -> Double in index == branch.active ? length - strip * (count - 1) : strip }, spacing: 0)
            case .tabbed, .stacked: nil
            }
        return tiling.map { shares, spacing -> [CGRect] in
            let available = max(0, length - spacing * (count - 1))
            let minima = branch.style.kind == .tiles ? constraints?.map { child in max(0, Double(child.minimum[keyPath: branch.style.axis.lanes.length])) } ?? [] : []
            let leading: [Double] =
                switch (!minima.isEmpty, minima.reduce(0, +) <= available) {
                case (true, true): Array(zip(minima, shares).map { minimum, weight in AxisSolveRequest(min: minimum, weight: weight) }.spans(in: available, gap: 0).dropLast())
                case (_, _): Self.fractions(shares).dropLast().map { share in share * available }
                }
            let spans = leading + [max(0, available - leading.reduce(0, +))]
            return spans.stacked(from: origin, gap: spacing).map { start, span in CGRect(x: start, y: along.minY, width: span, height: along.height).facing(forward) }
        } ?? branch.weights.map { _ in bounds }
    }

    // --- [EDITS]

    public func inserting(_ id: WindowID, beside target: WindowID? = nil, axis: LayoutAxis = .horizontal, ratio: Double = 0.5) -> Self {
        let divide = { (leaf: Self) in Self.split(axis: axis, ratio: Self.clampedRatio(ratio), first: leaf, second: .single(id)) }
        return switch (contains(id), target.flatMap { target in editing(target, divide) }, self) {
        case (true, _, _): self
        case (false, let edited?, _): edited
        case (false, nil, .container(let style, let weights, let children, _)):
            .container(style: style, weights: Self.validWeights(weights, count: children.count) + [1], children: children + [.single(id)], activeIndex: children.count)
        case (false, nil, .split), (false, nil, .leaf): windowIDs.first.flatMap { anchor in editing(anchor, divide) } ?? .single(id)
        }
    }

    public func updatingSplitRatio(at path: [Int], ratio: Double) -> Self {
        let children = self.children
        return switch (self, path.first, path.count) {
        case (.split(let axis, _, let first, let second), .some(-1), 1): .split(axis: axis, ratio: Self.clampedRatio(ratio), first: first, second: second)
        case (.container(let style, let weights, _, let activeIndex), let boundary?, 1) where style.kind == .tiles && children.indices.dropLast().contains(~boundary):
            .container(
                style: style, weights: Self.resizing(Self.fractions(Self.validWeights(weights, count: children.count)), at: ~boundary, ratio: Self.clampedRatio(ratio)), children: children,
                activeIndex: activeIndex)
        case (_, let index?, _) where children.indices.contains(index): replacingChild(at: index, with: children[index].updatingSplitRatio(at: Array(path.dropFirst()), ratio: ratio))
        case (_, _, _): self
        }
    }

    fileprivate func updatingSplitRatio(between before: WindowID, and after: WindowID, along axis: LayoutAxis, ratio: Double) -> Self {
        let first = children.firstIndex { child in child.contains(before) }
        let second = children.firstIndex { child in child.contains(after) }
        return switch (self, first, second) {
        case (_, let a?, let b?) where a == b: replacingChild(at: a, with: children[a].updatingSplitRatio(between: before, and: after, along: axis, ratio: ratio))
        case (.split(let splitAxis, _, let lhs, let rhs), let a?, let b?) where a == 0 && b == 1 && splitAxis == axis: .split(axis: axis, ratio: Self.validRatio(ratio), first: lhs, second: rhs)
        case (.container(let style, let weights, let children, let active), let a?, let b?) where a < b && style == ContainerStyle(kind: .tiles, axis: axis):
            .container(
                style: style, weights: Self.resizing(Self.validWeights(weights, count: children.count), between: a, and: b, ratio: Self.validRatio(ratio)), children: children, activeIndex: active)
        case (_, _, _): self
        }
    }

    fileprivate func splitRatio(between before: WindowID, and after: WindowID, along axis: LayoutAxis) -> Double? {
        let first = children.firstIndex { child in child.contains(before) }
        let second = children.firstIndex { child in child.contains(after) }
        return switch (self, first, second) {
        case (_, let a?, let b?) where a == b: children[a].splitRatio(between: before, and: after, along: axis)
        case (.split(let direction, let ratio, _, _), let a?, let b?) where a == 0 && b == 1 && direction == axis: Self.validRatio(ratio)
        case (.container(let style, let weights, let children, _), let a?, let b?) where a < b && style == ContainerStyle(kind: .tiles, axis: axis):
            Self.fractions([Self.validWeights(weights, count: children.count)[a], Self.validWeights(weights, count: children.count)[b]]).first
        case (_, _, _): nil
        }
    }

    fileprivate func swapping(_ first: WindowID, with second: WindowID) -> Self {
        let swap = { (id: WindowID) in id == first ? second : id == second ? first : id }
        return contains(first) && contains(second)
            ? fold { (node: Self, children: [Self]) -> Self in
                switch node {
                case .leaf(let members, let mruOrder, let activeIndex): .leaf(members: members.map(swap), mruOrder: mruOrder.map(swap), activeIndex: activeIndex)
                case .split, .container: node.replacingChildren(children)
                }
            } : self
    }

    fileprivate func focusing(_ id: WindowID) -> Self {
        switch self {
        case .leaf(let members, let mruOrder, _): .leaf(members: members.contains(id) ? members : members + [id], mruOrder: mruOrder, activeIndex: members.firstIndex(of: id) ?? members.count)
        case .split, .container: self
        }
    }

    fileprivate func editing(_ id: WindowID, _ edit: (Self) -> Self) -> Self? {
        switch self {
        case .leaf(let members, _, _): members.contains(id) ? edit(self) : nil
        case .split, .container: children.enumerated().firstNonNil { index, child in child.editing(id, edit).map { edited in activating(index, with: edited, holding: id) } }
        }
    }

    fileprivate func styling(_ style: ContainerStyle, containing id: WindowID?) -> Self {
        switch (self, id.flatMap { target in children.firstIndex { child in child.contains(target) } }) {
        case (_, let index?) where !children[index].children.isEmpty: replacingChild(at: index, with: children[index].styling(style, containing: id))
        case (.split(_, let ratio, let first, let second), let active): .container(style: style, weights: [ratio, 1 - ratio], children: [first, second], activeIndex: active ?? 0)
        case (.container(_, let weights, let children, let active), let selected): .container(style: style, weights: weights, children: children, activeIndex: selected ?? active)
        case (.leaf, _): .container(style: style, weights: [1], children: [self], activeIndex: 0)
        }
    }

    private func activating(_ index: Int, with replacement: Self, holding target: WindowID) -> Self {
        switch (self, children[index], replacement) {
        case (.container(let style, let weights, let children, _), .leaf, .split(let axis, let ratio, let first, let second)) where style == ContainerStyle(kind: .tiles, axis: axis):
            Self.container(
                style,
                zip(children, Self.validWeights(weights, count: children.count)).enumerated().flatMap { offset, entry -> [(Self, Double)] in
                    offset == index ? [(first, max(.leastNonzeroMagnitude, entry.1 * ratio)), (second, max(.leastNonzeroMagnitude, entry.1 * (1 - ratio)))] : [entry]
                }, activeIndex: index + (first.contains(target) ? 1 : 0))
        case (.container(let style, let weights, let children, _), _, _):
            Self.container(
                style, zip(children, Self.validWeights(weights, count: children.count)).enumerated().map { offset, entry in offset == index ? (replacement, entry.1) : entry }, activeIndex: index)
        case (.split, _, _), (.leaf, _, _): replacingChild(at: index, with: replacement)
        }
    }

    // --- [TRAVERSAL]

    fileprivate static func single(_ id: WindowID) -> Self { .leaf(members: [id], mruOrder: [id], activeIndex: 0) }

    fileprivate func stack(holding id: WindowID) -> (members: [WindowID], activeIndex: Int)? { nodes.lazy.compactMap(\.stack).first { stack in stack.members.contains(id) } }

    private var stack: (members: [WindowID], activeIndex: Int)? {
        switch self {
        case .leaf(let members, _, let activeIndex): (members: members, activeIndex: activeIndex)
        case .split, .container: nil
        }
    }

    private var members: [WindowID] { stack?.members ?? [] }

    private var children: [Self] {
        switch self {
        case .split(_, _, let first, let second): [first, second]
        case .container(_, _, let children, _): children
        case .leaf: []
        }
    }

    private var tilingAxis: LayoutAxis? {
        switch self {
        case .split(let axis, _, _, _): axis
        case .container(let style, _, _, _) where style.kind == .tiles: style.axis
        case .container, .leaf: nil
        }
    }

    public func neighbor(of id: WindowID, direction: DisplayDirection, includingTabs: Bool = true) -> WindowID? {
        let branch = children.firstIndex { child in child.contains(id) }
        let axis: LayoutAxis? =
            switch self {
            case .container(let style, _, _, _) where style.kind == .accordion || (includingTabs && style.kind == .tabbed): style.axis
            case .container, .split, .leaf: tilingAxis
            }
        let step = direction == .left || direction == .up ? -1 : 1
        return branch.flatMap { index in
            children[index].neighbor(of: id, direction: direction, includingTabs: includingTabs)
                ?? (axis == direction.axis && children.indices.contains(index + step) ? children[index + step].entering(from: direction) : nil)
        }
    }

    private func entering(from direction: DisplayDirection) -> WindowID? {
        switch tilingAxis {
        case direction.axis: (direction == .right || direction == .down ? children.first : children.last)?.entering(from: direction)
        case .some, nil: activeWindow
        }
    }

    private var nodes: some Sequence<Self> {
        sequence(state: [self]) { pending in
            pending.popLast().map { node in
                pending.append(contentsOf: node.children.reversed())
                return node
            }
        }
    }

    private func fold<Value>(_ combine: (Self, [Value]) -> Value) -> Value { combine(self, children.map { child in child.fold(combine) }) }

    private func extent(_ extents: [CGSize]) -> CGSize {
        switch tilingAxis {
        case .horizontal: extents.reduce(CGSize.zero) { total, next in CGSize(width: total.width + next.width, height: max(total.height, next.height)) }
        case .vertical: extents.reduce(CGSize.zero) { total, next in CGSize(width: max(total.width, next.width), height: total.height + next.height) }
        case nil: members.isEmpty && extents.isEmpty ? .zero : CGSize(width: 1, height: 1)
        }
    }

    private struct Sizing {
        let minimum: CGSize
        let children: [Self]
    }

    public func requiredSize(perWindow window: CGSize, gap: Double = 0) -> CGSize { sizing(for: window, gap: gap).minimum }

    private func sizing(for window: CGSize, gap: Double) -> Sizing {
        fold { (node: Self, children: [Sizing]) -> Sizing in
            let sizes = children.map(\.minimum)
            let gaps = CGFloat(max(0, gap)) * CGFloat(max(0, sizes.count - 1))
            let minimum: CGSize =
                switch node.tilingAxis {
                case .horizontal: CGSize(width: sizes.map(\.width).reduce(gaps, +), height: sizes.map(\.height).max() ?? 0)
                case .vertical: CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).reduce(gaps, +))
                case nil where sizes.isEmpty: window
                case nil: CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).max() ?? 0)
                }
            return Sizing(minimum: minimum, children: children)
        }
    }

    private func replacingChildren(_ children: [Self]) -> Self {
        switch self {
        case .split(let axis, let ratio, _, _): .split(axis: axis, ratio: ratio, first: children[0], second: children[1])
        case .container(let style, let weights, _, let activeIndex): .container(style: style, weights: weights, children: children, activeIndex: activeIndex)
        case .leaf: self
        }
    }

    private func replacingChild(at index: Int, with replacement: Self) -> Self { replacingChildren(children.enumerated().map { offset, child in offset == index ? replacement : child }) }

    // --- [WEIGHTS]

    private static func container(_ style: ContainerStyle, _ entries: [(Self, Double)], activeIndex: Int) -> Self {
        .container(style: style, weights: entries.map(\.1), children: entries.map(\.0), activeIndex: activeIndex)
    }

    private static func validRatio(_ ratio: Double) -> Double { 0 < ratio && ratio < 1 ? ratio : clampedRatio(ratio) }

    private static func clampedRatio(_ ratio: Double) -> Double { ratio.isFinite ? Swift.min(Swift.max(ratio, 0.05), 0.95) : 0.5 }

    private static func validWeights(_ weights: [Double], count: Int) -> [Double] {
        weights.count == count ? weights.map { weight in weight.isFinite && weight > 0 ? weight : 1 } : Array(repeating: 1, count: count)
    }

    private static func fractions(_ weights: [Double]) -> [Double] {
        let largest = weights.max().flatMap { peak in peak > 0 ? peak : nil }
        let scaled = weights.map { weight in largest.map { peak in weight / peak } ?? 1 }
        let total = scaled.reduce(0, +)
        return scaled.map { share in share / total }
    }

    private static func resizing(_ shares: [Double], at boundary: Int, ratio: Double) -> [Double] { resizing(shares, between: boundary, and: boundary + 1, ratio: ratio) }

    private static func resizing(_ shares: [Double], between first: Int, and second: Int, ratio: Double) -> [Double] {
        let pair = shares[first] + shares[second]
        return shares.enumerated().map { index, share in
            switch index {
            case first: pair * ratio
            case second: pair * (1 - ratio)
            default: share
            }
        }
    }
}

extension TilingNode: Codable where WindowID: Codable {}

public struct TilingWorkspace<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public enum MemberState: String, Hashable, Codable, Sendable {
        case tiled
        case floating
        case fullscreen
        case minimized
        case hidden
    }

    public let root: TilingNode<WindowID>?
    public let maxLeafMembers: Int
    public let frozenFocus: WindowID?
    private let overrides: [WindowID: MemberState]

    public var floating: Set<WindowID> { Set(overrides.lazy.compactMap { $0.value == .floating ? $0.key : nil }) }

    public var states: [WindowID: MemberState] {
        Dictionary((root?.windowIDs ?? []).map { ($0, MemberState.tiled) }, uniquingKeysWith: { state, _ in state }).merging(overrides) { _, override in override }
    }

    // --- [INITIALIZATION]

    public init(root: TilingNode<WindowID>? = nil, floating: Set<WindowID> = [], maxLeafMembers: Int = 32, states: [WindowID: MemberState] = [:], frozenFocus: WindowID? = nil) {
        let limit = max(1, maxLeafMembers)
        self.root = root?.normalized(maxLeafMembers: limit)
        self.maxLeafMembers = limit
        self.frozenFocus = frozenFocus
        overrides = Dictionary(uniqueKeysWithValues: floating.map { ($0, MemberState.floating) }).merging(states) { _, state in state }.filter { _, state in state != .tiled }
    }

    // --- [QUERIES]

    public func contains(_ id: WindowID) -> Bool { state(of: id) != nil }

    public func state(of id: WindowID) -> MemberState? { overrides[id] ?? (root?.contains(id) == true ? .tiled : nil) }

    package func isFloating(_ id: WindowID) -> Bool { overrides[id] == .floating }

    public func inhabited(by isEligible: (WindowID) -> Bool) -> TilingNode<WindowID>? { root?.retaining(maxLeafMembers: maxLeafMembers) { id in overrides[id] == nil && isEligible(id) } }

    public func neighbor(of id: WindowID, direction: DisplayDirection, in bounds: CGRect, gap: Double = 0) -> WindowID? {
        inhabited { _ in true }.flatMap { tree in
            let frames = tree.resolveFrames(in: bounds, gap: gap)
            let hidden = tree.backgroundTabs
            return frames[id].flatMap { origin in
                let facing = origin.facing(direction)
                return tree.windowIDs.compactMap { candidate in frames[candidate].map { frame in (candidate, frame.facing(direction)) } }.filter { candidate in
                    hidden[candidate.0] == nil && candidate.1.midX > facing.midX + 0.5
                }.min { lhs, rhs in hypot(lhs.1.midX - facing.midX, lhs.1.midY - facing.midY) < hypot(rhs.1.midX - facing.midX, rhs.1.midY - facing.midY) }?.0
            }
        }
    }

    // --- [TRANSITIONS]

    public func balancing() -> Self { with(root: root?.balanced()) }

    public func togglingFloating(_ id: WindowID) -> Self { isFloating(id) ? inserting(id).settingState(.tiled, for: id) : settingState(.floating, for: id) }

    public func settingState(_ state: MemberState, for id: WindowID) -> Self {
        let mark = state == .tiled ? nil : state
        var updated = overrides
        updated[id] = mark
        return updated == overrides ? self : with(root: root, states: updated)
    }

    public func inserting(_ id: WindowID, beside target: WindowID? = nil, axis: LayoutAxis = .horizontal, ratio: Double = 0.5) -> Self {
        with(root: root?.inserting(id, beside: target, axis: axis, ratio: ratio) ?? .single(id))
    }

    public func removing(_ id: WindowID) -> Self {
        Self(
            root: root?.normalized(removing: id, maxLeafMembers: maxLeafMembers), maxLeafMembers: maxLeafMembers, states: overrides.filter { $0.key != id },
            frozenFocus: frozenFocus == id ? nil : frozenFocus)
    }

    public func swapping(_ id: WindowID, toward direction: DisplayDirection, in bounds: CGRect, gap: Double = 0) -> Self {
        neighbor(of: id, direction: direction, in: bounds, gap: gap).map { neighbor in applyingDrop(.centerSwap, dragged: id, onto: neighbor) } ?? self
    }

    public func promoting(_ id: WindowID) -> Self {
        switch root {
        case let root? where root.contains(id):
            with(root: root.normalized(removing: id).map { rest in TilingNode.split(axis: .horizontal, ratio: 0.5, first: .single(id), second: rest) } ?? .single(id))
        case .some, nil: self
        }
    }

    public func flattening(style: ContainerStyle = .tiles) -> Self {
        root.map { node in
            let ids = node.windowIDs
            return with(root: .container(style: style, weights: ids.map { _ in 1 }, children: ids.map(TilingNode<WindowID>.single), activeIndex: node.activeWindow.flatMap(ids.firstIndex(of:)) ?? 0))
        } ?? self
    }

    public func updatingSplitRatio(at path: [Int], ratio: Double) -> Self { with(root: root?.updatingSplitRatio(at: path, ratio: ratio)) }

    public func resizing(_ divider: TilingNode<WindowID>.Divider, to point: CGPoint, from origin: CGPoint) -> Self {
        switch (divider.before.node.activeWindow, divider.after.node.activeWindow, divider.ratio(movingTo: point, from: origin)) {
        case (let first?, let second?, let ratio?): with(root: root?.updatingSplitRatio(between: first, and: second, along: divider.axis, ratio: ratio))
        case (_, _, _): self
        }
    }

    package func restoring(_ divider: TilingNode<WindowID>.Divider, from original: Self) -> Self {
        switch (divider.before.node.activeWindow, divider.after.node.activeWindow) {
        case (let first?, let second?):
            original.root?.splitRatio(between: first, and: second, along: divider.axis).map { ratio in
                with(root: root?.updatingSplitRatio(between: first, and: second, along: divider.axis, ratio: ratio))
            } ?? self
        case (_, _): self
        }
    }

    public func settingContainerStyle(_ style: ContainerStyle, containing member: WindowID? = nil) -> Self { with(root: root?.styling(style, containing: member)) }

    // --- [STACKS_AND_DROPS]

    public enum DropOutcome: Equatable, Sendable {
        case changed(TilingWorkspace)
        case unchanged
        case refused(Refusal)

        public enum Refusal: Equatable, Sendable {
            case unavailableTarget
            case unavailableSource
            case stackCapacity
        }
    }

    public func focusingMember(_ id: WindowID) -> Self { root?.editing(id) { leaf in leaf.focusing(id) }.map { edited in with(root: edited) } ?? self }

    public func cyclingStack(containing id: WindowID, offset: Int) -> Self {
        root?.stack(holding: id).map { stack in focusingMember(stack.members[(stack.activeIndex + offset % stack.members.count + stack.members.count) % stack.members.count]) } ?? self
    }

    public func unstacking(_ id: WindowID, toward edge: DisplayDirection = .right) -> Self {
        root?.stack(holding: id)?.members.first { member in member != id }.map { other in applyingDrop(.split(edge: edge), dragged: id, onto: other) } ?? self
    }

    public func applyingDrop(_ drop: DropZone, dragged id: WindowID, onto target: WindowID) -> Self {
        switch dropping(drop, dragged: id, onto: target) {
        case .changed(let workspace): workspace
        case .unchanged, .refused: self
        }
    }

    public func dropping(_ drop: DropZone, dragged id: WindowID, onto target: WindowID) -> DropOutcome {
        let members = root?.stack(holding: target)?.members
        let edited: Self
        switch (drop, members, state(of: id), id == target) {
        case (_, nil, _, _): return .refused(.unavailableTarget)
        case (_, _, _, _) where overrides[target] != nil: return .refused(.unavailableTarget)
        case (_, _, .hidden, _), (_, _, .minimized, _), (_, _, .fullscreen, _), (_, _, nil, _): return .refused(.unavailableSource)
        case (_, _, _, true): return .unchanged
        case (.centerSwap, _, .floating, _): return .refused(.unavailableSource)
        case (.centerSwap, _, _, _): edited = with(root: root?.swapping(id, with: target))
        case (.centerStack, let members?, _, _) where members.contains(id): return .unchanged
        case (.centerStack, let members?, _, _) where members.count >= maxLeafMembers: return .refused(.stackCapacity)
        case (.centerStack, _, _, _): edited = relocating(id, beside: target) { leaf in leaf.focusing(id) }
        case (.split(let edge), _, _, _):
            edited = relocating(id, beside: target) { leaf in
                switch edge {
                case .left, .up: .split(axis: edge.axis, ratio: 0.5, first: .single(id), second: leaf)
                case .right, .down: .split(axis: edge.axis, ratio: 0.5, first: leaf, second: .single(id))
                }
            }
        }
        return edited == self ? .unchanged : .changed(edited.focusingMember(id))
    }

    private func relocating(_ id: WindowID, beside target: WindowID, _ edit: (TilingNode<WindowID>) -> TilingNode<WindowID>) -> Self {
        root?.normalized(removing: id)?.editing(target, edit).map { edited in with(root: edited, states: overrides.filter { $0.key != id }) } ?? self
    }

    private func with(root next: TilingNode<WindowID>?, states: [WindowID: MemberState]? = nil) -> Self {
        Self(root: next, maxLeafMembers: maxLeafMembers, states: states ?? overrides, frozenFocus: frozenFocus)
    }
}

extension TilingWorkspace: Codable where WindowID: Codable {
    private enum CodingKeys: String, CodingKey {
        case root
        case states
        case frozenFocus
        case maxLeafMembers
        case floating
        case policy
    }

    private struct Policy: Decodable { let maxLeafMembers: Int }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        let maxLeafMembers =
            switch try fields.decodeField(forKey: .maxLeafMembers, as: Int?.self) {
            case let stated?: stated
            case nil: try fields.decodeField(forKey: .policy, as: Policy?.self)?.maxLeafMembers ?? 32
            }
        try self.init(
            root: fields.decodeField(forKey: .root), floating: fields.decodeField(forKey: .floating, as: Set<WindowID>?.self) ?? [], maxLeafMembers: maxLeafMembers,
            states: fields.decodeField(forKey: .states, as: [WindowID: MemberState]?.self) ?? [:], frozenFocus: fields.decodeField(forKey: .frozenFocus))
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeField(root, forKey: .root)
        try fields.encodeField(overrides, forKey: .states)
        try fields.encodeField(frozenFocus, forKey: .frozenFocus)
        try fields.encodeField(maxLeafMembers, forKey: .maxLeafMembers)
    }
}
