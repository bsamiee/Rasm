internal import Algorithms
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

    var tiledAxis: LayoutAxis? {
        switch style?.kind {
        case nil, .tiles: axis
        case .accordion, .tabbed, .stacked: nil
        }
    }

    func steps(toward direction: Direction, includingTabs: Bool) -> Bool {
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

extension TileStack: Codable where WindowID: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fields.decode([WindowID].self, forKey: .members), recent: fields.decode(forKey: .recent))
    }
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

    case stack(TileStack<WindowID>)
    case container(Container)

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

    public static func split(axis: LayoutAxis, ratio: Double = 0.5, first: Self, second: Self, activeIndex: Int = 0) -> Self {
        let share = splitRatio(ratio)
        return .container(Container(.split(axis), children: [.init(first, weight: share), .init(second, weight: 1 - share)], activeIndex: activeIndex))
    }

    static func splitRatio(_ ratio: Double) -> Double { min(max(ratio, 0.01), 0.99) }

    public func stack(holding id: WindowID) -> TileStack<WindowID>? {
        switch self {
        case .stack(let stack): stack.members.contains(id) ? stack : nil
        case .container(let container): container.children.firstNonNil { child in child.node.stack(holding: id) }
        }
    }

    public func contains(_ id: WindowID) -> Bool { stack(holding: id) != nil }

    // --- [NAVIGATION]

    public func neighbor(of id: WindowID, toward direction: Direction, includingTabs: Bool = true) -> WindowID? {
        switch self {
        case .stack: nil
        case .container(let container):
            container.children.firstIndex { child in child.node.contains(id) }.flatMap { index in
                let next = container.arrangement.steps(toward: direction, includingTabs: includingTabs) ? index + direction.sign : -1
                return container.children[index].node.neighbor(of: id, toward: direction, includingTabs: includingTabs) ?? container.children.element(at: next)?.node.entered(toward: direction)
            }
        }
    }

    private func entered(toward direction: Direction) -> WindowID? {
        switch self {
        case .container(let container) where container.arrangement.tiledAxis == direction.axis:
            (direction.sign > 0 ? container.children.first : container.children.last)?.node.entered(toward: direction)
        case .container, .stack: activeWindow
        }
    }

    // --- [EDITING]

    public func retaining(stackLimit limit: Int = .max, where includes: (WindowID) -> Bool = { _ in true }) -> Self? { pruned(to: limit, where: includes)?.joined() }

    private func pruned(to limit: Int, where includes: (WindowID) -> Bool) -> Self? {
        switch self {
        case .stack(let stack):
            let retained = TileStack(stack.members.filter(includes).prefix(max(0, limit)), recent: stack.recent.elements)
            return retained.members.isEmpty ? nil : .stack(retained)
        case .container(let container):
            let kept = container.children.indexed().compactMap { index, child in
                child.node.pruned(to: limit, where: includes).map { node in (distance: abs(index - container.activeIndex), child: Container.Child(node, weight: child.weight)) }
            }
            let active = kept.indices.min { first, second in kept[first].distance < kept[second].distance }
            return kept.count == 1 && container.arrangement.tiledAxis != nil
                ? kept[0].child.node : active.map { active in .container(Container(container.arrangement, children: kept.map(\.child), activeIndex: active)) }
        }
    }

    fileprivate func joined() -> Self {
        switch self {
        case .stack: self
        case .container(let container): .container(container.joined())
        }
    }

    func swapping(_ first: WindowID, with second: WindowID) -> Self {
        let swap = { (id: WindowID) in id == first ? second : id == second ? first : id }
        return switch self {
        case .stack(let stack): .stack(TileStack(stack.members.map(swap), recent: stack.recent.map(swap)))
        case .container(let container): container.rebuilt { _, child in .init(child.node.swapping(first, with: second), weight: child.weight) }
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

    func resizing(_ divider: Divider, to ratio: Double) -> Self { reweighed(Dictionary(uniqueKeysWithValues: edits(of: divider, to: ratio).map { edit in (edit.path, edit.edited) })) }

    func restoring(_ divider: Divider, from original: Self) -> Self {
        let current = edits(of: divider, to: 0.5)
        let stored = Dictionary(uniqueKeysWithValues: original.edits(of: divider, to: 0.5).map { edit in (edit.path, edit.stored) })
        return current.isEmpty || current.contains { edit in stored[edit.path] == nil } ? self : reweighed(stored)
    }

    private func edits(of divider: Divider, to ratio: Double, at path: [Int] = []) -> [(path: [Int], stored: Double, edited: Double)] {
        switch self {
        case .stack: return []
        case .container(let container):
            let children = container.children
            switch (container.index(holding: divider.before), container.index(holding: divider.after)) {
            case (let before?, let after?) where before == after: return children[before].node.edits(of: divider, to: ratio, at: path + [before])
            case (let before?, let after?) where before < after && container.arrangement.tiledAxis == divider.axis:
                let unit = (children[before].weight + children[after].weight).isFinite ? 1 : 0.25
                let (leading, trailing) = (children[before].weight * unit, children[after].weight * unit)
                let held = leading * children[before].node.share(of: divider.before, among: divider.members)
                let change = (held + trailing * children[after].node.share(of: divider.after, among: divider.members)) * ratio - held
                let changes = [before: change, after: -change]
                let edited = children.indexed().filter { index, _ in unit < 1 || changes[index] != nil }.map { index, child in
                    (path: path + [index], stored: child.weight, edited: child.weight * unit + (changes[index] ?? 0))
                }
                return edited + children[before].node.growing(divider.before, by: change / leading, among: divider.members, at: path + [before])
                    + children[after].node.growing(divider.after, by: -change / trailing, among: divider.members, at: path + [after])
            case (_, _): return []
            }
        }
    }

    private func share(of side: Set<WindowID>, among members: Set<WindowID>) -> Double {
        switch self {
        case .container(let container) where members.intersection(windowIDs) != side:
            container.index(holding: side).map { held in container.shares(among: members)[held] * container.children[held].node.share(of: side, among: members) } ?? 1
        case .container, .stack: 1
        }
    }

    private func growing(_ side: Set<WindowID>, by change: Double, among members: Set<WindowID>, at path: [Int]) -> [(path: [Int], stored: Double, edited: Double)] {
        switch self {
        case .container(let container) where members.intersection(windowIDs) != side:
            let shares = container.shares(among: members)
            return container.index(holding: side).map { held in
                let delta = max(-shares[held], change)
                let gain = delta == 0 ? 0 : delta / shares[held]
                let active = container.children.indices.lazy.filter { index in index == held || shares[index] > 0 }.map { index in container.children[index].weight }
                let sum = active.reduce(0, +)
                let unit = sum.isFinite ? 1 : active.max() ?? 1
                let total = sum.isFinite ? sum : active.reduce(0) { total, weight in total + weight / unit }
                return container.children.indexed().map { index, child in
                    let weight = child.weight / unit
                    let edited =
                        switch index {
                        case held where !delta.isFinite: total
                        case held where delta != 0 && delta > -1: total * ((shares[held] + delta) / (1 + delta))
                        case _ where shares[index] > 0 && delta > -1: weight / (1 + delta)
                        default: weight
                        }
                    return (path: path + [index], stored: child.weight, edited: edited)
                } + container.children[held].node.growing(side, by: gain, among: members, at: path + [held])
            } ?? []
        case .container, .stack: return []
        }
    }

    private func reweighed(_ weights: [[Int]: Double], at path: [Int] = []) -> Self {
        switch self {
        case .stack: self
        case .container(let container):
            container.rebuilt { index, child in
                .init(child.node.reweighed(weights, at: path + [index]), weight: weights[path + [index]].map { weight in max(.leastNormalMagnitude, weight) } ?? child.weight)
            }
        }
    }
}

extension TilingNode: Codable where WindowID: Codable {}

extension TilingNode.Container: Codable where WindowID: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let children = try fields.decode([Child].self, forKey: .children)
        try DecodingError.require(!children.isEmpty, .dataCorruptedError(forKey: .children, in: fields, debugDescription: "A container needs a child"))
        try self.init(fields.decode(forKey: .arrangement), children: children, activeIndex: fields.decode(forKey: .activeIndex))
    }
}

extension TilingNode.Container.Child: Codable where WindowID: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fields.decode(forKey: .node), weight: fields.decode(forKey: .weight))
    }
}

extension TilingNode.Container {
    func appending(_ node: TilingNode<WindowID>) -> Self {
        let largest = children.lazy.map(\.weight).max() ?? 1
        let mean = children.reduce(0) { total, child in total + child.weight / largest / Double(children.count) }
        return Self(arrangement, children: children + [Child(node, weight: min(1, mean) * largest)], activeIndex: children.count)
    }

    func rebuilt(_ transform: (Int, Child) -> Child) -> TilingNode<WindowID> {
        .container(Self(arrangement, children: children.indexed().map { index, child in transform(index, child) }, activeIndex: activeIndex))
    }

    fileprivate func replacing(_ index: Int, with node: TilingNode<WindowID>) -> Self {
        var children = children
        children[index] = Child(node, weight: children[index].weight)
        return Self(arrangement, children: children, activeIndex: index).joined()
    }

    fileprivate func index(holding side: Set<WindowID>) -> Int? { children.firstIndex { child in side.isSubset(of: child.node.windowIDs) } }
    fileprivate func shares(among members: Set<WindowID>) -> [Double] { children.map { child in members.isDisjoint(with: child.node.windowIDs) ? 0 : child.weight }.distributing(1) }

    fileprivate func joined() -> Self {
        var run: [Child] = []
        let active = append(to: &run, joining: arrangement.style?.kind == .tiles ? arrangement.axis : nil, weights: children.map(\.weight))
        return Self(arrangement, children: run, activeIndex: active)
    }

    private func append(to run: inout [Child], joining axis: LayoutAxis?, weights: [Double]) -> Int {
        let positions = zip(children, weights).map { child, weight -> Int in
            switch child.node {
            case .container(let nested) where axis != nil && nested.arrangement.tiledAxis == axis:
                return nested.append(to: &run, joining: axis, weights: nested.children.map(\.weight).distributing(weight))
            case .container, .stack:
                run.append(Child(child.node.joined(), weight: weight))
                return run.endIndex - 1
            }
        }
        return positions.element(at: activeIndex) ?? 0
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
