public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [EDGES] ---------------------------------------------------------------------------

extension imaging_edge_matte {
    public func plan(of picture: any MTLTexture, into matte: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_edge_matte_plan, self, reading: [imaging_edge_matte_role.picture: .texture(picture)], writing: [.matte: .texture(matte)], library: .imaging)
    }
}

// --- [PLANES] --------------------------------------------------------------------------

extension imaging_color_planes: ImageKernel {
    public static let function = "imaging_color_planes_joined"

    public func passes(luma: any MTLTexture, chroma: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [luma], sampling: [chroma])]
    }

    public func passes(splitting source: any MTLTexture, luma: any MTLTexture, chroma: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], luma)
        try RenderingError.requireDisjoint([source, luma], from: chroma)
        let limit = Int(imaging_color_planes_limit.imaging_color_planes_limit_ratio.rawValue)
        try RenderingError.require([(source.width, chroma.width), (source.height, chroma.height)].allSatisfy { full, coarse in (1...limit).contains((full - 1) / coarse + 1) }, .matchingExtent)
        return [ImageGPU.kernel("imaging_color_planes_split", into: luma, alsoWriting: [chroma], reading: [source], buffers: [.value(self)])]
    }
}
