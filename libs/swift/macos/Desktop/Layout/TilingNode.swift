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
    public private(set) var members: OrderedSet<WindowID>
    public private(set) var recent: OrderedSet<WindowID>

    public init(_ members: some Sequence<WindowID>, recent: [WindowID] = []) {
        let members = OrderedSet(members)
        (self.members, self.recent) = (members, OrderedSet(chain(recent.filter(members.contains), members)))
    }

    public var active: WindowID? { recent.first }

    package consuming func focusing(_ id: WindowID) -> Self {
        members.append(id)
        let index = recent.insert(id, at: 0).index
        recent.moveSubrange(index...index, to: 0)
        return self
    }

    package func member(offsetBy offset: Int) -> WindowID? {
        active.flatMap(members.firstIndex(of:)).map { index in
            let count = members.count
            return members[(index + offset % count + count) % count]
        }
    }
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
        func tabs(of node: Self, behind active: WindowID?) -> [(WindowID, WindowID)] {
            switch node {
            case .stack(let stack): return active.map { foreground in stack.members.map { ($0, foreground) } } ?? []
            case .container(let container):
                let front = active ?? (container.arrangement.style?.kind == .tabbed ? node.activeWindow : nil)
                return container.children.indexed().flatMap { index, child in tabs(of: child.node, behind: index == container.activeIndex ? active : front) }
            }
        }
        return Dictionary(tabs(of: self, behind: nil)) { first, _ in first }
    }

    public static func split(axis: LayoutAxis, ratio: Double = 0.5, first: Self, second: Self, activeIndex: Int = 0) -> Self {
        let share = splitRatio(ratio)
        return .container(Container(.split(axis), children: [.init(first, weight: share), .init(second, weight: 1 - share)], activeIndex: activeIndex))
    }

    static func splitRatio(_ ratio: Double, minimum: Double? = nil) -> Double {
        let limit = min(max(0, minimum ?? 0.01), 0.5)
        return min(max(ratio, limit), 1 - limit)
    }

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
            let kept = stack.members.filter(includes).prefix(max(0, limit))
            return kept.isEmpty ? nil : kept.count == stack.members.count ? self : .stack(TileStack(kept, recent: stack.recent.elements))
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

    func adjusting(_ divider: Divider, from original: Self, to ratio: Double? = nil) -> Self {
        func sides(in node: Self) -> (Container, Int, Int)? {
            if case .container(let parent) = node, let before = parent.index(holding: divider.before), let after = parent.index(holding: divider.after),
                before == after || before < after && parent.arrangement.tiledAxis == divider.axis
            {
                (parent, before, after)
            } else {
                nil
            }
        }
        switch (sides(in: self), ratio) {
        case (nil, _): return self
        case ((let current, let before, let after)?, _) where before == after:
            let next = current.children[before].node.adjusting(divider, from: original, to: ratio)
            return current.rebuilt { index, child in index == before ? .init(next, weight: child.weight) : child }
        case ((let current, let before, let after)?, let ratio?):
            let (left, right) = (current.children[before], current.children[after])
            let unit = (left.weight + right.weight).isFinite ? 1.0 : 0.25
            let (leading, trailing) = (left.weight * unit, right.weight * unit)
            let start = left.node.portion(of: divider.before, among: divider.members)
            let end = right.node.portion(of: divider.after, among: divider.members)
            let delta = trailing * end.share * ratio - leading * start.share * (1 - ratio)
            return current.rebuilt { index, child in
                switch index {
                case before: .init(start.growing(delta / leading), weight: max(.leastNormalMagnitude, leading + delta))
                case after: .init(end.growing(-delta / trailing), weight: max(.leastNormalMagnitude, trailing - delta))
                default: unit == 1 ? child : .init(child.node, weight: max(.leastNormalMagnitude, child.weight * unit))
                }
            }
        case ((let current, let before, let after)?, nil):
            switch sides(in: original) {
            case nil: return self
            case (let saved, let first, let second)? where first == second: return adjusting(divider, from: saved.children[first].node)
            case (let saved, let first, let second)?:
                let (left, right) = (saved.children[first], saved.children[second])
                let weights = (left.weight + right.weight).isFinite ? nil : saved.weights
                return current.rebuilt { index, child in
                    switch index {
                    case before: child.node.restoring(divider.before, among: divider.members, from: left)
                    case after: child.node.restoring(divider.after, among: divider.members, from: right)
                    default: .init(child.node, weight: weights?[Set(child.node.windowIDs)] ?? child.weight)
                    }
                }
            }
        }
    }

    private func branch(holding side: Set<WindowID>, among members: Set<WindowID>) -> (Container, Int)? {
        switch self {
        case .container(let parent) where members.intersection(windowIDs) != side: parent.index(holding: side).map { (parent, $0) }
        default: nil
        }
    }

    private func restoring(_ side: Set<WindowID>, among members: Set<WindowID>, from original: Container.Child) -> Container.Child {
        switch (branch(holding: side, among: members), original.node.branch(holding: side, among: members)) {
        case ((let current, let held)?, (let saved, let prior)?) where current.arrangement == saved.arrangement:
            let weights = saved.weights
            let restored = current.rebuilt { index, child in
                index == held ? child.node.restoring(side, among: members, from: saved.children[prior]) : .init(child.node, weight: weights[Set(child.node.windowIDs)] ?? child.weight)
            }
            return .init(restored, weight: original.weight)
        default: return .init(self, weight: original.weight)
        }
    }

    private func portion(of side: Set<WindowID>, among members: Set<WindowID>) -> (share: Double, growing: (Double) -> Self) {
        branch(holding: side, among: members).map { container, held -> (Double, (Double) -> Self) in
            let next = container.children[held].node.portion(of: side, among: members)
            let active = container.children.map { child in members.isDisjoint(with: child.node.windowIDs) ? 0 : child.weight }
            let shares = active.distributing(1)
            func growing(by change: Double) -> Self {
                let delta = max(-shares[held], change)
                let nested = next.growing(delta == 0 ? 0 : delta / shares[held])
                let sum = active.reduce(0, +)
                let unit = sum.isFinite ? 1 : active.max() ?? 1
                let total = sum.isFinite ? sum : active.reduce(0) { total, weight in total + weight / unit }
                return container.rebuilt { index, child in
                    let weight = child.weight / unit
                    let edited =
                        switch index {
                        case held where !delta.isFinite: total
                        case held where delta != 0 && delta > -1: total * ((shares[held] + delta) / (1 + delta))
                        case _ where shares[index] > 0 && delta > -1: weight / (1 + delta)
                        default: weight
                        }
                    return .init(index == held ? nested : child.node, weight: max(.leastNormalMagnitude, edited))
                }
            }
            return (shares[held] * next.share, growing)
        } ?? (1, { _ in self })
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
        let edited = Self(arrangement, children: children, activeIndex: index)
        return switch node {
        case .container(let nested) where arrangement.style?.kind == .tiles && nested.arrangement.tiledAxis == arrangement.axis: edited.joined()
        default: edited
        }
    }

    fileprivate var weights: [Set<WindowID>: Double] { Dictionary(children.lazy.map { (Set($0.node.windowIDs), $0.weight) }) { first, _ in first } }
    fileprivate func index(holding side: Set<WindowID>) -> Int? { children.firstIndex { child in side.isSubset(of: child.node.windowIDs) } }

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
