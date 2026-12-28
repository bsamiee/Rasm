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
