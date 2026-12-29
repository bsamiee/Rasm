public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_color_planes: ImageKernel {
    public static let function = "imaging_color_planes_joined"

    public func passes(luma: any MTLTexture, chroma: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.requireMatchingExtent([luma], target, sampling: [chroma])
        try RenderingError.requireDisjoint([luma, chroma], from: target)
        return [try Pass(self, into: target, reading: [luma, chroma])]
    }

    public func passes(splitting source: any MTLTexture, luma: any MTLTexture, chroma: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.requireMatchingExtent([source], luma, sampling: [chroma])
        try RenderingError.requireDisjoint([source, chroma], from: luma)
        try RenderingError.requireDisjoint([source], from: chroma)
        let limit = Int(imaging_color_planes_limit.ratio.rawValue)
        try RenderingError.require([(source.width, chroma.width), (source.height, chroma.height)].allSatisfy { full, coarse in (1...limit).contains((full - 1) / coarse + 1) }, .matchingExtent)
        let grid = MTLSize(width: max(luma.width, chroma.width), height: max(luma.height, chroma.height), depth: 1)
        return [Pass("imaging_color_planes_split", bindings: Pass.bindings([luma, chroma, source], buffers: [.value(self)]), library: .imaging, grid: .threads(grid))]
    }
}
