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

    enum Move {
        case boundary(isEnd: Bool)
        case step(axis: Axis, delta: Int, isPage: Bool)
    }

    var move: Move {
        switch self {
        case .home: .boundary(isEnd: false)
        case .end: .boundary(isEnd: true)
        case .left: .step(axis: .horizontal, delta: -1, isPage: false)
        case .right: .step(axis: .horizontal, delta: 1, isPage: false)
        case .up: .step(axis: .vertical, delta: -1, isPage: false)
        case .down: .step(axis: .vertical, delta: 1, isPage: false)
        case .pageUp(let count): .step(axis: .vertical, delta: -max(1, count), isPage: true)
        case .pageDown(let count): .step(axis: .vertical, delta: max(1, count), isPage: true)
        }
    }

    static let keys = KeyEquivalent.arrows.union([.home, .end, .pageUp, .pageDown])

    static func movement(for key: KeyEquivalent, axes: Axis.Set, layoutDirection: LayoutDirection, pageSize: Int? = nil) -> Self? {
        switch (key, key.edge(in: layoutDirection)) {
        case (_, let edge?) where axes.contains(edge.axis.dimensions.axes): edge.rovingDelta
        case (.home, _): .home
        case (.end, _): .end
        case (.pageUp, _) where axes.contains(.vertical): pageSize.map { .pageUp($0) } ?? .pageUp()
        case (.pageDown, _) where axes.contains(.vertical): pageSize.map { .pageDown($0) } ?? .pageDown()
        default: nil
        }
    }
}

struct RovingMoveModifier: ViewModifier {
    var axes: Axis.Set = [.horizontal, .vertical]
    var pageSize: Int?
    let excluding: EventModifiers
    let perform: @MainActor (RovingDelta, EventModifiers) -> Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content.onFieldKey(RovingDelta.keys) { press in
            let allowed = isEnabled && press.modifiers.isDisjoint(with: excluding)
            let delta = allowed ? RovingDelta.movement(for: press.key, axes: axes, layoutDirection: layoutDirection, pageSize: pageSize) : nil
            return delta.map { perform($0, press.modifiers) } == true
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

    public static func step<ID: Equatable>(in eligible: some RandomAccessCollection<ID>, current: ID?, delta: RovingDelta, along axis: Axis = .vertical, boundary: RovingBoundary = .clamp) -> ID? {
        switch delta.move {
        case .boundary(let end): end ? eligible.last : eligible.first
        case .step(let direction, let offset, let page): page || direction == axis ? step(in: eligible, current: current, offset: offset, boundary: boundary) : nil
        }
    }

    public static func reconcile<ID: Hashable>(in eligible: [ID], current: ID?, previousOrder: [ID] = []) -> ID? {
        switch current {
        case let current? where eligible.contains(current): current
        case let missing?:
            previousOrder.firstIndex(of: missing).flatMap { index in
                let available = Set(eligible)
                let successor = previousOrder.dropFirst(index + 1).first(where: available.contains)
                return successor ?? previousOrder.prefix(index).last(where: available.contains)
            } ?? eligible.first
        case nil: nil
        }
    }

    // --- [TWO_DIMENSIONAL]

    public static func step2D<ID: Equatable>(in rows: [[ID]], current: ID?, delta: RovingDelta, boundary: RovingBoundary = .clamp, layoutDirection: LayoutDirection = .leftToRight) -> ID? {
        let occupied = rows.filter { !$0.isEmpty }
        return occupied.first.map { _ in
            let origin = current.flatMap { current in occupied.enumerated().firstNonNil { rowIndex, row in row.firstIndex(of: current).map { (row: rowIndex, column: $0) } } }
            let result = destination(from: origin, delta: delta, boundary: boundary, layoutDirection: layoutDirection, rows: occupied.count) { occupied[$0].count }
            return occupied[result.row][result.column]
        }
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

    public static func step2D(in indices: Range<Int>, columns: Int, current: Int?, delta: RovingDelta, boundary: RovingBoundary = .clamp, layoutDirection: LayoutDirection = .leftToRight) -> Int? {
        let width = columns > 0 && !indices.isEmpty ? columns : nil
        return width.map { columns in
            let origin = current.flatMap(indices.firstIndex(of:)).map { index in
                let (row, column) = (index - indices.lowerBound).quotientAndRemainder(dividingBy: columns)
                return (row: row, column: column)
            }
            let rows = 1 + (indices.count - 1) / columns
            let result = destination(from: origin, delta: delta, boundary: boundary, layoutDirection: layoutDirection, rows: rows) { row in min(columns, indices.count - row * columns) }
            return indices.lowerBound + result.row * columns + result.column
        }
    }

    private static func destination(
        from origin: (row: Int, column: Int)?, delta: RovingDelta, boundary: RovingBoundary, layoutDirection: LayoutDirection, rows: Int, width: (Int) -> Int
    ) -> (row: Int, column: Int) {
        let offset: (column: Int, row: Int)
        switch delta.move {
        case .boundary(let end): return end ? (rows - 1, width(rows - 1) - 1) : (0, 0)
        case .step(let axis, let amount, _):
            let (x, y) = axis.oriented(amount, 0)
            offset = (layoutDirection == .rightToLeft ? -x : x, y)
        }
        return origin.map { origin in
            let row = index(advancing: origin.row, count: rows, by: offset.row, boundary: boundary)
            let count = width(row)
            return (row, index(advancing: min(origin.column, count - 1), count: count, by: offset.column, boundary: boundary))
        } ?? (0, 0)
    }
}

extension Edge {
    fileprivate var rovingDelta: RovingDelta {
        switch self {
        case .top: .up
        case .bottom: .down
        case .leading: .left
        case .trailing: .right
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
    public func onRovingMoveCommand(
        axes: Axis.Set = [.vertical, .horizontal], pageSize: Int? = nil, excluding modifiers: EventModifiers = [.command, .control, .option], perform: @escaping @MainActor (RovingDelta) -> Bool
    ) -> some View { modifier(RovingMoveModifier(axes: axes, pageSize: pageSize, excluding: modifiers) { delta, _ in perform(delta) }) }
}
