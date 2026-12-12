internal import Algorithms
public import CoreGraphics
internal import Errors

// --- [TYPES] ---------------------------------------------------------------------------

public enum DropZone: Hashable, Codable, Sendable {
    // --- [CASES]

    case centerSwap
    case centerStack
    case split(edge: DisplayDirection)

    // --- [GEOMETRY]

    public init(at point: CGPoint, in rect: CGRect, center: Self = .centerSwap) {
        let (x, y) = ((point.x - rect.minX) / rect.width, (point.y - rect.minY) / rect.height)
        self =
            switch (rect.width > 0 && rect.height > 0, (0.25...0.75).contains(x) && (0.25...0.75).contains(y), y < x, y < 1 - x) {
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

    public enum Kind: String, Hashable, Codable, Sendable, CaseIterable { case tiles, accordion, tabbed, stacked }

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

    // --- [NORMALIZATION]

    public func normalized(removing id: WindowID? = nil, maxLeafMembers limit: Int = .max) -> Self? {
        fold { (node: Self, children: [Self?]) -> Self? in
            switch node {
            case .leaf(let members, let mruOrder, let activeIndex): Self.normalizedLeaf(members, mruOrder: mruOrder, activeIndex: activeIndex, removing: id, limit: limit)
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

    private static func normalizedLeaf(_ members: [WindowID], mruOrder: [WindowID], activeIndex: Int, removing id: WindowID?, limit: Int) -> Self? {
        let retained = Array(members.lazy.filter { member in member != id }.uniqued().prefix(limit))
        let allowed = Set(retained)
        let order = Array(chain(members.dropFirst(activeIndex.clamped(to: 0...max(0, members.count - 1))).prefix(1), chain(mruOrder, retained)).lazy.filter(allowed.contains).uniqued())
        return order.first.map { active in .leaf(members: retained, mruOrder: order, activeIndex: retained.firstIndex(of: active) ?? 0) }
    }

    private static func normalizedContainer(_ style: ContainerStyle, weights: [Double], children: [Self?], activeIndex: Int) -> Self? {
        let shares = validWeights(weights, count: children.count)
        let anchor = activeIndex.clamped(to: 0...max(0, children.count - 1))
        let survivors = children.indices.compactMap { index in children[index].map { node in (index: index, node: node, weight: shares[index]) } }
        let active = survivors.indices.min { lhs, rhs in abs(survivors[lhs].index - anchor) < abs(survivors[rhs].index - anchor) } ?? 0
        let parts = survivors.map { survivor -> (entries: [(Self, Double)], active: Int) in
            switch survivor.node {
            case .container(style, let weights, let nested, let inner) where style.kind == .tiles:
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

    public func resolveFrames(in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24) -> [WindowID: CGRect] {
        let placements = sequence(state: [(node: self, rect: bounds)]) { pending in
            pending.popLast().map { item in
                pending.append(contentsOf: zip(item.node.children, item.node.childBounds(in: item.rect, gap: gap, accordionOffset: accordionOffset)).map { node, rect in (node: node, rect: rect) })
                return item
            }
        }
        let frames = placements.lazy.filter { item in item.rect.width > 0 && item.rect.height > 0 }.flatMap { item in item.node.members.lazy.map { id in (id, item.rect) } }
        return Dictionary(frames) { _, latest in latest }
    }

    public func splitBoundaryHit(at point: CGPoint, in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24) -> (path: [Int], axis: LayoutAxis, position: Double)? {
        let visits = sequence(state: [(node: self, rect: bounds, path: [Int]())].filter { root in root.rect.contains(point) }) { pending in
            pending.popLast().map { item in
                let (children, areas) = (item.node.children, item.node.childBounds(in: item.rect, gap: gap, accordionOffset: accordionOffset))
                pending.append(
                    contentsOf: children.indices.reversed().filter { index in areas[index].contains(point) }.map { index in (node: children[index], rect: areas[index], path: item.path + [index]) })
                return (item: item, areas: areas)
            }
        }
        return visits.firstNonNil { visit -> (path: [Int], axis: LayoutAxis, position: Double)? in
            visit.item.node.tilingAxis.flatMap { axis -> (path: [Int], axis: LayoutAxis, position: Double)? in
                let forward = axis.lanes.edges.far
                let coordinate = Double(point.applying(forward.outward).x)
                let tolerance = min(12, Double(min(visit.item.rect.width, visit.item.rect.height)) / 10)
                let nearest = visit.areas.adjacentPairs().enumerated().map { boundary, pair -> (path: [Int], axis: LayoutAxis, position: Double) in
                    (path: visit.item.path + [~boundary], axis: axis, position: Double(pair.0.facing(forward).maxX + pair.1.facing(forward).minX) / 2)
                }.min { lhs, rhs in abs(coordinate - lhs.position) < abs(coordinate - rhs.position) }
                return nearest.flatMap { hit in abs(coordinate - hit.position) <= tolerance ? hit : nil }
            }
        }
    }

    private func childBounds(in bounds: CGRect, gap: Double, accordionOffset: Double) -> [CGRect] {
        let branch: (style: ContainerStyle, weights: [Double], active: Int) =
            switch self {
            case .split(let axis, let ratio, _, _): (style: ContainerStyle(kind: .tiles, axis: axis), weights: [Self.validRatio(ratio), 1 - Self.validRatio(ratio)], active: 0)
            case .container(let style, let weights, let children, let activeIndex):
                (style: style, weights: Self.validWeights(weights, count: children.count), active: activeIndex.clamped(to: 0...max(0, children.count - 1)))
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
            let leading = Self.fractions(shares).dropLast().map { share in share * available }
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

    private func activating(_ index: Int, with replacement: Self, holding target: WindowID) -> Self {
        switch (self, children[index], replacement) {
        case let (.container(style, weights, children, _), .leaf, .split(axis, ratio, first, second)) where style == ContainerStyle(kind: .tiles, axis: axis):
            Self.container(
                style,
                zip(children, Self.validWeights(weights, count: children.count)).enumerated().flatMap { offset, entry -> [(Self, Double)] in
                    offset == index ? [(first, max(.leastNonzeroMagnitude, entry.1 * ratio)), (second, max(.leastNonzeroMagnitude, entry.1 * (1 - ratio)))] : [entry]
                }, activeIndex: index + (first.contains(target) ? 1 : 0))
        case let (.container(style, weights, children, _), _, _):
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

    private static func clampedRatio(_ ratio: Double) -> Double { ratio.isFinite ? ratio.clamped(to: 0.05...0.95) : 0.5 }

    private static func validWeights(_ weights: [Double], count: Int) -> [Double] {
        weights.count == count ? weights.map { weight in weight.isFinite && weight > 0 ? weight : 1 } : Array(repeating: 1, count: count)
    }

    private static func fractions(_ weights: [Double]) -> [Double] {
        let largest = weights.max().flatMap { peak in peak > 0 ? peak : nil }
        let scaled = weights.map { weight in largest.map { peak in weight / peak } ?? 1 }
        let total = scaled.reduce(0, +)
        return scaled.map { share in share / total }
    }

    private static func resizing(_ shares: [Double], at boundary: Int, ratio: Double) -> [Double] {
        let pair = shares[boundary] + shares[boundary + 1]
        return Array(shares.prefix(boundary)) + [pair * ratio, pair * (1 - ratio)] + shares.dropFirst(boundary + 2)
    }
}

extension TilingNode: Codable where WindowID: Codable {}

public struct TilingWorkspace<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public let root: TilingNode<WindowID>?
    public let floating: Set<WindowID>
    public let maxLeafMembers: Int

    // --- [INITIALIZATION]

    public init(root: TilingNode<WindowID>? = nil, floating: Set<WindowID> = [], maxLeafMembers: Int = 32) {
        let limit = max(1, maxLeafMembers)
        (self.root, self.floating, self.maxLeafMembers) = (root?.normalized(maxLeafMembers: limit), floating, limit)
    }

    // --- [QUERIES]

    public func contains(_ id: WindowID) -> Bool { floating.contains(id) || root?.contains(id) == true }

    public func neighbor(of id: WindowID, direction: DisplayDirection, in bounds: CGRect, gap: Double = 0) -> WindowID? {
        let frames = root?.resolveFrames(in: bounds, gap: gap) ?? [:]
        return frames[id].flatMap { origin -> WindowID? in
            let ahead = origin.facing(direction).midX + 0.5
            let candidates = (root?.windowIDs ?? []).compactMap { candidate in frames[candidate].map { rect in (id: candidate, rect: rect) } }
            return candidates.filter { candidate in candidate.rect.facing(direction).midX > ahead }.min { lhs, rhs in
                hypot(lhs.rect.midX - origin.midX, lhs.rect.midY - origin.midY) + 1e-6 < hypot(rhs.rect.midX - origin.midX, rhs.rect.midY - origin.midY)
            }?.id
        }
    }

    // --- [TRANSITIONS]

    public func balancing() -> Self { with(root: root?.balanced()) }

    public func togglingFloating(_ id: WindowID) -> Self { with(root: root, floating: floating.symmetricDifference([id])) }

    public func inserting(_ id: WindowID, beside target: WindowID? = nil, axis: LayoutAxis = .horizontal, ratio: Double = 0.5) -> Self {
        with(root: root?.inserting(id, beside: target, axis: axis, ratio: ratio) ?? .single(id))
    }

    public func removing(_ id: WindowID) -> Self { with(root: root?.normalized(removing: id), floating: floating.subtracting([id])) }

    public func moving(_ id: WindowID, direction: DisplayDirection, in bounds: CGRect, gap: Double = 0) -> Self {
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
        root.map(\.windowIDs).map { ids in with(root: .container(style: style, weights: ids.map { _ in 1 }, children: ids.map(TilingNode<WindowID>.single), activeIndex: 0)) } ?? self
    }

    public func updatingSplitRatio(at path: [Int], ratio: Double) -> Self { with(root: root?.updatingSplitRatio(at: path, ratio: ratio)) }

    public func settingContainerStyle(_ style: ContainerStyle) -> Self {
        switch root {
        case .container(_, let weights, let children, let activeIndex): with(root: .container(style: style, weights: weights, children: children, activeIndex: activeIndex))
        case .split, .leaf, nil: flattening(style: style)
        }
    }

    // --- [STACKS_AND_DROPS]

    public func focusingMember(_ id: WindowID) -> Self { root?.editing(id) { leaf in leaf.focusing(id) }.map { edited in with(root: edited) } ?? self }

    public func cyclingStack(containing id: WindowID, offset: Int) -> Self {
        root?.stack(holding: id).map { stack in focusingMember(stack.members[(stack.activeIndex + offset % stack.members.count + stack.members.count) % stack.members.count]) } ?? self
    }

    public func unstacking(_ id: WindowID, toward edge: DisplayDirection = .right) -> Self {
        root?.stack(holding: id)?.members.first { member in member != id }.map { other in applyingDrop(.split(edge: edge), dragged: id, onto: other) } ?? self
    }

    public func applyingDrop(_ drop: DropZone, dragged id: WindowID, onto target: WindowID) -> Self {
        switch (drop, root?.stack(holding: target)?.members) {
        case (_, nil): self
        case (.centerSwap, _): with(root: root?.swapping(id, with: target))
        case (.centerStack, let members?) where members.contains(id) || members.count >= maxLeafMembers: self
        case (.centerStack, _): relocating(id, beside: target) { leaf in leaf.focusing(id) }
        case (.split, _) where id == target: self
        case (.split(let edge), _):
            relocating(id, beside: target) { leaf in
                switch edge {
                case .left, .up: .split(axis: edge.axis, ratio: 0.5, first: .single(id), second: leaf)
                case .right, .down: .split(axis: edge.axis, ratio: 0.5, first: leaf, second: .single(id))
                }
            }
        }
    }

    private func relocating(_ id: WindowID, beside target: WindowID, _ edit: (TilingNode<WindowID>) -> TilingNode<WindowID>) -> Self {
        root?.normalized(removing: id)?.editing(target, edit).map { edited in with(root: edited, floating: floating.subtracting([id])) } ?? self
    }

    private func with(root next: TilingNode<WindowID>?, floating marks: Set<WindowID>? = nil) -> Self { Self(root: next, floating: marks ?? floating, maxLeafMembers: maxLeafMembers) }
}

extension TilingWorkspace: Codable where WindowID: Codable {
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            root: try fields.decodeIfPresent(TilingNode<WindowID>.self, forKey: .root), floating: try fields.decode(Set<WindowID>.self, forKey: .floating),
            maxLeafMembers: try fields.decode(Int.self, forKey: .maxLeafMembers))
    }
}
