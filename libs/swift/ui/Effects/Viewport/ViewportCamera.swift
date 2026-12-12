public import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportCamera: Sendable {
    public let clipFromWorld: simd_float4x4
    public let worldFromClip: simd_float4x4
    public let forward: SIMD3<Float>
    public let nearCenter: SIMD3<Float>

    public init?(clipFromWorld: simd_float4x4) {
        let inverse = clipFromWorld.inverse
        let near = inverse * SIMD4<Float>(0, 0, 0, 1)
        let middle = inverse * SIMD4<Float>(0, 0, 0.5, 1)
        let center = near.xyz / near.w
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
            nearCenter = center
        default: return nil
        }
    }

    var uniforms: [SIMD4<Float>] {
        let (a, b, c, d) = clipFromWorld.columns
        let (e, f, g, h) = worldFromClip.columns
        return [a, b, c, d, e, f, g, h, SIMD4(forward, 0), SIMD4(nearCenter, 0)]
    }

    public func jittered(pixels: SIMD2<Float>, extent: SIMD2<Float>) -> Self? {
        let offset = pixels * SIMD2(2, -2) / extent
        let (a, b, c, d) = clipFromWorld.columns
        let translation = SIMD4(offset.x, offset.y, 0, 0)
        return Self(clipFromWorld: simd_float4x4(columns: (a + translation * a.w, b + translation * b.w, c + translation * c.w, d + translation * d.w)))
    }

    public static func jitter(sample: UInt32) -> SIMD2<Float> {
        let index = sample &+ 1
        let baseTwo = Float(index.bitReversed) / 4_294_967_296
        let powers = sequence(first: (number: index, weight: Float(1) / 3)) { entry in entry.number > 0 ? (entry.number / 3, entry.weight / 3) : nil }
        let baseThree = powers.reduce(Float.zero) { sum, entry in sum + Float(entry.number % 3) * entry.weight }
        return SIMD2(baseTwo - 0.5, baseThree - 0.5)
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

    var uniforms: [SIMD4<Float>] { [SIMD4(origin, 0), SIMD4(xAxis, 0), SIMD4(yAxis, 0)] }
}

extension SIMD4 where Scalar == Float { fileprivate var xyz: SIMD3<Float> { SIMD3(x, y, z) } }

extension UInt32 {
    fileprivate var bitReversed: Self {
        let pairs = ((self & 0x5555_5555) << 1) | ((self >> 1) & 0x5555_5555)
        let nibbles = ((pairs & 0x3333_3333) << 2) | ((pairs >> 2) & 0x3333_3333)
        let bytes = ((nibbles & 0x0F0F_0F0F) << 4) | ((nibbles >> 4) & 0x0F0F_0F0F)
        return bytes.byteSwapped
    }
}
