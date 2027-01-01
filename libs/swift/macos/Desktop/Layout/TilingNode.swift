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
        (self.members, self.recent) = (members, recent.isEmpty ? members : OrderedSet(chain(recent.lazy.filter(members.contains), members)))
    }

    public var active: WindowID? { recent.first }

    func retaining(upTo limit: Int = .max, where includes: (WindowID) -> Bool) -> Self? {
        let kept = members.filter(includes).prefix(limit)
        return kept.isEmpty ? nil : kept.count == members.count ? self : Self(kept, recent: recent.elements)
    }

    public consuming func focusing(_ id: WindowID) -> Self {
        members.append(id)
        let index = recent.insert(id, at: 0).index
        recent.moveSubrange(index...index, to: 0)
        return self
    }

    public consuming func removing(_ id: WindowID) -> Self? {
        switch members.firstIndex(of: id) {
        case nil: return members.isEmpty ? nil : self
        case .some where members.count == 1: return nil
        case let index?:
            let selected = active == id
            members.remove(at: index)
            recent.remove(id)
            let next = members[min(index, members.count - 1)]
            return selected ? focusing(next) : self
        }
    }

    public func member(offsetBy offset: Int) -> WindowID? {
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
        func append(_ node: Self, to ids: inout [WindowID]) {
            switch node {
            case .stack(let stack): ids.append(contentsOf: stack.members)
            case .container(let container): container.children.forEach { child in append(child.node, to: &ids) }
            }
        }
        var ids: [WindowID] = []
        append(self, to: &ids)
        return ids
    }

    public var activeWindow: WindowID? {
        switch self {
        case .stack(let stack): stack.active
        case .container(let container): container.children.element(at: container.activeIndex)?.node.activeWindow
        }
    }

    public var backgroundTabs: [WindowID: WindowID] {
        var tabs: [WindowID: WindowID] = [:]
        func collect(_ node: Self, behind active: WindowID?) {
            switch (node, active) {
            case (.stack(let stack), let foreground?): tabs.merge(stack.members.lazy.map { ($0, foreground) }) { first, _ in first }
            case (.stack, nil): break
            case (.container(let container), _):
                let front = active ?? (container.arrangement.style?.kind == .tabbed ? node.activeWindow : nil)
                container.children.indexed().forEach { index, child in collect(child.node, behind: index == container.activeIndex ? active : front) }
            }
        }
        collect(self, behind: nil)
        return tabs
    }

    public static func split(axis: LayoutAxis, ratio: Double = 0.5, first: Self, second: Self, activeIndex: Int = 0) -> Self {
        let share = splitRatio(ratio)
        return .container(Container(.split(axis), children: [.init(first, weight: share), .init(second, weight: 1 - share)], activeIndex: activeIndex))
    }

    static func splitRatio(_ ratio: Double, minimum: Double? = nil) -> Double {
        let limit = min(max(0, minimum ?? 0.01), 0.5)
        return min(max(ratio, limit), 1 - limit)
    }

    private func locating<Value>(_ id: WindowID, at stack: (TileStack<WindowID>) -> Value, ascending: (Container, Int, Value) -> Value) -> Value? {
        switch self {
        case .stack(let leaf): leaf.members.contains(id) ? stack(leaf) : nil
        case .container(let container):
            container.children.indexed().firstNonNil { index, child in child.node.locating(id, at: stack, ascending: ascending).map { value in ascending(container, index, value) } }
        }
    }

    public func stack(holding id: WindowID) -> TileStack<WindowID>? { locating(id, at: \.self) { _, _, stack in stack } }

    public func contains(_ id: WindowID) -> Bool { stack(holding: id) != nil }

    // --- [NAVIGATION] ------------------------------------------------------------------

    public func neighbor(of id: WindowID, toward direction: Direction, includingTabs: Bool = true) -> WindowID? {
        locating(
            id, at: { _ -> WindowID? in nil },
            ascending: { container, index, neighbor in
                neighbor
                    ?? (container.arrangement.steps(toward: direction, includingTabs: includingTabs) ? container.children.element(at: index + direction.sign)?.node.entered(toward: direction) : nil)
            }) ?? nil
    }

    private func entered(toward direction: Direction) -> WindowID? {
        switch self {
        case .container(let container) where container.arrangement.tiledAxis == direction.axis:
            (direction.sign > 0 ? container.children.first : container.children.last)?.node.entered(toward: direction)
        case .container, .stack: activeWindow
        }
    }

    // --- [EDITING] ---------------------------------------------------------------------

    public func retaining(stackLimit limit: Int = .max, where includes: (WindowID) -> Bool = { _ in true }) -> Self? {
        pruned(to: max(0, limit), where: includes).map { node, needsJoining in needsJoining ? node.joined() : node }
    }

    private func pruned(to limit: Int, where includes: (WindowID) -> Bool) -> (node: Self, needsJoining: Bool)? {
        switch self {
        case .stack(let stack): return stack.retaining(upTo: limit, where: includes).map { (.stack($0), false) }
        case .container(let container):
            let kept = container.children.indexed().compactMap { index, child in
                child.node.pruned(to: limit, where: includes).map { branch in (distance: abs(index - container.activeIndex), weight: child.weight, branch: branch) }
            }
            switch kept.count {
            case 0: return nil
            case 1 where container.arrangement.tiledAxis != nil: return kept[0].branch
            default:
                let active = kept.indices.min { first, second in kept[first].distance < kept[second].distance } ?? container.activeIndex
                let children = kept.map { Container.Child($0.branch.node, weight: $0.weight) }
                let join = kept.contains { $0.branch.needsJoining || container.joins($0.branch.node) }
                return (.container(Container(container.arrangement, children: children, activeIndex: active)), join)
            }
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
        case .stack(let stack) where stack.members.contains(first) || stack.members.contains(second): .stack(TileStack(stack.members.map(swap), recent: stack.recent.map(swap)))
        case .stack: self
        case .container(let container): container.rebuilt { _, child in .init(child.node.swapping(first, with: second), weight: child.weight) }
        }
    }

    func editing(_ id: WindowID, _ edit: (TileStack<WindowID>) -> Self) -> Self? { locating(id, at: edit) { container, index, edited in .container(container.replacing(index, with: edited)) } }

    func styling(_ style: ContainerStyle, containing id: WindowID?) -> Self {
        func styled(_ container: Container, at index: Int) -> Self { .container(Container(.styled(style), children: container.children, activeIndex: index)) }
        return switch self {
        case .stack: .container(Container(.styled(style), children: [.init(self)]))
        case .container(let container):
            id.flatMap { id in
                locating(id, at: Self.stack) { parent, index, edited in
                    switch edited {
                    case .stack: styled(parent, at: index)
                    case .container: .container(parent.replacing(index, with: edited))
                    }
                }
            } ?? styled(container, at: container.activeIndex)
        }
    }

    // --- [DIVIDERS] --------------------------------------------------------------------

    enum Adjustment: Sendable {
        case resize(Double)
        case restore(TilingNode)
    }

    fileprivate struct Branch: Sendable {
        let node: TilingNode
        let children: [Self]
        let visible: Int
        let before: Bool
        let after: Bool

        init(_ node: TilingNode, for divider: Divider) {
            var members: Set<WindowID> = []
            self.init(node, for: divider, among: &members)
        }

        private init(_ node: TilingNode, for divider: Divider, among members: inout Set<WindowID>) {
            self.node = node
            var included: Set<WindowID> = []
            switch node {
            case .stack(let stack):
                children = []
                included.formUnion(stack.members.lazy.filter(divider.members.contains))
            case .container(let container): children = container.children.map { child in Self(child.node, for: divider, among: &included) }
            }
            visible = included.count
            before = children.contains(where: \.before) || divider.before.isSubset(of: included)
            after = children.contains(where: \.after) || divider.after.isSubset(of: included)
            let smaller = members.count < included.count ? exchange(&members, with: included) : included
            members.formUnion(smaller)
        }

        func sides(along axis: LayoutAxis) -> (Container, Int, Int)? {
            switch node {
            case .stack: nil
            case .container(let parent):
                children.firstIndex(where: \.before).flatMap { first in
                    children.firstIndex(where: \.after).flatMap { second in first == second || first < second && parent.arrangement.tiledAxis == axis ? (parent, first, second) : nil }
                }
            }
        }

        func branch(holding side: KeyPath<Self, Bool>, count: Int) -> (Container, Int)? {
            switch node {
            case .container(let parent) where visible != count: children.firstIndex { $0[keyPath: side] }.map { (parent, $0) }
            default: nil
            }
        }
    }

    func adjusting(_ divider: Divider, _ adjustment: Adjustment) -> Self { Branch(self, for: divider).adjusting(divider, adjustment) }
}

extension TilingNode.Branch {
    fileprivate func adjusting(_ divider: TilingNode<WindowID>.Divider, _ adjustment: TilingNode<WindowID>.Adjustment) -> TilingNode<WindowID> {
        switch (sides(along: divider.axis), adjustment) {
        case (nil, _): return node
        case ((let current, let before, let after)?, _) where before == after:
            let next = children[before].adjusting(divider, adjustment)
            return .container(current.replacing(before, with: next, activeIndex: current.activeIndex))
        case ((let current, let before, let after)?, .resize(let ratio)):
            let (left, right) = (current.children[before], current.children[after])
            let total = left.weight + right.weight
            let unit: Double
            switch total {
            case _ where total.isNormal: unit = 1
            case .infinity: unit = 2
            default:
                let largest = current.children.lazy.map(\.weight).max() ?? total
                let exponent = max(total.exponent, largest.exponent - Double.greatestFiniteMagnitude.exponent)
                unit = Double(sign: .plus, exponent: exponent, significand: 1)
            }
            let (leading, trailing) = (left.weight / unit, right.weight / unit)
            let start = children[before].portion(of: \.before, count: divider.before.count)
            let end = children[after].portion(of: \.after, count: divider.after.count)
            let delta = trailing * end.share * ratio - leading * start.share * (1 - ratio)
            return current.rebuilt { index, child in
                switch index {
                case before: .init(start.growing(delta / leading), weight: max(.leastNonzeroMagnitude, leading + delta))
                case after: .init(end.growing(-delta / trailing), weight: max(.leastNonzeroMagnitude, trailing - delta))
                default: unit == 1 ? child : .init(child.node, weight: max(.leastNonzeroMagnitude, child.weight / unit))
                }
            }
        case ((let current, let before, let after)?, .restore(let savedRoot)):
            func restore(from original: Self) -> TilingNode<WindowID> {
                switch original.sides(along: divider.axis) {
                case nil: return node
                case (_, let first, let second)? where first == second: return restore(from: original.children[first])
                case (let saved, let first, let second)?:
                    let (left, right) = (saved.children[first], saved.children[second])
                    let weights = (left.weight + right.weight).isNormal ? nil : saved.weights()
                    return current.rebuilt { index, child in
                        switch index {
                        case before: children[before].restoring(\.before, count: divider.before.count, from: original.children[first], weight: left.weight)
                        case after: children[after].restoring(\.after, count: divider.after.count, from: original.children[second], weight: right.weight)
                        default: .init(child.node, weight: weights?[Set(child.node.windowIDs)] ?? child.weight)
                        }
                    }
                }
            }
            return restore(from: Self(savedRoot, for: divider))
        }
    }

    private func restoring(_ side: KeyPath<Self, Bool>, count: Int, from original: Self, weight: Double) -> TilingNode<WindowID>.Container.Child {
        switch (branch(holding: side, count: count), original.branch(holding: side, count: count)) {
        case ((let current, let held)?, (let saved, let prior)?) where current.arrangement == saved.arrangement:
            let repeated = children.indices.contains { index in index != held && children[index][keyPath: side] }
            let weights = saved.weights(excluding: repeated ? nil : prior)
            let restored = current.rebuilt { index, child in
                index == held
                    ? children[held].restoring(side, count: count, from: original.children[prior], weight: saved.children[prior].weight)
                    : .init(child.node, weight: weights[Set(child.node.windowIDs)] ?? child.weight)
            }
            return .init(restored, weight: weight)
        default: return .init(node, weight: weight)
        }
    }

    private func portion(of side: KeyPath<Self, Bool>, count: Int) -> (share: Double, growing: (Double) -> TilingNode<WindowID>) {
        branch(holding: side, count: count).map { container, held -> (Double, (Double) -> TilingNode<WindowID>) in
            let next = children[held].portion(of: side, count: count)
            let active = zip(container.children, children).map { child, branch in branch.visible == 0 ? 0 : child.weight }
            let shares = active.distributing(1)
            func growing(by change: Double) -> TilingNode<WindowID> {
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
        } ?? (1, { _ in node })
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

    fileprivate func replacing(_ index: Int, with node: TilingNode<WindowID>, activeIndex: Int? = nil) -> Self {
        var children = children
        children[index] = Child(node, weight: children[index].weight)
        let edited = Self(arrangement, children: children, activeIndex: activeIndex ?? index)
        return joins(node) ? edited.joined() : edited
    }

    fileprivate func joins(_ node: TilingNode<WindowID>) -> Bool {
        switch node {
        case .container(let nested): arrangement.style?.kind == .tiles && nested.arrangement.tiledAxis == arrangement.axis
        case .stack: false
        }
    }

    fileprivate func weights(excluding held: Int? = nil) -> [Set<WindowID>: Double] {
        Dictionary(children.indexed().lazy.filter { $0.index != held }.map { (Set($0.element.node.windowIDs), $0.element.weight) }) { first, _ in first }
    }

    fileprivate func joined() -> Self {
        var run: [Child] = []
        let active = append(to: &run, joining: arrangement.style?.kind == .tiles ? arrangement.axis : nil, weights: children.lazy.map(\.weight))
        return Self(arrangement, children: run, activeIndex: active)
    }

    private func append(to run: inout [Child], joining axis: LayoutAxis?, weights: some Sequence<Double>) -> Int {
        let positions = zip(children, weights).map { child, weight -> Int in
            switch child.node {
            case .container(let nested) where axis != nil && nested.arrangement.tiledAxis == axis:
                return nested.append(to: &run, joining: axis, weights: nested.children.map(\.weight).distributing(weight))
            case .container, .stack:
                run.append(Child(child.node.joined(), weight: max(.leastNonzeroMagnitude, weight)))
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
        let vertical = LayoutAxis.vertical.token
        return text.hasPrefix(vertical) ? (.vertical, String(text.dropFirst(vertical.count))) : (.horizontal, String(text.trimmingPrefix("h_")))
    }
}
