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
            switch (rect.isFiniteNonEmpty && point.isFinite, inCenter, y < x, y < 1 - x) {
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

    public enum Refusal: Error, Hashable {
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

    public func contains(_ id: WindowID) -> Bool { states[id] != nil || root?.contains(id) == true }
    public func tiled(where isEligible: (WindowID) -> Bool = { _ in true }) -> TilingNode<WindowID>? { root?.retaining { id in states[id] == nil && isEligible(id) } }

    private consuming func with(root: TilingNode<WindowID>?) -> Self {
        self.root = root
        return self
    }

    // --- [MEMBERSHIP] ------------------------------------------------------------------

    public func inserting(_ id: WindowID, beside target: WindowID? = nil, axis: LayoutAxis = .horizontal, ratio: Double = 0.5) -> Self {
        var single: TilingNode<WindowID> { .stack(TileStack([id])) }
        func divide(_ stack: TileStack<WindowID>) -> TilingNode<WindowID> { .split(axis: axis, ratio: ratio, first: .stack(stack), second: single, activeIndex: 1) }
        let edited = root?.contains(id) == true ? root : target.flatMap { target in root?.editing(target, divide) }
        return switch (root, edited) {
        case (_, let edited?): with(root: edited)
        case (.container(let container)?, nil) where container.arrangement.style != nil: with(root: .container(container.appending(single)))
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

    public func settingFloating(_ floating: Bool, for id: WindowID) -> Self {
        switch (floating, states[id]) {
        case (true, .floating): self
        case (true, _): settingState(.floating, for: id)
        case (false, .floating): inserting(id).settingState(nil, for: id)
        case (false, _): self
        }
    }

    public func togglingFloating(_ id: WindowID) -> Self { settingFloating(states[id] != .floating, for: id) }

    // --- [ARRANGEMENT] -----------------------------------------------------------------

    public func balancing() -> Self { with(root: root?.balanced()) }

    public func promoting(_ id: WindowID, axis: LayoutAxis = .horizontal, ratio: Double = 0.5) -> Self {
        let single = TilingNode.stack(TileStack([id]))
        return root?.contains(id) == true ? with(root: root?.retaining { member in member != id }.map { rest in .split(axis: axis, ratio: ratio, first: single, second: rest) } ?? single) : self
    }

    public func flattening(style: ContainerStyle = .tiles) -> Self {
        root.map { root in
            let ids = root.windowIDs
            let children = ids.map { TilingNode<WindowID>.Container.Child(.stack(TileStack([$0]))) }
            let active = root.activeWindow.flatMap(ids.firstIndex(of:)) ?? 0
            return with(root: children.count == 1 && style.kind == .tiles ? children.first?.node : .container(.init(.styled(style), children: children, activeIndex: active)))
        } ?? self
    }

    public func settingContainerStyle(_ style: ContainerStyle, containing member: WindowID? = nil) -> Self { with(root: root?.styling(style, containing: member).retaining()) }

    public func resizing(_ divider: TilingNode<WindowID>.Divider, to ratio: Double, minimumShare: Double? = nil) -> Self {
        ratio.isFinite ? with(root: root?.adjusting(divider, .resize(TilingNode<WindowID>.splitRatio(ratio, minimum: minimumShare)))) : self
    }

    public func resizing(_ divider: TilingNode<WindowID>.Divider, to point: CGPoint, from origin: CGPoint, minimumShare: Double? = nil) -> Self {
        divider.ratio(movingTo: point, from: origin).map { ratio in resizing(divider, to: ratio, minimumShare: point == origin ? 0 : minimumShare) } ?? self
    }

    public func restoring(_ divider: TilingNode<WindowID>.Divider, from original: Self) -> Self { original.root.map { saved in with(root: root?.adjusting(divider, .restore(saved))) } ?? self }

    // --- [STACKS] ----------------------------------------------------------------------

    public func focusing(_ id: WindowID) -> Self { with(root: root?.editing(id) { stack in .stack(stack.focusing(id)) } ?? root) }

    public func cyclingStack(containing id: WindowID, offset: Int) -> Self { root?.stack(holding: id)?.retaining { states[$0] == nil }?.member(offsetBy: offset).map(focusing) ?? self }

    public func unstacking(_ id: WindowID, toward edge: Direction = .right) -> Self {
        let other = root?.stack(holding: id)?.members.first { member in member != id && states[member] == nil }
        return other.map { dropping(.split(edge: edge), dragging: id, onto: $0) } ?? self
    }

    // --- [DROPS] -----------------------------------------------------------------------

    public func swapping(_ id: WindowID, toward direction: Direction) -> Self {
        tiled()?.neighbor(of: id, toward: direction, includingTabs: false).map { neighbor in dropping(.centerSwap, dragging: id, onto: neighbor) } ?? self
    }

    public func dropping(_ zone: DropZone, dragging id: WindowID, onto target: WindowID) -> Self {
        do throws(Refusal) { return try placing(id, at: zone, of: target) } catch {
            return switch error {
            case .unavailableSource, .unavailableTarget, .stackCapacity: self
            }
        }
    }

    public func placing(_ id: WindowID, at zone: DropZone, of target: WindowID) throws(Refusal) -> Self {
        let stack = states[target] == nil ? root?.stack(holding: target) : nil
        return switch (stack, states[id], zone) {
        case (nil, _, _): throw .unavailableTarget
        case (_, .hidden, _), (_, .minimized, _), (_, .fullscreen, _): throw .unavailableSource
        case (_, _, _) where !contains(id): throw .unavailableSource
        case (_, _, _) where id == target: self
        case (_, .floating, .centerSwap): throw .unavailableSource
        case (_, _, .centerSwap): with(root: root?.swapping(id, with: target)).focusing(id)
        case (let stack?, _, .centerStack) where stack.members.contains(id): states[id] == nil ? self : settingState(nil, for: id).focusing(id)
        case (let stack?, _, .centerStack) where stack.members.count >= stackLimit: throw .stackCapacity
        case (_, _, .centerStack): moving(id, beside: target) { stack in .stack(stack.focusing(id)) }
        case (_, _, .split(let edge)):
            moving(id, beside: target) { stack in
                let (single, held) = (TilingNode.stack(TileStack([id])), TilingNode.stack(stack))
                return edge.sign < 0 ? .split(axis: edge.axis, first: single, second: held) : .split(axis: edge.axis, first: held, second: single, activeIndex: 1)
            }
        }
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
