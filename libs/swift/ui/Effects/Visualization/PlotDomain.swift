internal import Algorithms
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct PlotRegion: Equatable, Sendable {
    public let minimum: SIMD2<Float>
    public let extent: SIMD2<Float>

    public init(minimum: SIMD2<Float>, extent: SIMD2<Float>) throws(RenderingError) {
        let corners = (pointwiseMin(minimum, minimum + extent), pointwiseMax(minimum, minimum + extent))
        let size = corners.1 - corners.0
        try RenderingError.require([corners.0.x, corners.0.y, size.x, size.y].allSatisfy(\.isFinite), .parameters)
        self.minimum = corners.0
        self.extent = size
    }

    public var isEmpty: Bool { extent.x == 0 || extent.y == 0 }

    var packed: SIMD4<Float> { SIMD4(lowHalf: minimum, highHalf: extent).axes }
}

public struct VisualizationRamp: Sendable {
    public let stops: [SIMD4<Float>]

    public init(_ stops: [SIMD4<Float>]) throws(RenderingError) {
        try RenderingError.require(stops.allSatisfy { color in color.indices.allSatisfy { color[$0].isFinite } }, .parameters)
        self.stops = stops.isEmpty ? [.zero] : stops.map { color in SIMD4(color.x, color.y, color.z, min(max(color.w, 0), 1)) }
    }

    var count: UInt32 { UInt32(clamping: stops.count) }

    var knots: [field_knot] {
        let last = Float(max(stops.count - 1, 1))
        return stops.enumerated().map { index, color in field_knot(at: Float(index) / last, value: color) }
    }

    func faded(to opacity: Float) throws(RenderingError) -> Self { try Self(stops.map { color in SIMD4(color.x, color.y, color.z, color.w * opacity) }) }
}

extension ChartVisualization {
    public struct DensityGrid: Sendable {
        public enum Shape: Sendable {
            case rectangular
            case hexagonal
        }

        public let origin: SIMD2<Float>
        public let dimensions: SIMD2<UInt32>
        public let cellSize: Float
        public let shape: Shape

        public init(origin: SIMD2<Float>, dimensions: SIMD2<UInt32>, cellSize: Float, shape: Shape = .rectangular) throws(RenderingError) {
            try RenderingError.require(origin.x.isFinite && origin.y.isFinite && cellSize.isFinite && cellSize >= 0, .parameters)
            let cells = pointwiseMax(dimensions, SIMD2(repeating: 1))
            let single = SIMD4(lowHalf: origin, highHalf: .zero).axes
            (self.origin, self.cellSize) = cellSize.isNormal ? (origin, cellSize) : (single.lowHalf, max(single.z / Float(cells.x), single.w / Float(cells.y)))
            self.dimensions = cells
            self.shape = shape
        }
    }
}

extension RasterVisualization {
    public struct TerrainLight: Sendable {
        public let toward: SIMD3<Float>
        public let weight: Float

        public init(toward: SIMD3<Float>, weight: Float = 1) throws(RenderingError) {
            try RenderingError.require(toward.indices.allSatisfy { toward[$0].isFinite } && weight.isFinite, .parameters)
            let peak = simd_reduce_max(simd_abs(toward))
            let (direction, share) = peak > 0 ? (toward / peak, max(weight, 0)) : (SIMD3(0, 0, 1), 0)
            self.toward = direction / (direction * direction).sum().squareRoot()
            self.weight = share
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD4<Float> {
    fileprivate var axes: Self {
        let magnitude = pointwiseMax(simd_abs(lowHalf), simd_abs(lowHalf + highHalf))
        let margin = 0.05 * pointwiseMax(magnitude, SIMD2(repeating: 1))
        let isFlat = highHalf .<= pointwiseMax(magnitude * .ulpOfOne, SIMD2(repeating: .leastNormalMagnitude))
        return Self(lowHalf: lowHalf.replacing(with: lowHalf - margin, where: isFlat), highHalf: highHalf.replacing(with: 2 * margin, where: isFlat))
    }
}

extension ClosedRange<Float> {
    func axis() throws(RenderingError) -> SIMD2<Float> {
        let region = try PlotRegion(minimum: SIMD2(lowerBound, 0), extent: SIMD2(upperBound - lowerBound, 1)).packed
        return SIMD2(region.x, region.z)
    }

    func scale() throws(RenderingError) -> value_scale {
        let (lowest, span) = (try axis().x, try axis().y)
        return value_scale(from: lowest, to: lowest + span)
    }

    func share(of value: Float) -> Float {
        let extent = Double(upperBound) - Double(lowerBound)
        return extent.isFinite && extent > 0 ? Float((Double(value) - Double(lowerBound)) / extent) : value > upperBound ? 1 : 0
    }
}

extension Array {
    func separated(by span: (Element) -> Range<Float>) -> [(element: Element, span: Range<Float>)] {
        let ordered = map { element in (element: element, span: span(element)) }.filter { entry in entry.span.lowerBound.isFinite && entry.span.upperBound.isFinite }.sorted { first, second in
            first.span.lowerBound < second.span.lowerBound
        }
        let ends = ordered.lazy.reductions(-Float.greatestFiniteMagnitude) { end, entry in Swift.max(end, entry.span.upperBound) }
        return zip(ordered, ends).compactMap { entry, end in
            let start = Swift.max(entry.span.lowerBound, end)
            return start < entry.span.upperBound ? (entry.element, start..<entry.span.upperBound) : nil
        }
    }
}
