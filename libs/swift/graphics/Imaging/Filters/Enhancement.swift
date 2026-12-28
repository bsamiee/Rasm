public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [EDGES] ---------------------------------------------------------------------------

extension Antialias: ImageKernel {
    public static let function = "imaging_antialias"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(threshold.isFinite && threshold >= 0 && search <= UInt32(edge_search_limit), .parameters) }

    public func passes(from source: any MTLTexture, into target: any MTLTexture, protecting protection: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        try validate(into: target)
        try ImageGPU.match([source], target, sampling: [protection].compactMap(\.self))
        let signal = try ImageGPU.surface(source, format: .rg16Float)
        return [
            ImageGPU.kernel("imaging_antialias_signal", into: signal, reading: [source], buffers: [.value(self)]),
            ImageGPU.kernel(Self.function, into: target, reading: [source, signal, protection], buffers: [.value(self)])
        ]
    }
}

extension Edge_matte: SingleImageKernel {
    public static let function = "imaging_edge_matte"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(reach.isFinite && reach >= 0, .parameters) }
}

extension Coherent_lines: ImageKernel {
    public static let function = "imaging_coherent_lines"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(width.isFinite && width > 0 && threshold.isFinite && [softness, coherence, fill].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture, smoothing: Double = 2) throws(RenderingError) -> [Pass] {
        try validate(into: target)
        try ImageGPU.match([source], target)
        let (tensor, response) = (try ImageGPU.surface(source), try ImageGPU.surface(source))
        return try [ImageGPU.kernel("imaging_structure_tensor", into: tensor, reading: [source])] + ImageConvolution.smooth(smoothing, in: tensor) + [
            ImageGPU.kernel("imaging_line_response", into: response, reading: [source, tensor], buffers: [.value(self)]),
            ImageGPU.kernel(Self.function, into: target, reading: [source, response], buffers: [.value(self)])
        ]
    }
}

// --- [TONES] ---------------------------------------------------------------------------

extension imaging_debanding: SingleImageKernel {
    public static let function = "imaging_deband"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require([deband.radius, deband.threshold, deband.dither, deband.step].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters)
    }
}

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
