public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout
public import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension metal_depth_view {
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
            camera: metal_camera_parameters(
                view_to_world: metal_packed_float4x4(rows: (axis(right.axis, 0), axis(up.axis, 0), axis(-heading, 0), axis(origin, 1))),
                lens: metal_projection_parameters(
                    kind: perspective ? .rectilinear : .orthographic, upright: 1, width: UInt32(width), height: UInt32(height), across: .clamp, down: .clamp, center: SIMD2<Float>(center),
                    size: SIMD2<Float>(size), has_distortion: 0, distortion: metal_lens_distortion_parameters(), sweep: 0, focal_ratio: 0, panini: .zero, alpha: 0)),
            depth: metal_depth_coding(scale: Float(coding.x), offset: Float(coding.y), empty: cleared, reciprocal: perspective ? 1 : 0), jitter: jitter)
    }

    private static var largestSkew: Double { 1e-3 }
}

extension Render_occlusion: ImageKernel {
    public static let function = "render_occlusion"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        let lengths: [Float] = [occlusion.radius, occlusion.thickness, occlusion.power]
        try RenderingError.require(lengths.allSatisfy { $0.isFinite && $0 >= 0 } && occlusion.slices > 0 && occlusion.steps > 0, .parameters)
    }

    public func passes(
        from source: any MTLTexture, positions: any MTLTexture, normals: (any MTLTexture)? = nil, filter: metal_occlusion_filter, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try validate(into: target)
        try ImageGPU.match([source, positions] + [normals].compactMap(\.self), target)
        try ImageGPU.requireWork(2 * Int(occlusion.slices) * Int(occlusion.steps), into: target)
        let measured = try ImageGPU.surface(target)
        var record = self
        record.has_normals = normals == nil ? 0 : 1
        return [
            ImageGPU.kernel(Self.function, into: measured, reading: [positions, normals ?? positions], buffers: [.value(record)]),
            ImageGPU.kernel("filter_occlusion", into: target, reading: [measured, positions, source], buffers: [.value(filter)])
        ]
    }
}

extension Render_shadow: ImageKernel {
    public static let function = "render_shadow"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        let most = UInt32(render_shadow_most_samples)
        try RenderingError.require((1...most).contains(samples), .capacity(Int(samples), limit: Int(most)))
        let longest = UInt32(render_shadow_most_steps)
        try RenderingError.require((1...longest).contains(contact.steps), .capacity(Int(contact.steps), limit: Int(longest)))
        try RenderingError.require(reach.isFinite && reach >= 0 && strength.isFinite, .parameters)
    }

    public func passes(from source: any MTLTexture, positions: any MTLTexture, normals: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try validate(into: target)
        try ImageGPU.match([source, positions] + [normals].compactMap(\.self), target)
        try ImageGPU.requireWork(Int(samples) * Int(contact.steps), into: target)
        var record = self
        record.has_normals = normals == nil ? 0 : 1
        return [ImageGPU.kernel(Self.function, into: target, reading: [positions, normals ?? positions, source], buffers: [.value(record)])]
    }
}
