internal import Algorithms
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowArrangement: Hashable, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Cascade: Hashable, Sendable {
        public var offset: CGVector = CGVector(dx: 28, dy: 28)
        public var width: ProportionalSize = .fraction(ratio: 0.65)
        public var height: ProportionalSize = .fraction(ratio: 0.72)
    }

    case tile(columns: Int? = nil)
    case cascade(Cascade = Cascade())
    case reverse

    public func frames<ID: Hashable>(
        of windows: [(id: ID, frame: CGRect)], in bounds: CGRect, gap: Double = 0, minimumSize: (ID) -> CGSize = { _ in .zero }, maximumSize: (ID) -> CGSize? = { _ in nil }
    ) -> [ID: CGRect] {
        var sized: [(id: ID, least: CGSize, most: CGSize?)] { bounds.isFiniteNonEmpty ? windows.map { window in (window.id, minimumSize(window.id), maximumSize(window.id)) } : [] }
        let placed: [(ID, CGRect)] =
            switch self {
            case .tile(let columns): tiled(sized, in: bounds, columns: columns ?? Int(Double(windows.count).squareRoot().rounded(.up)), gap: gap.isFinite ? max(0, gap) : 0)
            case .cascade(let cascade): cascade.placing(sized, in: bounds)
            case .reverse: zip(windows, windows.reversed()).map { window, source in (window.id, source.frame) }
            }
        return Dictionary(placed, uniquingKeysWith: { _, last in last })
    }

    private func tiled<ID>(_ windows: [(id: ID, least: CGSize, most: CGSize?)], in bounds: CGRect, columns: Int, gap: Double) -> [(ID, CGRect)] {
        let track = { (constraints: [SpanConstraint], start: CGFloat, extent: CGFloat) in constraints.spans(in: extent, gap: gap).stacked(from: start, gap: gap) }
        let rows = windows.chunks(ofCount: max(1, columns))
        let lines = track(
            rows.map { row in SpanConstraint(min: Double(row.lazy.map(\.least.height).max() ?? 0), max: Double(row.lazy.compactMap(\.most?.height).min() ?? .infinity)) }, bounds.minY, bounds.height)
        return zip(rows, lines).flatMap { row, line in
            zip(row, track(row.map { window in SpanConstraint(min: window.least.width, max: Double(window.most?.width ?? .infinity)) }, bounds.minX, bounds.width)).map { window, column in
                (window.id, CGRect(x: column.start, y: line.start, width: column.length, height: line.length))
            }
        }
    }
}

extension WindowArrangement.Cascade {
    fileprivate func placing<ID>(_ windows: [(id: ID, least: CGSize, most: CGSize?)], in bounds: CGRect) -> [(ID, CGRect)] {
        let offset = offset.finiteOrZero
        let base = CGSize(width: width.resolved(in: bounds.width, ratios: 0...1) ?? bounds.width, height: height.resolved(in: bounds.height, ratios: 0...1) ?? bounds.height)
        let placements = windows.lazy.reductions((step: CGFloat.zero, frame: CGRect.zero)) { previous, window in
            let desired = CGSize(width: max(0, min(base.width, window.most?.width ?? bounds.width)), height: max(0, min(base.height, window.most?.height ?? bounds.height)))
            let fitted = CGRect(origin: bounds.origin, size: desired).clamped(to: bounds, minSize: window.least).size
            let start = CGPoint(x: offset.dx < 0 ? bounds.maxX - fitted.width : bounds.minX, y: offset.dy < 0 ? bounds.maxY - fitted.height : bounds.minY)
            let step = previous.step * abs(offset.dx) <= bounds.width - fitted.width && previous.step * abs(offset.dy) <= bounds.height - fitted.height ? previous.step : 0
            return (step + 1, CGRect(origin: CGPoint(x: start.x + step * offset.dx, y: start.y + step * offset.dy), size: fitted))
        }
        return zip(windows, placements.dropFirst()).map { window, placement in (window.id, placement.frame) }
    }
}
