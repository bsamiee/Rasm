internal import Algorithms
public import CoreGraphics
internal import OrderedCollections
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

    static let keys: Set<KeyEquivalent> = [.upArrow, .downArrow, .leftArrow, .rightArrow, .home, .end, .pageUp, .pageDown]

    static func movement(for key: KeyEquivalent, axes: Axis.Set, layoutDirection: LayoutDirection, pageSize: Int? = nil) -> Self? {
        switch (key, layoutDirection) {
        case (.upArrow, _) where axes.contains(.vertical): .up
        case (.downArrow, _) where axes.contains(.vertical): .down
        case (.leftArrow, .leftToRight) where axes.contains(.horizontal), (.rightArrow, .rightToLeft) where axes.contains(.horizontal): .left
        case (.rightArrow, .leftToRight) where axes.contains(.horizontal), (.leftArrow, .rightToLeft) where axes.contains(.horizontal): .right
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
    let perform: @MainActor (RovingDelta) -> Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content.onKeyPress(keys: RovingDelta.keys, phases: [.down, .repeat]) { press in
            let allowed = isEnabled && press.modifiers.isDisjoint(with: [.command, .control, .option])
            let delta = allowed ? RovingDelta.movement(for: press.key, axes: axes, layoutDirection: layoutDirection) : nil
            return delta.map(perform) == true ? .handled : .ignored
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RovingFocus: Sendable {
    private static func index(advancing index: Int, count: Int, by offset: Int, boundary: RovingBoundary) -> Int {
        let lower = -index
        let upper = count - index - 1
        let displacement =
            switch boundary {
            case .clamp: min(max(offset, lower), upper)
            case .wrap:
                switch offset % count {
                case let remainder where remainder < lower: remainder + count
                case let remainder where remainder > upper: remainder - count
                case let remainder: remainder
                }
            }
        return index + displacement
    }

    // --- [ONE_DIMENSIONAL]

    public static func step<ID: Equatable>(in eligible: [ID], current: ID?, offset: Int, boundary: RovingBoundary = .clamp) -> ID? {
        step(in: eligible, from: current.flatMap(eligible.firstIndex(of:)), by: offset, boundary: boundary)
    }

    static func step<ID: Hashable>(in eligible: OrderedSet<ID>, current: ID?, offset: Int, boundary: RovingBoundary = .clamp) -> ID? {
        step(in: eligible, from: current.flatMap(eligible.firstIndex(of:)), by: offset, boundary: boundary)
    }

    static func step(in eligible: Range<Int>, current: Int?, offset: Int, boundary: RovingBoundary) -> Int? {
        step(in: eligible, from: current.flatMap { eligible.contains($0) ? eligible.index(eligible.startIndex, offsetBy: $0 - eligible.lowerBound) : nil }, by: offset, boundary: boundary)
    }

    private static func step<Items: RandomAccessCollection>(in eligible: Items, from origin: Items.Index?, by offset: Int, boundary: RovingBoundary) -> Items.Element? {
        origin.map { origin in
            let start = eligible.distance(from: eligible.startIndex, to: origin)
            let destination = index(advancing: start, count: eligible.count, by: offset, boundary: boundary)
            return eligible[eligible.index(eligible.startIndex, offsetBy: destination)]
        } ?? (offset < 0 ? eligible.last : eligible.first)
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
        let position = current.flatMap { coordinates(of: $0, in: nonEmptyRows) }
        let horizontalSign = layoutDirection == .leftToRight ? 1 : -1
        return switch (position, delta) {
        case (_, .end): nonEmptyRows.last?.last
        case (_, .home), (nil, _): nonEmptyRows.first?.first
        case (let position?, .left): step(in: nonEmptyRows[position.row], current: current, offset: -horizontalSign, boundary: boundary)
        case (let position?, .right): step(in: nonEmptyRows[position.row], current: current, offset: horizontalSign, boundary: boundary)
        case (let position?, .up): verticalStep(in: nonEmptyRows, from: position, rowDelta: -1, boundary: boundary)
        case (let position?, .down): verticalStep(in: nonEmptyRows, from: position, rowDelta: 1, boundary: boundary)
        case (let position?, .pageUp(let count)): verticalStep(in: nonEmptyRows, from: position, rowDelta: -max(1, count), boundary: boundary)
        case (let position?, .pageDown(let count)): verticalStep(in: nonEmptyRows, from: position, rowDelta: max(1, count), boundary: boundary)
        }
    }

    private static func coordinates<ID: Equatable>(of target: ID, in rows: [[ID]]) -> (row: Int, column: Int)? {
        rows.enumerated().firstNonNil { rowIndex, row in row.firstIndex(of: target).map { columnIndex in (rowIndex, columnIndex) } }
    }

    private static func verticalStep<ID>(in rows: [[ID]], from location: (row: Int, column: Int), rowDelta: Int, boundary: RovingBoundary) -> ID {
        let row = rows[index(advancing: location.row, count: rows.count, by: rowDelta, boundary: boundary)]
        return row[min(location.column, row.count - 1)]
    }

    public static func nearest<ID: Equatable>(from current: ID?, direction: MoveCommandDirection, in items: [(id: ID, frame: CGRect)], layoutDirection: LayoutDirection = .leftToRight) -> ID? {
        let anchor = current.flatMap { id in items.first { item in item.id == id }?.frame }
        let axis: CGVector? =
            switch (direction, layoutDirection) {
            case (.up, _): CGVector(dx: 0, dy: -1)
            case (.down, _): CGVector(dx: 0, dy: 1)
            case (.left, .leftToRight), (.right, .rightToLeft): CGVector(dx: -1, dy: 0)
            case (.right, .leftToRight), (.left, .rightToLeft): CGVector(dx: 1, dy: 0)
            @unknown default: nil
            }
        return switch (anchor, axis) {
        case (nil, _): items.first?.id
        case (.some, nil): nil
        case (let anchor?, let axis?):
            items.lazy.filter { item in item.id != current }.compactMap { item -> (id: ID, score: CGFloat)? in
                let dx = item.frame.midX - anchor.midX
                let dy = item.frame.midY - anchor.midY
                let primary = dx * axis.dx + dy * axis.dy
                let orthogonal = abs(dx * -axis.dy + dy * axis.dx)
                let score = primary + orthogonal * 2.5
                return primary > 0.5 && score.isFinite ? (item.id, score) : nil
            }.min { first, second in first.score < second.score }?.id
        }
    }
}

extension KeyPress { public var heldModifiers: EventModifiers { modifiers.intersection([.shift, .control, .option, .command]) } }

extension View {
    public func onRovingMoveCommand(axes: Axis.Set = [.vertical, .horizontal], perform: @escaping @MainActor (RovingDelta) -> Bool) -> some View {
        modifier(RovingMoveModifier(axes: axes, perform: perform))
    }
}
