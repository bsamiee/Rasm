internal import Algorithms
public import CoreGraphics

// --- [MODELS] --------------------------------------------------------------------------

public enum WindowArrangement: Hashable, Sendable {
    // --- [DEFAULTS]

    public struct CascadeMetrics: Hashable, Codable, Sendable {
        public static let standard = Self()

        public let offset: CGVector
        public let widthRatio: CGFloat
        public let heightRatio: CGFloat

        public init(offset: CGVector = CGVector(dx: 28, dy: 28), widthRatio: CGFloat = 0.65, heightRatio: CGFloat = 0.72) {
            self.offset = offset
            self.widthRatio = min(max(0, widthRatio), 1)
            self.heightRatio = min(max(0, heightRatio), 1)
        }
    }

    // --- [CASES]

    case tile(columns: Int? = nil)
    case cascade(offset: CGVector? = nil, size: CGSize? = nil)
    case reverse

    // --- [OPERATIONS]

    public func frames<ID: Hashable>(
        of windows: [(id: ID, frame: CGRect, minSize: CGSize, maxSize: CGSize?)], in bounds: CGRect, gap: Double = 0, cascadeMetrics: CascadeMetrics = .standard
    ) -> [ID: CGRect] {
        let gap = max(0, gap)
        let track = { (requests: [AxisSolveRequest], start: CGFloat, extent: CGFloat) -> [(start: Double, length: Double)] in requests.spans(in: extent, gap: gap).stacked(from: start, gap: gap) }
        let tiled = { (columns: Int?) -> [(ID, CGRect)] in
            let rows = bounds.isFiniteNonEmpty ? Array(windows.chunks(ofCount: max(1, min(windows.count, columns ?? Int(Double(windows.count).squareRoot().rounded(.up)))))) : []
            let lines = track(
                rows.map { row in AxisSolveRequest(min: Double(row.map(\.minSize.height).max() ?? 0), max: Double(row.compactMap(\.maxSize?.height).min() ?? .infinity)) }, bounds.minY, bounds.height)
            return zip(rows, lines).flatMap { row, line in
                zip(row, track(row.map { window in AxisSolveRequest(min: window.minSize.width, max: Double(window.maxSize?.width ?? .infinity)) }, bounds.minX, bounds.width)).map { window, column in
                    (window.id, CGRect(x: column.start, y: line.start, width: column.length, height: line.length))
                }
            }
        }
        let cascaded = { (delta: CGVector?, size: CGSize?) -> [(ID, CGRect)] in
            let offset = delta ?? cascadeMetrics.offset
            let base = size ?? CGSize(width: bounds.width * cascadeMetrics.widthRatio, height: bounds.height * cascadeMetrics.heightRatio)
            let placements = windows.lazy.reductions((step: CGFloat.zero, frame: CGRect.zero)) { previous, window in
                let desired = CGSize(width: max(0, min(base.width, window.maxSize?.width ?? bounds.width)), height: max(0, min(base.height, window.maxSize?.height ?? bounds.height)))
                let fitted = DisplayFrame.clampedRect(CGRect(origin: bounds.origin, size: desired), to: bounds, minSize: window.minSize).size
                let start = CGPoint(x: offset.dx < 0 ? bounds.maxX - fitted.width : bounds.minX, y: offset.dy < 0 ? bounds.maxY - fitted.height : bounds.minY)
                let step = previous.step * abs(offset.dx) <= bounds.width - fitted.width && previous.step * abs(offset.dy) <= bounds.height - fitted.height ? previous.step : 0
                return (step + 1, CGRect(origin: CGPoint(x: start.x + step * offset.dx, y: start.y + step * offset.dy), size: fitted))
            }
            return bounds.isFiniteNonEmpty && offset.dx.isFinite && offset.dy.isFinite ? zip(windows, placements.dropFirst()).map { window, placement in (window.id, placement.frame) } : []
        }
        let placed: [(ID, CGRect)] =
            switch self {
            case .tile(let columns): tiled(columns)
            case .cascade(let offset, let size): cascaded(offset, size)
            case .reverse: zip(windows, windows.reversed()).map { window, source in (window.id, source.frame) }
            }
        return Dictionary(placed, uniquingKeysWith: { _, last in last })
    }
}
