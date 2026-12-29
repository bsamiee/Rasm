internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum DropZone: Hashable, Codable, Sendable {
    case centerSwap
    case centerStack
    case split(edge: Direction)

    public static let centerHalfFraction: CGFloat = 0.25

    public init(at point: CGPoint, in rect: CGRect, center: Self = .centerSwap, centerHalfFraction: CGFloat = DropZone.centerHalfFraction) {
        let (x, y) = ((point.x - rect.minX) / rect.width, (point.y - rect.minY) / rect.height)
        let inCenter = max(abs(x - 0.5), abs(y - 0.5)) <= min(0.5, max(0, centerHalfFraction))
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

public struct TilingWorkspace<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public enum WindowState: String, Hashable, Codable, Sendable {
        case floating
        case fullscreen
        case minimized
        case hidden
    }

    public enum Refusal: Error {
        case unavailableTarget
        case unavailableSource
        case stackCapacity
    }

    public private(set) var root: TilingNode<WindowID>?
    public private(set) var states: [WindowID: WindowState]
    public let stackLimit: Int

    public init(root: TilingNode<WindowID>? = nil, states: [WindowID: WindowState] = [:], stackLimit: Int = 32) {
        let limit = max(1, stackLimit)
        (self.root, self.states, self.stackLimit) = (root?.retaining(stackLimit: limit), states, limit)
    }

    private consuming func with(root: TilingNode<WindowID>?) -> Self {
        self.root = root
        return self
    }

    public func contains(_ id: WindowID) -> Bool { states[id] != nil || root?.contains(id) == true }

    public func tiled(where isEligible: (WindowID) -> Bool = { _ in true }) -> TilingNode<WindowID>? { root?.retaining { id in states[id] == nil && isEligible(id) } }

    // --- [MEMBERSHIP]

    public func inserting(_ id: WindowID, beside target: WindowID? = nil, axis: LayoutAxis = .horizontal, ratio: Double = 0.5) -> Self {
        let single = TilingNode.stack(TileStack([id]))
        let divide = { (stack: TileStack<WindowID>) in TilingNode.split(axis: axis, ratio: ratio, first: .stack(stack), second: single, activeIndex: 1) }
        return switch (root, target.flatMap { target in root?.editing(target, divide) }) {
        case (let root?, _) where root.contains(id): self
        case (_, let edited?): with(root: edited)
        case (.container(let container)?, nil) where container.arrangement.style != nil:
            with(
                root: .container(
                    .init(
                        container.arrangement,
                        children: container.children + [.init(single, weight: container.children.reduce(0) { total, child in total + child.weight } / Double(container.children.count))],
                        activeIndex: container.children.count)))
        case (let root, nil): with(root: root?.activeWindow.flatMap { active in root?.editing(active, divide) } ?? single)
        }
    }

    public consuming func removing(_ id: WindowID) -> Self {
        root = root?.retaining { member in member != id }
        states[id] = nil
        return self
    }

    public consuming func settingState(_ state: WindowState?, for id: WindowID) -> Self {
        states[id] = state
        return self
    }

    public func togglingFloating(_ id: WindowID) -> Self { states[id] == .floating ? inserting(id).settingState(nil, for: id) : settingState(.floating, for: id) }

    // --- [ARRANGEMENT]

    public func balancing() -> Self { with(root: root?.balanced()) }

    public func promoting(_ id: WindowID, axis: LayoutAxis = .horizontal, ratio: Double = 0.5) -> Self {
        let single = TilingNode.stack(TileStack([id]))
        return root?.contains(id) == true ? with(root: root?.retaining { member in member != id }.map { rest in .split(axis: axis, ratio: ratio, first: single, second: rest) } ?? single) : self
    }

    public func flattening(style: ContainerStyle = .tiles) -> Self {
        root.map { root in
            let ids = root.windowIDs
            let flat = TilingNode<WindowID>.container(.init(.styled(style), children: ids.map { .init(.stack(TileStack([$0]))) }, activeIndex: root.activeWindow.flatMap(ids.firstIndex(of:)) ?? 0))
            return with(root: ids.count == 1 && style.kind == .tiles ? flat.retaining() : flat)
        } ?? self
    }

    public func settingContainerStyle(_ style: ContainerStyle, containing member: WindowID? = nil) -> Self { with(root: root?.styling(style, containing: member).retaining()) }

    public func resizing(_ divider: TilingNode<WindowID>.Divider, to ratio: Double) -> Self { with(root: root?.resizing(divider, to: TilingNode<WindowID>.splitRatio(ratio))) }

    public func resizing(_ divider: TilingNode<WindowID>.Divider, to point: CGPoint, from origin: CGPoint) -> Self { resizing(divider, to: divider.ratio(movingTo: point, from: origin)) }

    public func restoring(_ divider: TilingNode<WindowID>.Divider, from original: Self) -> Self {
        original.root?.ratio(of: divider).map { ratio in with(root: root?.resizing(divider, to: ratio)) } ?? self
    }

    // --- [STACKS]

    public func focusing(_ id: WindowID) -> Self { root?.editing(id) { stack in .stack(stack.focusing(id)) }.map { edited in with(root: edited) } ?? self }

    public func cyclingStack(containing id: WindowID, offset: Int) -> Self {
        root?.stack(holding: id).flatMap { stack in
            stack.active.flatMap(stack.members.firstIndex(of:)).map { index in
                let count = stack.members.count
                return focusing(stack.members[(index + offset % count + count) % count])
            }
        } ?? self
    }

    public func unstacking(_ id: WindowID, toward edge: Direction = .right) -> Self {
        root?.stack(holding: id)?.members.first { member in member != id }.map { other in dropping(.split(edge: edge), dragging: id, onto: other) } ?? self
    }

    // --- [DROPS]

    public func swapping(_ id: WindowID, toward direction: Direction) -> Self {
        tiled()?.neighbor(of: id, toward: direction, includingTabs: false).map { neighbor in dropping(.centerSwap, dragging: id, onto: neighbor) } ?? self
    }

    public func dropping(_ zone: DropZone, dragging id: WindowID, onto target: WindowID) -> Self { (try? placing(id, at: zone, of: target)) ?? self }

    public func placing(_ id: WindowID, at zone: DropZone, of target: WindowID) throws(Refusal) -> Self {
        let stack = states[target] == nil ? root?.stack(holding: target) : nil
        let next: Self =
            switch (stack, states[id], zone) {
            case (nil, _, _): throw .unavailableTarget
            case (_, .hidden, _), (_, .minimized, _), (_, .fullscreen, _): throw .unavailableSource
            case (_, _, _) where !contains(id): throw .unavailableSource
            case (_, _, _) where id == target: self
            case (_, .floating, .centerSwap): throw .unavailableSource
            case (_, _, .centerSwap): with(root: root?.swapping(id, with: target))
            case (let stack?, _, .centerStack) where stack.members.contains(id): settingState(nil, for: id)
            case (let stack?, _, .centerStack) where stack.members.count >= stackLimit: throw .stackCapacity
            case (_, _, .centerStack): moving(id, beside: target) { stack in .stack(stack.focusing(id)) }
            case (_, _, .split(let edge)):
                moving(id, beside: target) { stack in
                    let (single, held) = (TilingNode.stack(TileStack([id])), TilingNode.stack(stack))
                    return edge == edge.axis.lanes.edges.near ? .split(axis: edge.axis, first: single, second: held) : .split(axis: edge.axis, first: held, second: single, activeIndex: 1)
                }
            }
        return next == self ? self : next.focusing(id)
    }

    private func moving(_ id: WindowID, beside target: WindowID, _ edit: (TileStack<WindowID>) -> TilingNode<WindowID>) -> Self {
        let rest = removing(id)
        return rest.with(root: rest.root?.editing(target, edit))
    }
}

extension TilingWorkspace: Codable where WindowID: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(root: fields.decode(forKey: .root), states: fields.decode(forKey: .states), stackLimit: fields.decode(forKey: .stackLimit))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayoutAxis {
    public init(splitting rect: CGRect, at cursor: CGPoint? = nil) {
        let spread: (horizontal: CGFloat, vertical: CGFloat) =
            cursor.flatMap { point in rect.contains(point) ? point : nil }.map { point in
                (horizontal: abs(point.x - rect.midX) / max(1, rect.width), vertical: abs(point.y - rect.midY) / max(1, rect.height))
            } ?? (horizontal: rect.width, vertical: rect.height)
        self = spread.horizontal >= spread.vertical ? .horizontal : .vertical
    }
}
