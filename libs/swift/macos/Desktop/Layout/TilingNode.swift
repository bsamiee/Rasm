internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit
public import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ContainerStyle: RawRepresentable, Hashable, Codable, Sendable, CaseIterable {
    public enum Kind: String, Hashable, Codable, Sendable, CaseIterable {
        case tiles
        case accordion
        case tabbed
        case stacked
    }

    public static let tiles = Self(kind: .tiles)
    public static let accordion = Self(kind: .accordion)
    public static let tabbed = Self(kind: .tabbed)
    public static let stacked = Self(kind: .stacked)
    public static let allCases = product(Kind.allCases, LayoutAxis.allCases).map { kind, axis in Self(kind: kind, axis: axis) }

    public let kind: Kind
    @Init(default: LayoutAxis.horizontal) public let axis: LayoutAxis

    public init?(rawValue: String) {
        switch ContainerArrangement(rawValue: rawValue) {
        case .styled(let style)?: self = style
        case .split?, nil: return nil
        }
    }

    public var rawValue: String { axis.token + kind.rawValue }
}

public enum ContainerArrangement: RawRepresentable, Hashable, Codable, Sendable {
    case split(LayoutAxis)
    case styled(ContainerStyle)

    public init?(rawValue: String) {
        let (axis, name) = LayoutAxis.naming(rawValue)
        switch (name, ContainerStyle.Kind(rawValue: name)) {
        case (_, let kind?): self = .styled(ContainerStyle(kind: kind, axis: axis))
        case ("split", nil): self = .split(axis)
        case (_, nil): return nil
        }
    }

    public var rawValue: String {
        switch self {
        case .split(let axis): axis.token + "split"
        case .styled(let style): style.rawValue
        }
    }

    public var axis: LayoutAxis {
        switch self {
        case .split(let axis): axis
        case .styled(let style): style.axis
        }
    }

    public var style: ContainerStyle? {
        switch self {
        case .split: nil
        case .styled(let style): style
        }
    }

    fileprivate var tiledAxis: LayoutAxis? {
        switch style?.kind {
        case nil, .tiles: axis
        case .accordion, .tabbed, .stacked: nil
        }
    }

    fileprivate func steps(toward direction: Direction, includingTabs: Bool) -> Bool {
        switch style?.kind {
        case nil, .tiles, .accordion: axis == direction.axis
        case .tabbed: includingTabs && axis == direction.axis
        case .stacked: false
        }
    }
}

public struct TileStack<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public let members: OrderedSet<WindowID>
    public let recent: OrderedSet<WindowID>

    public init(_ members: some Sequence<WindowID>, recent: [WindowID] = []) {
        let members = OrderedSet(members)
        (self.members, self.recent) = (members, OrderedSet(chain(recent.filter(members.contains), members)))
    }

    public var active: WindowID? { recent.first }

    func focusing(_ id: WindowID) -> Self { Self(chain(members, [id]), recent: [id] + recent) }
}

public enum TilingNode<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public struct Container: Hashable, Sendable {
        public struct Child: Hashable, Sendable {
            public let node: TilingNode
            public let weight: Double

            public init(_ node: TilingNode, weight: Double = 1) { (self.node, self.weight) = (node, weight.isFinite && weight > 0 ? weight : 1) }
        }

        private enum CodingKeys: String, CodingKey {
            case arrangement = "style"
            case children
            case activeIndex
        }

        public let arrangement: ContainerArrangement
        public let children: [Child]
        public let activeIndex: Int

        public init(_ arrangement: ContainerArrangement, children: [Child], activeIndex: Int = 0) {
            (self.arrangement, self.children, self.activeIndex) = (arrangement, children, min(max(activeIndex, 0), max(0, children.count - 1)))
        }
    }

    public struct Divider: Hashable, Sendable {
        public let axis: LayoutAxis
        fileprivate let before: TilePlacement<WindowID>
        fileprivate let after: TilePlacement<WindowID>

        public var position: Double {
            let edges = axis.lanes.edges
            return Double(before.bounds[keyPath: edges.far.coordinate] + after.bounds[keyPath: edges.near.coordinate]) / 2
        }

        public func edge(for id: WindowID) -> Direction? {
            switch (before.node.contains(id), after.node.contains(id)) {
            case (true, false): axis.lanes.edges.far
            case (false, true): axis.lanes.edges.near
            case (_, _): nil
            }
        }

        fileprivate func distance(to point: CGPoint?, for window: WindowID?, touching edge: Direction?, windowFrame: CGRect?) -> Double? {
            let (near, far) = axis.lanes.edges
            switch (window, edge) {
            case (_, let edge?) where edge.axis != axis: return nil
            case (nil, _): return point.map { abs(Double($0.applying(far.outward).x) - position) } ?? 0
            case (let id?, _):
                let border: (side: Direction, frame: CGRect)? =
                    switch (before.frame(of: id, touching: far), after.frame(of: id, touching: near)) {
                    case (let frame?, nil) where edge == nil || edge == far: (far, frame)
                    case (nil, let frame?) where edge == nil || edge == near: (near, frame)
                    default: nil
                    }
                return border.map { side, projected in
                    let span = (windowFrame ?? projected).facing(side)
                    return point.map { point in
                        let cursor = point.applying(side.outward)
                        return Double(max(abs(cursor.x - span.maxX), span.minY - cursor.y, cursor.y - span.maxY))
                    } ?? 0
                }
            }
        }

        func ratio(movingTo point: CGPoint, from origin: CGPoint) -> Double {
            let forward = axis.lanes.edges.far
            let (leading, trailing) = (before.bounds.facing(forward).width, after.bounds.facing(forward).width)
            let travel = point.applying(forward.outward).x - origin.applying(forward.outward).x
            let least = (min(leading, before.minimum[keyPath: axis.lanes.length]), min(trailing, after.minimum[keyPath: axis.lanes.length]))
            return Double(min(max(least.0, leading + travel), leading + trailing - least.1) / (leading + trailing))
        }
    }

    case stack(TileStack<WindowID>)
    case container(Container)

    public static func split(axis: LayoutAxis, ratio: Double = 0.5, first: Self, second: Self, activeIndex: Int = 0) -> Self {
        let share = splitRatio(ratio)
        return .container(Container(.split(axis), children: [.init(first, weight: share), .init(second, weight: 1 - share)], activeIndex: activeIndex))
    }

    static func splitRatio(_ ratio: Double) -> Double { min(max(ratio, 0.01), 0.99) }

    // --- [LOOKUPS]

    public var windowIDs: [WindowID] {
        switch self {
        case .stack(let stack): Array(stack.members)
        case .container(let container): container.children.flatMap(\.node.windowIDs)
        }
    }

    public var activeWindow: WindowID? {
        switch self {
        case .stack(let stack): stack.active
        case .container(let container): container.children.element(at: container.activeIndex)?.node.activeWindow
        }
    }

    public var backgroundTabs: [WindowID: WindowID] {
        func tabs(of node: Self) -> [(WindowID, WindowID)] {
            switch node {
            case .stack: return []
            case .container(let container):
                let foreground = container.arrangement.style?.kind == .tabbed ? node.activeWindow : nil
                return container.children.indexed().flatMap { index, child in
                    switch foreground {
                    case let active? where index != container.activeIndex: child.node.windowIDs.map { ($0, active) }
                    default: tabs(of: child.node)
                    }
                }
            }
        }
        return Dictionary(tabs(of: self)) { first, _ in first }
    }

    public func stack(holding id: WindowID) -> TileStack<WindowID>? {
        switch self {
        case .stack(let stack): stack.members.contains(id) ? stack : nil
        case .container(let container): container.children.firstNonNil { child in child.node.stack(holding: id) }
        }
    }

    public func contains(_ id: WindowID) -> Bool { stack(holding: id) != nil }

    public func neighbor(of id: WindowID, toward direction: Direction, includingTabs: Bool = true) -> WindowID? {
        switch self {
        case .stack: nil
        case .container(let container):
            container.children.firstIndex { child in child.node.contains(id) }.flatMap { index in
                let next = container.arrangement.steps(toward: direction, includingTabs: includingTabs) ? index + direction.step.dx + direction.step.dy : -1
                return container.children[index].node.neighbor(of: id, toward: direction, includingTabs: includingTabs) ?? container.children.element(at: next)?.node.entered(toward: direction)
            }
        }
    }

    private func entered(toward direction: Direction) -> WindowID? {
        switch self {
        case .container(let container) where container.arrangement.tiledAxis == direction.axis:
            (direction == direction.axis.lanes.edges.far ? container.children.first : container.children.last)?.node.entered(toward: direction)
        case .container, .stack: activeWindow
        }
    }

    // --- [LAYOUT]

    public func frames(in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24, minimumSize: CGSize = .zero) -> [WindowID: CGRect] {
        let placements = TilePlacement(self, window: minimumSize, gap: gap).filling(bounds, gap: gap, accordionOffset: accordionOffset).all
        let frames = placements.lazy.flatMap { placement in placement.members.map { id in (id, placement.bounds) } }
        return Dictionary(frames) { _, latest in latest }
    }

    public func divider(
        at point: CGPoint? = nil, in bounds: CGRect, gap: Double = 0, accordionOffset: Double = 24, minimumSize: CGSize = .zero, tolerance: Double = 12, for window: WindowID? = nil,
        touching edge: Direction? = nil, windowFrame: CGRect? = nil, reachFraction: Double = 0.1
    ) -> Divider? {
        let layout = TilePlacement(self, window: minimumSize, gap: gap).filling(bounds, gap: gap, accordionOffset: accordionOffset)
        let candidates = layout.all.lazy.filter { placement in window != nil || point.map(placement.bounds.contains) ?? true }.flatMap { placement in
            let reach = Double(min(placement.bounds.width, placement.bounds.height)) * reachFraction
            return placement.dividers.compactMap { divider -> (divider: Divider, distance: Double)? in
                switch divider.distance(to: point, for: window, touching: edge, windowFrame: windowFrame) {
                case let distance? where distance <= tolerance && (window != nil || distance <= reach): (divider, distance)
                default: nil
                }
            }
        }
        let nearest: (divider: Divider, distance: Double)? = candidates.reduce(nil) { best, candidate in (best?.distance ?? .infinity) < candidate.distance ? best : candidate }
        return nearest?.divider
    }

    public func requiredSize(perWindow window: CGSize, gap: Double = 0) -> CGSize { TilePlacement(self, window: window, gap: gap).minimum }

    // --- [EDITING]

    public func retaining(stackLimit limit: Int = .max, where includes: (WindowID) -> Bool = { _ in true }) -> Self? {
        switch self {
        case .stack(let stack):
            let retained = TileStack(stack.members.filter(includes).prefix(max(0, limit)), recent: stack.recent.elements)
            return retained.members.isEmpty ? nil : .stack(retained)
        case .container(let container): return container.retaining { node in node.retaining(stackLimit: limit, where: includes) }
        }
    }

    func balanced() -> Self { TilePlacement(self, window: CGSize(width: 1, height: 1), gap: 0).balanced }

    func swapping(_ first: WindowID, with second: WindowID) -> Self {
        let swap = { (id: WindowID) in id == first ? second : id == second ? first : id }
        return switch self {
        case .stack(let stack): .stack(TileStack(stack.members.map(swap), recent: stack.recent.map(swap)))
        case .container(let container):
            .container(
                Container(
                    container.arrangement, children: container.children.map { child in .init(child.node.swapping(first, with: second), weight: child.weight) }, activeIndex: container.activeIndex))
        }
    }

    func editing(_ id: WindowID, _ edit: (TileStack<WindowID>) -> Self) -> Self? {
        switch self {
        case .stack(let stack): stack.members.contains(id) ? edit(stack) : nil
        case .container(let container):
            container.children.enumerated().firstNonNil { index, child in child.node.editing(id, edit).map { edited in .container(container.replacing(index, with: edited)) } }
        }
    }

    func styling(_ style: ContainerStyle, containing id: WindowID?) -> Self {
        switch self {
        case .stack: .container(Container(.styled(style), children: [.init(self)]))
        case .container(let container):
            switch id.flatMap({ id in container.children.lazy.map(\.node).indexed().first { _, node in node.contains(id) } }) {
            case (let index, .container)?: .container(container.replacing(index, with: container.children[index].node.styling(style, containing: id)))
            case let holding: .container(Container(.styled(style), children: container.children, activeIndex: holding?.index ?? container.activeIndex))
            }
        }
    }

    // --- [DIVIDERS]

    func ratio(of divider: Divider) -> Double? {
        switch self {
        case .stack: nil
        case .container(let container):
            switch container.sides(of: divider) {
            case (let before, let after)? where before == after: container.children[before].node.ratio(of: divider)
            case (let before, let after)? where before < after && container.arrangement.tiledAxis == divider.axis:
                container.children[before].weight / (container.children[before].weight + container.children[after].weight)
            case .some, nil: nil
            }
        }
    }

    func resizing(_ divider: Divider, to ratio: Double) -> Self {
        switch self {
        case .stack: return self
        case .container(let container):
            switch container.sides(of: divider) {
            case (let before, let after)? where before == after: return .container(container.replacing(before, with: container.children[before].node.resizing(divider, to: ratio)))
            case (let before, let after)? where before < after && container.arrangement.tiledAxis == divider.axis:
                let total = container.children[before].weight + container.children[after].weight
                var children = container.children
                children[before] = .init(children[before].node, weight: total * ratio)
                children[after] = .init(children[after].node, weight: total * (1 - ratio))
                return .container(Container(container.arrangement, children: children, activeIndex: container.activeIndex))
            case .some, nil: return self
            }
        }
    }
}

extension TileStack: Codable where WindowID: Codable {}
extension TilingNode: Codable where WindowID: Codable {}
extension TilingNode.Container: Codable where WindowID: Codable {}
extension TilingNode.Container.Child: Codable where WindowID: Codable {}

private struct TilePlacement<WindowID: Hashable & Sendable>: Hashable, Sendable {
    let node: TilingNode<WindowID>
    let minimum: CGSize
    private(set) var bounds = CGRect.zero
    private(set) var children: [Self]

    init(_ node: TilingNode<WindowID>, window: CGSize, gap: Double) {
        self.node = node
        switch node {
        case .stack: (minimum, children) = (window, [])
        case .container(let container):
            let measured = container.children.map { child in Self(child.node, window: window, gap: gap) }
            let extent = { (axis: LayoutAxis) -> CGFloat in
                let lengths = measured.lazy.map { child in child.minimum[keyPath: axis.lanes.length] }
                return container.arrangement.tiledAxis == axis ? lengths.reduce(CGFloat(max(0, gap)) * CGFloat(max(0, lengths.count - 1)), +) : lengths.max() ?? 0
            }
            (minimum, children) = (CGSize(width: extent(.horizontal), height: extent(.vertical)), measured)
        }
    }

    var all: some Sequence<Self> {
        sequence(state: [self]) { pending in
            pending.popLast().map { placement in
                pending.append(contentsOf: placement.children.reversed())
                return placement
            }
        }
    }

    var members: OrderedSet<WindowID> {
        switch node {
        case .stack(let stack) where !bounds.isEmpty: stack.members
        case .stack, .container: []
        }
    }

    func frame(of id: WindowID, touching edge: Direction) -> CGRect? {
        let visible = children.lazy.filter { !$0.bounds.isEmpty }
        return switch node {
        case .stack where members.contains(id): bounds
        case .stack: nil
        case .container(let container) where container.arrangement.steps(toward: edge, includingTabs: false):
            (edge == edge.axis.lanes.edges.far ? visible.last : visible.first)?.frame(of: id, touching: edge)
        case .container: visible.firstNonNil { child in child.frame(of: id, touching: edge) }
        }
    }

    var dividers: [TilingNode<WindowID>.Divider] {
        switch node {
        case .stack: []
        case .container(let container): container.arrangement.tiledAxis.map { axis in children.adjacentPairs().map { before, after in .init(axis: axis, before: before, after: after) } } ?? []
        }
    }

    var balanced: TilingNode<WindowID> {
        switch node {
        case .stack: node
        case .container(let container):
            .container(
                .init(
                    container.arrangement, children: children.map { child in .init(child.balanced, weight: child.minimum[keyPath: container.arrangement.axis.lanes.length]) },
                    activeIndex: container.activeIndex))
        }
    }

    consuming func filling(_ bounds: CGRect, gap: Double, accordionOffset: Double) -> Self {
        let areas: [CGRect] =
            switch node {
            case .stack: []
            case .container(let container): container.areas(in: bounds, gap: gap, accordionOffset: accordionOffset, minima: children.map(\.minimum))
            }
        self.bounds = bounds
        children = zip(children, areas).map { child, area in child.filling(area, gap: gap, accordionOffset: accordionOffset) }
        return self
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayoutAxis {
    fileprivate var token: String { self == .vertical ? "v_" : "" }

    fileprivate static func naming(_ text: String) -> (axis: Self, name: String) {
        switch text.prefix(2) {
        case "v_": (.vertical, String(text.dropFirst(2)))
        case "h_": (.horizontal, String(text.dropFirst(2)))
        default: (.horizontal, text)
        }
    }
}

extension TilingNode.Container {
    fileprivate func replacing(_ index: Int, with node: TilingNode<WindowID>) -> Self {
        var children = children
        children[index] = Child(node, weight: children[index].weight)
        let edited = Self(arrangement, children: children, activeIndex: index)
        return switch node {
        case .container(let nested) where arrangement.style?.kind == .tiles && nested.arrangement.tiledAxis == arrangement.axis: edited.joined()
        case .container, .stack: edited
        }
    }

    fileprivate func sides(of divider: TilingNode<WindowID>.Divider) -> (before: Int, after: Int)? {
        let side = { (placement: TilePlacement<WindowID>) in placement.node.activeWindow.flatMap { id in children.firstIndex { child in child.node.contains(id) } } }
        return side(divider.before).flatMap { before in side(divider.after).map { after in (before, after) } }
    }

    fileprivate func retaining(_ transform: (TilingNode<WindowID>) -> TilingNode<WindowID>?) -> TilingNode<WindowID>? {
        let survivors = children.enumerated().compactMap { index, child in transform(child.node).map { node in (index: index, child: Child(node, weight: child.weight)) } }
        let active = survivors.indices.min { lhs, rhs in abs(survivors[lhs].index - activeIndex) < abs(survivors[rhs].index - activeIndex) } ?? 0
        switch (survivors.count, arrangement.tiledAxis) {
        case (0, _): return nil
        case (1, .some): return survivors[0].child.node
        case (_, _):
            let container = Self(arrangement, children: survivors.map(\.child), activeIndex: active)
            return .container(arrangement.style?.kind == .tiles ? container.joined() : container)
        }
    }

    private func joined() -> Self {
        let parts = children.map { child -> Self in
            switch child.node {
            case .container(let nested) where nested.arrangement.tiledAxis == arrangement.axis:
                let run = nested.joined()
                let total = run.children.reduce(0) { total, part in total + part.weight }
                return Self(arrangement, children: run.children.map { part in Child(part.node, weight: child.weight * part.weight / total) }, activeIndex: run.activeIndex)
            case .container, .stack: return Self(arrangement, children: [child])
            }
        }
        return Self(arrangement, children: parts.flatMap(\.children), activeIndex: parts.prefix(activeIndex).reduce(0) { total, part in total + part.children.count } + parts[activeIndex].activeIndex)
    }

    fileprivate func areas(in bounds: CGRect, gap: Double, accordionOffset: Double, minima: [CGSize]) -> [CGRect] {
        let forward = arrangement.axis.lanes.edges.far
        let along = bounds.facing(forward)
        let (length, last) = (Double(along.width), Double(max(0, children.count - 1)))
        let spacing = min(max(0, gap), length / max(1, last))
        let strip = min(max(0, accordionOffset), length / max(2, (last + 1) * 2))
        let least = minima.map { minimum in Double(minimum[keyPath: arrangement.axis.lanes.length]) }
        let fits = least.reduce(spacing * last, +) <= length
        let tracks: [(start: Double, length: Double)]? =
            switch arrangement.style?.kind {
            case nil, .tiles:
                zip(children, least).map { child, minimum in SpanConstraint(min: fits ? minimum : 0, weight: child.weight) }.spans(in: length, gap: spacing).stacked(from: along.minX, gap: spacing)
            case .accordion: children.indices.map { index in index == activeIndex ? length - strip * last : strip }.stacked(from: along.minX)
            case .tabbed, .stacked: nil
            }
        return tracks.map { tracks in
            tracks.indexed().map { index, track in
                let end = index == tracks.indices.last ? along.maxX : track.start + track.length
                return CGRect(x: track.start, y: along.minY, width: max(0, end - track.start), height: along.height).facing(forward)
            }
        } ?? children.map { _ in bounds }
    }
}
