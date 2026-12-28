internal import Algorithms
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct VisualizationRamp: Sendable {
    public let stops: [SIMD4<Float>]

    public init(_ stops: [SIMD4<Float>]) throws(RenderingError) {
        try RenderingError.require(stops.allSatisfy { color in color.indices.allSatisfy { color[$0].isFinite } }, .parameters)
        self.stops = stops.isEmpty ? [.zero] : stops.map { color in SIMD4(color.x, color.y, color.z, min(max(color.w, 0), 1)) }
    }

    var count: UInt32 { UInt32(clamping: stops.count) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ClosedRange<Float> {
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
