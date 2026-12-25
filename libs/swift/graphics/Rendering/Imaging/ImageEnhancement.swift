public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [EDGES] ---------------------------------------------------------------------------

extension AntialiasParameters: ImageKernel {
    public static let function = "antialias"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(threshold.isFinite && threshold >= 0 && search <= UInt32(edge_search_limit), .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture, protecting protection: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        try validate(into: target)
        try ImageGPU.match([source], target, sampling: [protection].compactMap(\.self))
        let signal = try ImageGPU.surface(source, format: .rg16Float)
        return [
            ImageGPU.kernel("antialias_signal", into: signal, reading: [source], buffers: [.value(self)]),
            ImageGPU.kernel(Self.function, into: target, reading: [source, signal, protection], buffers: [.value(self)])
        ]
    }
}

extension EdgeMatteParameters: SingleImageKernel {
    public static let function = "edge_matte"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(reach.isFinite && reach >= 0, .parameters) }
}

extension CoherentLineParameters: ImageKernel {
    public static let function = "coherent_lines"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(width.isFinite && width > 0 && threshold.isFinite && [softness, coherence, fill].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture, smoothing: Double = 2) throws(RenderingError) -> [Pass] {
        try validate(into: target)
        try ImageGPU.match([source], target)
        let (tensor, response) = (try ImageGPU.surface(source), try ImageGPU.surface(source))
        return try [ImageGPU.kernel("structure_tensor", into: tensor, reading: [source])] + ImageConvolution.smooth(smoothing, in: tensor) + [
            ImageGPU.kernel("line_response", into: response, reading: [source, tensor], buffers: [.value(self)]),
            ImageGPU.kernel(Self.function, into: target, reading: [source, response], buffers: [.value(self)])
        ]
    }
}

// --- [TONES] ---------------------------------------------------------------------------

extension DebandParameters: SingleImageKernel {
    public static let function = "deband"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require([radius, threshold, dither].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters) }
}

extension EqualizationParameters: ImageKernel {
    public static let function = "equalized"
    private static let mostTiles: UInt32 = 64

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            (1...Self.mostTiles).contains(columns) && (1...Self.mostTiles).contains(rows) && Int(columns) <= target.width && Int(rows) <= target.height && darkest.isFinite && range.isFinite
                && range > 0 && limit.isFinite && limit >= 1 && amount.isFinite, .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try validate(into: target)
        try ImageGPU.match([source], target)
        let (bins, tiles) = (Int(equalization_bins), Int(columns * rows))
        let curves = try ImageGPU.surface(source, width: bins, height: tiles, format: .r32Float)
        return [
            ImageGPU.kernel("equalization_curves", into: curves, reading: [source], buffers: [.value(self)], grid: .cooperative(MTLSize(width: 1, height: tiles, depth: 1), simdgroups: 8)),
            ImageGPU.kernel(Self.function, into: target, reading: [source, curves], buffers: [.value(self)])
        ]
    }
}

extension GainMapEncodingParameters: ImageKernel {
    public static let function = "gain_encode"

    public func passes(standard: any MTLTexture, alternate: any MTLTexture, into gain: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: gain, sampling: [standard, alternate])]
    }
}

extension GainMapDecodingParameters: ImageKernel {
    public static let function = "gain_decode"

    public func passes(standard: any MTLTexture, gain: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, sampling: [standard, gain])]
    }
}

// --- [PLANES] --------------------------------------------------------------------------

extension ColorPlanes: ImageKernel {
    public static let function = "color_planes_joined"

    public func passes(luma: any MTLTexture, chroma: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [luma], sampling: [chroma])]
    }

    public func passes(splitting source: any MTLTexture, luma: any MTLTexture, chroma: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], luma)
        try ImageGPU.requireDisjoint([source, luma], from: chroma)
        let limit = Int(ColorPlanesLimit.ratio.rawValue)
        try RenderingError.require([(source.width, chroma.width), (source.height, chroma.height)].allSatisfy { full, coarse in (1...limit).contains((full - 1) / coarse + 1) }, .matchingExtent)
        return [ImageGPU.kernel("color_planes_split", into: luma, alsoWriting: [chroma], reading: [source], buffers: [.value(self)])]
    }
}

// --- [CODECS] --------------------------------------------------------------------------

extension CodecPrediction: ImageKernel {
    public static let function = "codec_prediction"

    public func passes(from source: any MTLTexture, before shown: (any MTLTexture)? = nil, flow: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source] + [shown, flow].compactMap(\.self), target)
        let block = Int(CodecLimit.block.rawValue)
        let vectors = try flow.map { flow throws(RenderingError) in try ImageGPU.surface(flow, width: (flow.width - 1) / block + 1, height: (flow.height - 1) / block + 1, format: .rg32Float) }
        let coded = [vectors].compactMap(\.self).map { ImageGPU.kernel("codec_vectors", into: $0, reading: [flow]) }
        let tile = MTLSize(width: Int(JPEGLimit.tileWidth.rawValue), height: Int(JPEGLimit.tileHeight.rawValue), depth: 1)
        let groups = MTLSize(width: (target.width - 1) / tile.width + 1, height: (target.height - 1) / tile.height + 1, depth: 1)
        return coded + [
            ImageGPU.kernel(Self.function, into: target, reading: [source, shown, vectors], buffers: [.value(self)], grid: .threadgroups(groups, threadsPerThreadgroup: tile))
        ]
    }
}
