internal import EffectsLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportCamera: Sendable {
    public enum DepthOrder: Equatable, Sendable {
        case forward
        case reversed

        internal var cleared: Float { self == .forward ? 1 : 0 }
    }

    public let clipFromWorld: simd_float4x4
    public let order: DepthOrder

    public init?(clipFromWorld: simd_float4x4, order: DepthOrder? = nil) {
        let rows = clipFromWorld.transpose
        let (stored, weight) = (rows.columns.2, rows.columns.3)
        let divisor = simd_length_squared(weight.xyz)
        let start = divisor > 0 ? stored.w - simd_dot(stored.xyz, weight.xyz) / divisor * weight.w : simd_dot(stored.xyz, simd_cross(rows.columns.0.xyz, rows.columns.1.xyz))
        let numbers = [rows.columns.0, rows.columns.1, stored, weight].flatMap { row in [row.x, row.y, row.z, row.w] }
        switch clipFromWorld {
        case let matrix where numbers.allSatisfy(\.isFinite) && start != 0 && simd_length_squared(rows.columns.0.xyz) > 0 && simd_length_squared(rows.columns.1.xyz) > 0:
            self.clipFromWorld = matrix
            self.order = order ?? (start < 0 ? .forward : .reversed)
        default: return nil
        }
    }

    public func view(width: Int, height: Int, jitter: SIMD2<Float> = .zero) throws(RenderingError) -> metal_depth_view {
        try metal_depth_view(clipFromWorld: clipFromWorld, width: width, height: height, cleared: order.cleared, jitter: jitter)
    }

    internal func view(of target: any MTLTexture) throws(RenderingError) -> metal_depth_view { try view(width: target.width, height: target.height) }

    public func jittered(pixels: SIMD2<Float>, extent: SIMD2<Float>) -> Self? {
        let offset = pixels * SIMD2(2, -2) / extent
        let (a, b, c, d) = clipFromWorld.columns
        let translation = SIMD4(offset.x, offset.y, 0, 0)
        return Self(clipFromWorld: simd_float4x4(columns: (a + translation * a.w, b + translation * b.w, c + translation * c.w, d + translation * d.w)), order: order)
    }

    public static func jitter(sample: UInt32) -> SIMD2<Float> {
        let index = sample &+ 1
        func radicalInverse(_ base: UInt32) -> Float {
            let scale = 1 / Double(base)
            let first = (digits: index, weight: scale)
            let places = sequence(first: first) { place -> (digits: UInt32, weight: Double)? in place.digits < base ? nil : (place.digits / base, place.weight * scale) }
            return Float(places.reduce(0.0) { sum, place in sum.addingProduct(Double(place.digits % base), place.weight) })
        }
        return SIMD2(radicalInverse(2), radicalInverse(3)) - 0.5
    }
}

public struct ViewportPlane: Sendable {
    public let origin: SIMD3<Float>
    public let xAxis: SIMD3<Float>
    public let yAxis: SIMD3<Float>

    public init?(origin: SIMD3<Float>, normal: SIMD3<Float>, xAxis: SIMD3<Float>) {
        let n = simd_normalize(normal)
        let tangent = xAxis - n * simd_dot(n, xAxis)
        let span = simd_length(tangent)
        switch span {
        case Float.leastNonzeroMagnitude...Float.greatestFiniteMagnitude where origin.x.isFinite && origin.y.isFinite && origin.z.isFinite:
            self.origin = origin
            self.xAxis = tangent / span
            yAxis = simd_cross(n, tangent / span)
        default: return nil
        }
    }

    var uniforms: shader_view_plane { .init(origin: origin, across: xAxis, up: yAxis) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD4 where Scalar == Float { fileprivate var xyz: SIMD3<Float> { SIMD3(x, y, z) } }
