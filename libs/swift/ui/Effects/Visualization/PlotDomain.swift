internal import Algorithms
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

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

extension ClosedRange<Float> {
    func axis() throws(RenderingError) -> SIMD2<Float> {
        let extent = upperBound - lowerBound
        try RenderingError.require(lowerBound.isFinite && extent.isFinite, .parameters)
        let magnitude = Swift.max(abs(lowerBound), abs(upperBound))
        let margin = 0.05 * Swift.max(magnitude, 1)
        return extent > Swift.max(magnitude * .ulpOfOne, .leastNormalMagnitude) ? SIMD2(lowerBound, extent) : SIMD2(lowerBound - margin, 2 * margin)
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
