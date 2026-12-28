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

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require([deband.radius, deband.threshold, deband.dither, deband.step].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters) }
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
        try ImageGPU.requireDisjoint([source, luma], from: chroma)
        let limit = Int(Color_planes_limit.color_planes_limit_ratio.rawValue)
        try RenderingError.require([(source.width, chroma.width), (source.height, chroma.height)].allSatisfy { full, coarse in (1...limit).contains((full - 1) / coarse + 1) }, .matchingExtent)
        return [ImageGPU.kernel("color_planes_split", into: luma, alsoWriting: [chroma], reading: [source], buffers: [.value(self)])]
    }
}

// --- [CODECS] --------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CodecMotion: Sendable {
    public var picture: any MTLTexture
    public var blocks: Codec_motion = .blocks
    public var vectors: any MTLTexture
    public var before: (any MTLTexture)? = nil

    public static func vectors(for picture: any MTLTexture) throws(RenderingError) -> any MTLTexture {
        let cell = Int(Codec_limit.codec_limit_cell.rawValue)
        return try ImageGPU.surface(picture, width: (picture.width - 1) / cell + 1, height: (picture.height - 1) / cell + 1)
    }
}

@MemberwiseInit(.public) public struct CodecHistory: Sendable {
    public var shown: [any MTLTexture] = []
    public var encoded: (any MTLTexture)? = nil
}

extension Sequence<Codec_moment> {
    public func flags(at frame: UInt32) -> Codec_moment_flags {
        reduce(into: []) { held, moment in held.formUnion(frame >= moment.first && frame - moment.first < moment.length ? moment.flags : []) }
    }
}

extension Codec_prediction: ImageKernel {
    public static let function = "imaging_codec_prediction"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            (0...100).contains(correction.quality) && [damage.stray, damage.drift, damage.slowest, damage.fastest, smoothing].allSatisfy { $0.isFinite && $0 >= 0 } && overshoot.isFinite, .parameters)
    }

    public func passes(
        from source: any MTLTexture, after history: CodecHistory = .init(), following motion: CodecMotion? = nil,
        attaching coverage: [(WritableKeyPath<Self, metal_table_texture>, (any MTLTexture)?)] = [], into target: any MTLTexture, encoding encoded: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [Pass] {
        let limit = Int(Codec_limit.codec_limit_references.rawValue)
        try validate(into: target)
        try ImageGPU.match(
            [source] + history.shown + [history.encoded, encoded].compactMap(\.self), target, sampling: [motion?.picture, motion?.vectors].compactMap(\.self) + coverage.compactMap(\.1))
        try RenderingError.require(history.shown.count <= limit, .capacity(history.shown.count, limit: limit))
        let vectors = motion.map { motion in
            ImageGPU.kernel("imaging_codec_vectors", into: motion.vectors, reading: [source, motion.picture, motion.before], buffers: [.value(motion.blocks)])
        }
        let blocks = try smoothing > 0 ? [ImageGPU.surface(target), ImageGPU.surface(target)] : []
        let tile = MTLSize(width: Int(Jpeg_limit.jpeg_limit_tile_width.rawValue), height: Int(Jpeg_limit.jpeg_limit_tile_height.rawValue), depth: 1)
        let groups = MTLSize(width: (target.width - 1) / tile.width + 1, height: (target.height - 1) / tile.height + 1, depth: 1)
        let predicted = ImageGPU.kernel(
            Self.function, into: blocks.first ?? target, reading: [encoded, source, motion?.vectors, history.encoded] + history.shown, buffers: [.value(ImageGPU.attach(self, coverage))],
            grid: .threadgroups(groups, threadsPerThreadgroup: tile), indirectReads: coverage.compactMap(\.1))
        let smoothed = zip(blocks, blocks.dropFirst() + [target]).enumerated().map { axis, pictures in
            ImageGPU.kernel("imaging_codec_smoothing", into: pictures.1, reading: [pictures.0], buffers: [.value(self), .value(UInt32(axis))])
        }
        return [vectors].compactMap(\.self) + [predicted] + smoothed
    }
}
