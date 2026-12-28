public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_difference {
    public init(
        within reach: UInt32, pixelsPerDegree: Float = 0, over region: shading_sample_region = .init(), encoding: shading_color_encoding = .init(), alignment: packed_float3x2 = .init(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero))
    ) { self.init(alignment: alignment, encoding: encoding, reach: reach, region: region, pixels_per_degree: pixelsPerDegree) }

    public func plan(from first: any MTLTexture, to second: any MTLTexture, in selection: (any MTLTexture)? = nil, motion: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        Pass.Plan(
            unsafe imaging_difference_plan, self, reading: [imaging_difference_role.first: .texture(first), .second: .texture(second), .selection: selection.map { mask in .texture(mask) }, .motion: motion.map { .texture($0) }],
            writing: [.picture: .texture(picture)], library: .imaging)
    }

    public static func registered(
        from first: any MTLTexture, to second: any MTLTexture, within reach: UInt32 = 0, pixelsPerDegree: Float = 0, in selection: (any MTLTexture)? = nil, into picture: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let motion = try ImageGPU.surface(first)
        return [
            .plan(imaging_flow.footage.plan(from: first, to: second, forward: motion)),
            .plan(Self(within: reach, pixelsPerDegree: pixelsPerDegree).plan(from: first, to: second, in: selection, motion: motion, into: picture))
        ]
    }
}
