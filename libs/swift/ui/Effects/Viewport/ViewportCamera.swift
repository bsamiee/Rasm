internal import EffectsLayout
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
public import simd
internal import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportCamera: Sendable {
    public enum DepthOrder: Equatable, Sendable {
        case forward
        case reversed
    }

    public let clipFromWorld: simd_float4x4
    public let order: DepthOrder

    public init?(clipFromWorld: simd_float4x4, order: DepthOrder? = nil) {
        let columns = clipFromWorld.columns
        let rows = simd_double4x4(simd_double(columns.0), simd_double(columns.1), simd_double(columns.2), simd_double(columns.3)).transpose
        let (across, up, stored, weight) = rows.columns
        let (x, y, z, w) = (simd_make_double3(across), simd_make_double3(up), simd_make_double3(stored), simd_make_double3(weight))
        let normal = simd_cross(x, y)
        let divisor = simd_length_squared(w)
        let start: Double =
            switch divisor {
            case 0: simd_dot(z, normal) * weight.w
            case _ where simd_dot(w, normal) == 0: 0
            default: (stored.w * divisor).addingProduct(-simd_dot(z, w), weight.w)
            }
        let finite = [across, up, stored, weight].allSatisfy { row in row.indices.allSatisfy { row[$0].isFinite } }
        switch start {
        case _ where finite && start != 0:
            let inferred: DepthOrder =
                switch start.sign {
                case .minus: .forward
                case .plus: .reversed
                }
            self.clipFromWorld = clipFromWorld
            self.order = order ?? inferred
        default: return nil
        }
    }

    private var depthTest: (clear: Float, compare: MTLCompareFunction) {
        switch order {
        case .forward: (1, .lessEqual)
        case .reversed: (0, .greaterEqual)
        }
    }

    func depthState(on device: any MTLDevice, clip: MTLDepthClipMode = .clip) throws(RenderingError) -> RenderState {
        RenderState(depthStencil: try viewportDepthState(on: device, comparing: depthTest.compare), depthClip: clip)
    }

    public func view(width: Int, height: Int, jitter: SIMD2<Float> = .zero) throws(RenderingError) -> metal_depth_view {
        try metal_depth_view(clipFromWorld: clipFromWorld, width: width, height: height, cleared: depthTest.clear, jitter: jitter)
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
