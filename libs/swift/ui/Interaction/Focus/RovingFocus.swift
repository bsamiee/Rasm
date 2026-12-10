public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum RovingBoundary: Equatable, Hashable, Sendable {
    case clamp
    case wrap
}

public enum RovingDelta: Equatable, Hashable, Sendable {
    case up
    case down
    case left
    case right
    case home
    case end
    case pageUp(Int = 5)
    case pageDown(Int = 5)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RovingFocus: Sendable {
    // --- [ONE_DIMENSIONAL]

    public static func step<ID: Equatable>(
        in eligible: [ID],
        current: ID?,
        offset: Int,
        boundary: RovingBoundary = .clamp,
    ) -> ID? {
        guard !eligible.isEmpty else { return nil }
        guard let current, let index = eligible.firstIndex(of: current) else {
            return offset < 0 ? eligible.last : eligible.first
        }
        let lower = -index
        let upper = eligible.count - index - 1
        let displacement =
            switch boundary {
                case .clamp:
                    min(max(offset, lower), upper)
                case .wrap:
                    switch offset % eligible.count {
                        case let remainder where remainder < lower: remainder + eligible.count
                        case let remainder where remainder > upper: remainder - eligible.count
                        case let remainder: remainder
                    }
            }
        return eligible[index + displacement]
    }

    // --- [TWO_DIMENSIONAL]

    public static func step2D<ID: Equatable>(
        in rows: [[ID]],
        current: ID?,
        delta: RovingDelta,
        boundary: RovingBoundary = .clamp,
        layoutDirection: LayoutDirection = .leftToRight,
    ) -> ID? {
        let nonEmptyRows = rows.filter { row in !row.isEmpty }
        guard !nonEmptyRows.isEmpty else { return nil }
        let flat = nonEmptyRows.flatMap(\.self)
        guard let current,
            let coordinates = coordinates(of: current, in: nonEmptyRows)
        else {
            return switch delta {
                case .end: flat.last
                case .up, .down, .left, .right, .home, .pageUp, .pageDown: flat.first
            }
        }
        let horizontalSign = layoutDirection == .leftToRight ? 1 : -1
        return switch delta {
            case .home:
                flat.first
            case .end:
                flat.last
            case .left:
                step(in: nonEmptyRows[coordinates.row], current: current, offset: -horizontalSign, boundary: boundary)
            case .right:
                step(in: nonEmptyRows[coordinates.row], current: current, offset: horizontalSign, boundary: boundary)
            case .up:
                verticalStep(in: nonEmptyRows, from: coordinates, rowDelta: -1, boundary: boundary)
            case .down:
                verticalStep(in: nonEmptyRows, from: coordinates, rowDelta: 1, boundary: boundary)
            case .pageUp(let count):
                verticalStep(in: nonEmptyRows, from: coordinates, rowDelta: -max(1, count), boundary: boundary)
            case .pageDown(let count):
                verticalStep(in: nonEmptyRows, from: coordinates, rowDelta: max(1, count), boundary: boundary)
        }
    }

    public static func nearest<ID: Equatable>(
        from current: ID?,
        direction: MoveCommandDirection,
        in items: [(id: ID, frame: CGRect)],
        layoutDirection: LayoutDirection = .leftToRight,
    ) -> ID? {
        guard !items.isEmpty else { return nil }
        guard let current, let anchor = items.first(where: { item in item.id == current })?.frame else {
            return items.first?.id
        }
        let origin = CGPoint(x: anchor.midX, y: anchor.midY)
        let axisVector: CGVector =
            switch (direction, layoutDirection) {
                case (.up, _): CGVector(dx: 0, dy: -1)
                case (.down, _): CGVector(dx: 0, dy: 1)
                case (.left, .leftToRight), (.right, .rightToLeft): CGVector(dx: -1, dy: 0)
                case (.right, .leftToRight), (.left, .rightToLeft): CGVector(dx: 1, dy: 0)
                @unknown default: .zero
            }
        guard axisVector != .zero else { return nil }
        return items.lazy
            .compactMap { item -> (id: ID, score: CGFloat)? in
                guard item.id != current else { return nil }
                let dx = item.frame.midX - origin.x
                let dy = item.frame.midY - origin.y
                let primary = dx * axisVector.dx + dy * axisVector.dy
                let orthogonal = abs(dx * (-axisVector.dy) + dy * axisVector.dx)
                guard primary.isFinite, orthogonal.isFinite, primary > 0.5 else { return nil }
                return (item.id, primary + orthogonal * 2.5)
            }
            .min { lhs, rhs in lhs.score < rhs.score }?.id
    }

    private static func coordinates<ID: Equatable>(of target: ID, in rows: [[ID]]) -> (row: Int, column: Int)? {
        rows.enumerated().lazy.compactMap { rowIndex, row in
            row.firstIndex(of: target).map { columnIndex in (rowIndex, columnIndex) }
        }.first
    }

    private static func verticalStep<ID>(
        in rows: [[ID]],
        from location: (row: Int, column: Int),
        rowDelta: Int,
        boundary: RovingBoundary,
    ) -> ID? {
        let indices = Array(rows.indices)
        guard let targetRow = step(in: indices, current: location.row, offset: rowDelta, boundary: boundary) else {
            return nil
        }
        let rowItems = rows[targetRow]
        let clampedColumn = min(max(0, location.column), rowItems.count - 1)
        return rowItems[clampedColumn]
    }
}

extension View {
    public func onRovingMoveCommand(
        axes: Axis.Set = [.vertical, .horizontal],
        perform: @escaping @MainActor (RovingDelta) -> Bool,
    ) -> some View {
        modifier(RovingMoveModifier(axes: axes, perform: perform))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct RovingMoveModifier: ViewModifier {
    let axes: Axis.Set
    let perform: @MainActor (RovingDelta) -> Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content
            .onMoveCommand { direction in
                guard isEnabled else { return }
                let delta: RovingDelta? =
                    switch (direction, layoutDirection) {
                        case (.up, _) where axes.contains(.vertical): .up
                        case (.down, _) where axes.contains(.vertical): .down
                        case (.left, .leftToRight) where axes.contains(.horizontal): .left
                        case (.left, .rightToLeft) where axes.contains(.horizontal): .right
                        case (.right, .leftToRight) where axes.contains(.horizontal): .right
                        case (.right, .rightToLeft) where axes.contains(.horizontal): .left
                        default: nil
                    }
                if let delta {
                    _ = perform(delta)
                }
            }
            .onKeyPress(keys: [.home, .end, .pageUp, .pageDown], phases: [.down, .repeat]) { press in
                guard isEnabled, press.modifiers.isDisjoint(with: [.command, .control, .option]) else {
                    return .ignored
                }
                let delta: RovingDelta? =
                    switch press.key {
                        case .home: .home
                        case .end: .end
                        case .pageUp where axes.contains(.vertical): .pageUp()
                        case .pageDown where axes.contains(.vertical): .pageDown()
                        default: nil
                    }
                guard let delta else { return .ignored }
                return perform(delta) ? .handled : .ignored
            }
    }
}
