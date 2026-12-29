internal import Algorithms
public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum RovingBoundary: Hashable, Sendable {
    case clamp
    case wrap
}

public enum RovingDelta: Hashable, Sendable {
    case up
    case down
    case left
    case right
    case home
    case end
    case pageUp(Int = 5)
    case pageDown(Int = 5)

    static let keys = KeyEquivalent.arrows.union([.home, .end, .pageUp, .pageDown])

    static func movement(for key: KeyEquivalent, axes: Axis.Set, layoutDirection: LayoutDirection, pageSize: Int? = nil) -> Self? {
        switch (key, key.edge(in: layoutDirection)) {
        case (_, .top) where axes.contains(.vertical): .up
        case (_, .bottom) where axes.contains(.vertical): .down
        case (_, .leading) where axes.contains(.horizontal): .left
        case (_, .trailing) where axes.contains(.horizontal): .right
        case (.home, _): .home
        case (.end, _): .end
        case (.pageUp, _) where axes.contains(.vertical): pageSize.map { .pageUp($0) } ?? .pageUp()
        case (.pageDown, _) where axes.contains(.vertical): pageSize.map { .pageDown($0) } ?? .pageDown()
        default: nil
        }
    }
}

private struct RovingMoveModifier: ViewModifier {
    let axes: Axis.Set
    let pageSize: Int?
    let perform: @MainActor (RovingDelta) -> Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content.onKeyPress(keys: RovingDelta.keys, phases: [.down, .repeat]) { press in
            let allowed = isEnabled && press.modifiers.isDisjoint(with: [.command, .control, .option])
            let delta = allowed ? RovingDelta.movement(for: press.key, axes: axes, layoutDirection: layoutDirection, pageSize: pageSize) : nil
            return delta.map(perform) == true ? .handled : .ignored
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RovingFocus: Sendable {
    private static func index(advancing index: Int, count: Int, by offset: Int, boundary: RovingBoundary) -> Int {
        switch boundary {
        case .clamp: return index + min(max(offset, -index), count - index - 1)
        case .wrap:
            let remainder = Int((Int128(index) + Int128(offset)) % Int128(count))
            return remainder < 0 ? remainder + count : remainder
        }
    }

    // --- [ONE_DIMENSIONAL]

    public static func step<ID: Equatable>(in eligible: some RandomAccessCollection<ID>, current: ID?, offset: Int, boundary: RovingBoundary = .clamp) -> ID? {
        switch current.flatMap(eligible.firstIndex(of:)) {
        case let origin?:
            let start = eligible.distance(from: eligible.startIndex, to: origin)
            let destination = index(advancing: start, count: eligible.count, by: offset, boundary: boundary)
            return eligible[eligible.index(eligible.startIndex, offsetBy: destination)]
        case nil where offset < 0: return eligible.last
        case nil: return eligible.first
        }
    }

    public static func reconcile<ID: Hashable>(in eligible: [ID], current: ID?, previousOrder: [ID] = []) -> ID? {
        let membership = Set(eligible)
        return switch current {
        case let current? where membership.contains(current): current
        case let missing?:
            previousOrder.firstIndex(of: missing).flatMap { priorIndex in
                let after = previousOrder.dropFirst(priorIndex + 1).first(where: membership.contains)
                let before = previousOrder.prefix(priorIndex).reversed()
                return after ?? before.first(where: membership.contains)
            } ?? eligible.first
        case nil: nil
        }
    }

    // --- [TWO_DIMENSIONAL]

    public static func step2D<ID: Equatable>(in rows: [[ID]], current: ID?, delta: RovingDelta, boundary: RovingBoundary = .clamp, layoutDirection: LayoutDirection = .leftToRight) -> ID? {
        let nonEmptyRows = rows.filter { row in !row.isEmpty }
        let horizontalSign = layoutDirection == .leftToRight ? 1 : -1
        let offset: (row: Int, column: Int)
        switch delta {
        case .home: return nonEmptyRows.first?.first
        case .end: return nonEmptyRows.last?.last
        case .left: offset = (0, -horizontalSign)
        case .right: offset = (0, horizontalSign)
        case .up: offset = (-1, 0)
        case .down: offset = (1, 0)
        case .pageUp(let count): offset = (-max(1, count), 0)
        case .pageDown(let count): offset = (max(1, count), 0)
        }
        let position = current.flatMap { current in nonEmptyRows.enumerated().firstNonNil { rowIndex, row in row.firstIndex(of: current).map { (row: rowIndex, column: $0) } } }
        return position.map { origin in
            let row = nonEmptyRows[index(advancing: origin.row, count: nonEmptyRows.count, by: offset.row, boundary: boundary)]
            return row[index(advancing: min(origin.column, row.count - 1), count: row.count, by: offset.column, boundary: boundary)]
        } ?? nonEmptyRows.first?.first
    }

    public static func nearest<ID: Equatable>(
        from current: ID?, direction: MoveCommandDirection, in items: [(id: ID, frame: CGRect)], layoutDirection: LayoutDirection = .leftToRight, minimumDistance: CGFloat = 0.5,
        offAxisWeight: CGFloat = 2.5
    ) -> ID? {
        let anchor = current.flatMap { id in items.first { item in item.id == id }?.frame }
        return switch (anchor, direction.edge(in: layoutDirection)?.outwardNormal) {
        case (nil, _): items.first?.id
        case (.some, nil): nil
        case (let anchor?, let axis?):
            items.lazy.filter { item in item.id != current }.compactMap { item -> (id: ID, score: CGFloat)? in
                let dx = item.frame.midX - anchor.midX
                let dy = item.frame.midY - anchor.midY
                let primary = dx * axis.dx + dy * axis.dy
                let orthogonal = abs(dx * -axis.dy + dy * axis.dx)
                let score = primary + orthogonal * max(0, offAxisWeight)
                return primary > max(0, minimumDistance) && score.isFinite ? (item.id, score) : nil
            }.min { first, second in first.score < second.score }?.id
        }
    }
}

extension KeyEquivalent {
    private static let directions: [Self: MoveCommandDirection] = [.upArrow: .up, .downArrow: .down, .leftArrow: .left, .rightArrow: .right]
    package static let arrows = Set(directions.keys)

    package func edge(in layoutDirection: LayoutDirection) -> Edge? { Self.directions[self]?.edge(in: layoutDirection) }
}

extension MoveCommandDirection {
    func edge(in layoutDirection: LayoutDirection) -> Edge? {
        switch self {
        case .up: .top
        case .down: .bottom
        case .left: Edge.leading.physical(in: layoutDirection)
        case .right: Edge.trailing.physical(in: layoutDirection)
        @unknown default: nil
        }
    }
}

extension KeyPress { public var heldModifiers: EventModifiers { modifiers.intersection([.shift, .control, .option, .command]) } }

extension View {
    public func onRovingMoveCommand(axes: Axis.Set = [.vertical, .horizontal], pageSize: Int? = nil, perform: @escaping @MainActor (RovingDelta) -> Bool) -> some View {
        modifier(RovingMoveModifier(axes: axes, pageSize: pageSize, perform: perform))
    }
}
