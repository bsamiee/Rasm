internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable(tag: "action") public enum WindowArrangement: Hashable, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Cascade: Hashable, Sendable {
        public var inset: CGSize = .zero
        public var offset: CGVector = CGVector(dx: 28, dy: 28)
        public var width: ProportionalSize = .fraction(ratio: 0.65)
        public var height: ProportionalSize = .fraction(ratio: 0.72)
    }

    case tile(lineLength: Int? = nil, direction: Direction = .right, reverseLines: Bool = false)
    case cascade(Cascade)
    case reverse

    public func frames<ID: Hashable>(
        of windows: [(id: ID, frame: CGRect)], in bounds: CGRect, gap: CGSize = .zero, minimumSize: (ID) -> CGSize = { _ in .zero }, maximumSize: (ID) -> CGSize? = { _ in nil }
    ) -> [ID: CGRect] {
        var sized: [(id: ID, least: CGSize, most: CGSize?)] { bounds.isFiniteNonEmpty ? windows.map { window in (window.id, minimumSize(window.id), maximumSize(window.id)) } : [] }
        let placed: [(ID, CGRect)] =
            switch self {
            case .tile(let count, let direction, let reverse):
                tiled(sized, in: bounds, columns: count ?? Int(Double(windows.count).squareRoot().rounded(.up)), gap: gap.nonnegative, direction: direction, reverseLines: reverse)
            case .cascade(let cascade): cascade.placing(sized, in: bounds)
            case .reverse: zip(windows, windows.reversed()).map { window, source in (window.id, source.frame) }
            }
        return Dictionary(placed, uniquingKeysWith: { _, last in last })
    }

    private func tiled<ID>(_ windows: [(id: ID, least: CGSize, most: CGSize?)], in area: CGRect, columns: Int, gap spacing: CGSize, direction: Direction, reverseLines: Bool) -> [(ID, CGRect)] {
        let (bounds, upright) = (area.facing(direction), direction.outward.inverted())
        func oriented(_ size: CGSize) -> CGSize { CGSize(width: size[keyPath: direction.axis.length], height: size[keyPath: direction.axis.opposite.length]) }
        let gap = oriented(spacing)
        let track = { (constraints: [SpanConstraint], start: CGFloat, extent: CGFloat, gap: CGFloat) in constraints.spans(in: extent, gap: gap).stacked(from: start, gap: gap) }
        let rows = windows.map { (id: $0.id, least: oriented($0.least), most: $0.most.map(oriented)) }.chunks(ofCount: max(1, columns))
        let heights = rows.map { row in SpanConstraint(min: row.lazy.map(\.least.height).max() ?? 0, max: row.lazy.compactMap(\.most?.height).min() ?? .infinity) }
        let lines = track(heights, bounds.minY, bounds.height, gap.height)
        return zip(rows, lines).flatMap { row, line in
            zip(row, track(row.map { window in SpanConstraint(min: window.least.width, max: Double(window.most?.width ?? .infinity)) }, bounds.minX, bounds.width, gap.width)).map { window, column in
                let cell = CGRect(x: column.start, y: line.start, width: column.length, height: line.length)
                return (window.id, (reverseLines ? cell.flipped(in: bounds).offsetBy(dx: bounds.minX, dy: bounds.minY) : cell).applying(upright))
            }
        }
    }
}

extension WindowArrangement.Cascade {
    func placing<ID>(_ windows: [(id: ID, least: CGSize, most: CGSize?)], in bounds: CGRect) -> [(ID, CGRect)] {
        let offset = offset.finiteOrZero
        let base = CGSize(width: width.resolved(in: bounds.width, ratios: 0...1) ?? bounds.width, height: height.resolved(in: bounds.height, ratios: 0...1) ?? bounds.height)
        let placements = windows.lazy.reductions((step: CGFloat.zero, frame: CGRect.zero)) { previous, window in
            let desired = CGSize(width: max(0, min(base.width, window.most?.width ?? bounds.width)), height: max(0, min(base.height, window.most?.height ?? bounds.height)))
            let fitted = CGRect(origin: bounds.origin, size: desired).clamped(to: bounds, minSize: window.least).size
            let room = CGSize(width: bounds.width - fitted.width, height: bounds.height - fitted.height).nonnegative
            let margin = inset.nonnegative.capped(to: room)
            let start = CGPoint(x: bounds.minX + (offset.dx < 0 ? room.width - margin.width : margin.width), y: bounds.minY + (offset.dy < 0 ? room.height - margin.height : margin.height))
            let step = previous.step * abs(offset.dx) <= room.width - margin.width && previous.step * abs(offset.dy) <= room.height - margin.height ? previous.step : 0
            return (step + 1, CGRect(origin: CGPoint(x: start.x + step * offset.dx, y: start.y + step * offset.dy), size: fitted))
        }
        return zip(windows, placements.dropFirst()).map { window, placement in (window.id, placement.frame) }
    }
}
