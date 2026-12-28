public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [EDGES] ---------------------------------------------------------------------------

extension Edge_matte: SingleImageKernel {
    public static let function = "imaging_edge_matte"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(reach.isFinite && reach >= 0, .parameters) }
}

// --- [TONES] ---------------------------------------------------------------------------

extension Gain_encode: ImageKernel {
    public static let function = "gain_encode"

    public func passes(standard: any MTLTexture, alternate: any MTLTexture, into gain: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: gain, sampling: [standard, alternate])]
    }
}

extension Gain_decode: ImageKernel {
    public static let function = "gain_decode"

    public func passes(standard: any MTLTexture, gain: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, sampling: [standard, gain])]
    }
}

// --- [PLANES] --------------------------------------------------------------------------

extension Color_planes: ImageKernel {
    public static let function = "color_planes_joined"

    public func passes(luma: any MTLTexture, chroma: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [luma], sampling: [chroma])]
    }

    public func passes(splitting source: any MTLTexture, luma: any MTLTexture, chroma: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], luma)
        try RenderingError.requireDisjoint([source, luma], from: chroma)
        let limit = Int(Color_planes_limit.color_planes_limit_ratio.rawValue)
        try RenderingError.require([(source.width, chroma.width), (source.height, chroma.height)].allSatisfy { full, coarse in (1...limit).contains((full - 1) / coarse + 1) }, .matchingExtent)
        return [ImageGPU.kernel("color_planes_split", into: luma, alsoWriting: [chroma], reading: [source], buffers: [.value(self)])]
    }
}
