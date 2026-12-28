public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Glitch {
    public func plan(
        of picture: any MTLTexture, following motion: (any MTLTexture)? = nil, coverages: [imaging_glitch_role: any MTLTexture] = [:], into torn: any MTLTexture, moves: (any MTLTexture)? = nil
    ) -> Pass.Plan {
        let read: [imaging_glitch_role: (any MTLTexture)?] = [.picture: picture, .motion: motion]
        let written: [imaging_glitch_role: (any MTLTexture)?] = [.torn: torn, .moves: moves]
        return Pass.Plan(
            imaging_glitch_plan, self, reading: read.compactMapValues(\.self).merging(coverages) { own, _ in own }.mapValues { .texture($0) },
            writing: written.compactMapValues(\.self).mapValues { .texture($0) }, library: .imaging)
    }
}
