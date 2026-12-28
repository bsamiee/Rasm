public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_peak_key {
    public func plan(of picture: any MTLTexture, into matte: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_peak_key_plan, self, reading: [imaging_peak_key_role.picture: .texture(picture)], writing: [.matte: .texture(matte)], library: .imaging)
    }
}
