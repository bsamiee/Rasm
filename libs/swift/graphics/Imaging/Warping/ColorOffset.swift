public import ImagingLayout
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_color_offset {
    public func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_color_offset_role: Pass.Plan.Resource?], from origin: shading_kernel_origin = .init(), in whole: shading_kernel_origin = .init(),
        writing: [imaging_color_offset_role: Pass.Plan.Resource] = [:]
    ) -> Pass.Plan {
        var record = self
        (record.origin, record.whole) = (origin, whole)
        return Pass.Plan(unsafe imaging_color_offset_plan, record, size: size, reading: reading, writing: writing, library: .imaging)
    }
}
