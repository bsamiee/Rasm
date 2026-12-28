public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_color_planes: ImageKernel {
    public static let function = "imaging_color_planes_joined"

    public func passes(luma: any MTLTexture, chroma: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [luma], sampling: [chroma])]
    }

    public func passes(splitting source: any MTLTexture, luma: any MTLTexture, chroma: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], luma, sampling: [chroma])
        try RenderingError.requireDisjoint([source], from: chroma)
        let limit = Int(imaging_color_planes_limit.ratio.rawValue)
        try RenderingError.require([(source.width, chroma.width), (source.height, chroma.height)].allSatisfy { full, coarse in (1...limit).contains((full - 1) / coarse + 1) }, .matchingExtent)
        let grid = MTLSize(width: max(luma.width, chroma.width), height: max(luma.height, chroma.height), depth: 1)
        return [ImageGPU.kernel("imaging_color_planes_split", into: luma, alsoWriting: [chroma], reading: [source], buffers: [.value(self)], grid: .threads(grid))]
    }
}
