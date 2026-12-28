public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_slit_scan {
    public func plan(of picture: any MTLTexture, into shown: any MTLTexture, on stream: Pass.Plan.Stream? = nil, step: Int? = nil) -> Pass.Plan {
        Pass.Plan(
            unsafe imaging_slit_scan_plan, self, reading: [imaging_slit_scan_role.picture: .texture(picture)], writing: [.shown: .texture(shown)], stream: stream, step: step, library: .imaging)
    }
}
