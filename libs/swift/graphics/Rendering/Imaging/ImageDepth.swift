public import ShadingLayout
public import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DepthView {
    public init(clipFromWorld: simd_float4x4, width: Int, height: Int, cleared: Float, jitter: SIMD2<Float> = .zero) throws(RenderingError) {
        let rows = simd_double4x4(simd_double(clipFromWorld.columns.0), simd_double(clipFromWorld.columns.1), simd_double(clipFromWorld.columns.2), simd_double(clipFromWorld.columns.3)).transpose
        let divisor = simd_make_double3(rows.columns.3)
        let perspective = simd_length_squared(divisor) > 0
        let (across, down, stored, weight) = (rows * (1 / (perspective ? simd_length(divisor) : rows.columns.3.w))).columns
        let near = 1 - Double(cleared)
        let away = simd_make_double3(perspective ? weight : stored * (1 - 2 * near))
        let heading = simd_normalize(away)
        func aligned(_ row: SIMD4<Double>) -> (axis: SIMD3<Double>, scale: Double, shift: Double) {
            let shift = simd_dot(simd_make_double3(row), heading)
            let lateral = simd_make_double3(row) - shift * heading
            return (simd_normalize(lateral), simd_length(lateral), shift)
        }
        let (right, up, depth) = (aligned(across), aligned(down), aligned(stored))
        let planes = simd_double3x3(simd_make_double3(across), simd_make_double3(down), simd_make_double3(perspective ? weight : stored)).transpose
        let origin = planes.inverse * SIMD3(-across.w, -down.w, perspective ? -weight.w : near - stored.w)
        let start = simd_dot(simd_make_double3(stored), origin) + stored.w
        let coding = perspective ? SIMD2(1, -depth.shift) / start : SIMD2(1, -start) / depth.shift
        let size = SIMD2(2 / right.scale, 2 / up.scale)
        let center = SIMD2(-right.shift / right.scale, -up.shift / up.scale)
        let skew = max(abs(simd_dot(right.axis, up.axis)), depth.scale / simd_length(simd_make_double3(stored)))
        let numbers = [origin.x, origin.y, origin.z, coding.x, coding.y, size.x, size.y, center.x, center.y, skew]
        try RenderingError.require(width > 0 && height > 0 && (cleared == 0 || cleared == 1) && numbers.allSatisfy(\.isFinite) && skew < Self.largestSkew, .parameters)
        let axis = { (vector: SIMD3<Double>, weight: Float) in SIMD4(SIMD3<Float>(vector), weight) }
        self.init(
            camera: CameraParameters(
                viewToWorld: PackedFloat4x4(rows: (axis(right.axis, 0), axis(up.axis, 0), axis(-heading, 0), axis(origin, 1))),
                lens: ProjectionParameters(
                    kind: perspective ? .rectilinear : .orthographic, upright: 1, width: UInt32(width), height: UInt32(height), across: .clamp, down: .clamp, center: SIMD2<Float>(center),
                    size: SIMD2<Float>(size), hasDistortion: 0, distortion: LensDistortionParameters(), sweep: 0, focalRatio: 0, panini: .zero, alpha: 0)),
            depth: DepthCoding(scale: Float(coding.x), offset: Float(coding.y), empty: cleared, reciprocal: perspective ? 1 : 0), jitter: jitter)
    }

    private static var largestSkew: Double { 1e-3 }
}
