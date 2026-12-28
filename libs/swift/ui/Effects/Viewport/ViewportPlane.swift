internal import ShadingLayout
internal import ViewportLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportPlane: Sendable {
    public let origin: SIMD3<Float>
    public let xAxis: SIMD3<Float>
    public let yAxis: SIMD3<Float>

    public init?(origin: SIMD3<Float>, normal: SIMD3<Float>, xAxis: SIMD3<Float>) {
        let n = simd_double(normal)
        let up = simd_cross(n, simd_double(xAxis))
        switch simd_length_squared(up) {
        case Double.leastNonzeroMagnitude...Double.greatestFiniteMagnitude where origin.x.isFinite && origin.y.isFinite && origin.z.isFinite:
            self.origin = origin
            self.xAxis = SIMD3<Float>(simd_normalize(simd_cross(up, n)))
            yAxis = SIMD3<Float>(simd_normalize(up))
        default: return nil
        }
    }

    var uniforms: viewport_plane { .init(origin: packed_float3(origin), across: packed_float3(xAxis), up: packed_float3(yAxis)) }
}
