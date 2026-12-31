public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_kuwahara {
    public func plan(
        of picture: any MTLTexture, radii: (any MTLTexture)? = nil, regions: (any MTLTexture)? = nil, along form: (any MTLTexture)? = nil, into target: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        let region: imaging_kuwahara_role =
            switch regions?.pixelFormat.layout.sampled {
            case .uint?: .labels
            case .float?, nil: .numbers
            case let sampled?: throw .refused(.init(.unfit, at: "regions", stating: "Regions are read as unsigned numbers or as shares, and these are sampled as \(sampled.rawValue)"))
            }
        return Pass.Plan(unsafe imaging_kuwahara_plan, self, sampling: [.picture: picture, .radii: radii, region: regions, .form: form], writing: [.finished: target])
    }
}
