public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_difference {
    public init(
        within reach: UInt32, over region: shading_sample_region = .init(), encoding: shading_color_encoding = .init(),
        alignment: packed_float3x2 = .init(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero))
    ) {
        self.init(alignment: alignment, encoding: encoding, reach: reach, region: region)
    }

    public func plan(from first: any MTLTexture, to second: any MTLTexture, in selection: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        Pass.Plan(
            unsafe imaging_difference_plan, self, reading: [imaging_difference_role.first: .texture(first), .second: .texture(second), .selection: selection.map { mask in .texture(mask) }],
            writing: [.picture: .texture(picture)], library: .imaging)
    }
}
