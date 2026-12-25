internal import EffectsLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportCamera: Sendable {
    public let clipFromWorld: simd_float4x4
    public let worldFromClip: simd_float4x4
    public let forward: SIMD3<Float>
    public let right: SIMD3<Float>
    public let nearCenter: SIMD3<Float>

    public init?(clipFromWorld: simd_float4x4) {
        let inverse = clipFromWorld.inverse
        let near = inverse * SIMD4<Float>(0, 0, 0, 1)
        let middle = inverse * SIMD4<Float>(0, 0, 0.5, 1)
        let center = near.xyz / near.w
        let edge = inverse * SIMD4<Float>(1, 0, 0, 1)
        let across = edge.xyz / edge.w - center
        let (a, b, c, _) = clipFromWorld.columns
        let nearNormal = SIMD3(a.z, b.z, c.z)
        let orientation = simd_dot(nearNormal, middle.xyz / middle.w - center)
        let direction = orientation > 0 ? nearNormal : -nearNormal
        let length = simd_length(direction)
        switch length {
        case Float.leastNonzeroMagnitude...Float.greatestFiniteMagnitude where orientation.isFinite && orientation != 0 && center.x.isFinite && center.y.isFinite && center.z.isFinite:
            self.clipFromWorld = clipFromWorld
            worldFromClip = inverse
            forward = direction / length
            right = simd_normalize(simd_cross(simd_cross(direction / length, across), direction / length))
            nearCenter = center
        default: return nil
        }
    }

    var uniforms: ViewCameraRecord { .init(projection: clipFromWorld, inverse: worldFromClip, forward: forward, right: right, origin: nearCenter) }

    public func jittered(pixels: SIMD2<Float>, extent: SIMD2<Float>) -> Self? {
        let offset = pixels * SIMD2(2, -2) / extent
        let (a, b, c, d) = clipFromWorld.columns
        let translation = SIMD4(offset.x, offset.y, 0, 0)
        return Self(clipFromWorld: simd_float4x4(columns: (a + translation * a.w, b + translation * b.w, c + translation * c.w, d + translation * d.w)))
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

    var uniforms: ViewPlaneRecord { .init(origin: origin, across: xAxis, up: yAxis) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD4 where Scalar == Float { fileprivate var xyz: SIMD3<Float> { SIMD3(x, y, z) } }
