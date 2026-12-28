public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_foreground {
    public static let standard = Self(smoothness: 0.005, edge_weight: 1, sweeps: 1)

    public func plan(of picture: any MTLTexture, matte: any MTLTexture, giving role: imaging_foreground_role = .cutout, into colors: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_foreground_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .matte: .texture(matte)]
        return Pass.Plan(unsafe imaging_foreground_plan, self, reading: reading, writing: [role: .texture(colors)], library: .imaging)
    }
}
