public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageColorMatch: Sendable {
    public var settings: ColorMatchParameters

    public init(strength: Float = 0.65, tone: Float = 1, color: Float = 1, neutralProtection: Float = 0.75, skinProtection: Float = 0.75) {
        self.settings = ColorMatchParameters(strength: strength, tone: tone, color: color, neutralProtection: neutralProtection, skinProtection: skinProtection)
    }

    public init(_ settings: ColorMatchParameters) { self.settings = settings }

    public static func fit(source: any MTLTexture, reference: any MTLTexture, into model: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.requireDisjoint([source, reference], from: model)
        try ImageGPU.requireCompatible([source, reference], model)
        try RenderingError.require(model.width == 64 && model.height == 3, .parameters)
        let stats = try ImageGPU.surface(model, width: 64, height: 4, format: .rgba32Float)
        let group = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        return [ImageGPU.kernel("match_statistics", into: stats, reading: [source, reference], grid: group), ImageGPU.kernel("match_solve", into: model, reading: [stats], grid: group)]
    }

    public func pass(from source: any MTLTexture, model: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target, sampling: [model])
        try RenderingError.require(model.width == 64 && model.height == 3, .parameters)
        try RenderingError.require(
            (0...1).contains(settings.strength) && (0...1).contains(settings.tone) && (0...1).contains(settings.color) && (0...1).contains(settings.neutralProtection)
                && (0...1).contains(settings.skinProtection), .parameters)
        return ImageGPU.kernel("match_apply", into: target, reading: [source, model], buffers: [.value(settings), ImageGPU.origin])
    }

    public func passes(from source: any MTLTexture, reference: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let model = try ImageGPU.surface(target, width: 64, height: 3, format: .rgba32Float)
        return try Self.fit(source: source, reference: reference, into: model) + [pass(from: source, model: model, into: target)]
    }
}

public enum ImageQuantization: Sendable {
    public struct Diffusion: Sendable {
        let weights: ImageColorTable
        let offset: Int32

        public init(weights: [[Float]], offset: Int32, on device: any MTLDevice) throws(RenderingError) {
            let width = weights.first?.count ?? 0
            try RenderingError.require(
                offset >= 0 && offset < width && weights.allSatisfy { row in row.count == width && row.allSatisfy { weight in weight.isFinite && weight >= 0 } }
                    && weights[0].prefix(Int(offset) + 1).allSatisfy { $0 == 0 } && weights.flatMap(\.self).reduce(0, +) <= 1 + Float.ulpOfOne, .parameters)
            self.offset = offset
            self.weights = try ImageColorTable(weights.flatMap { row in row.map { SIMD4($0, 0, 0, 0) } }, on: device, rowWidth: width)
        }
    }

    public enum PaletteMethod: Sendable {
        case ordered(thresholds: any MTLTexture)
        case whiteNoise
        case blueNoise(thresholds: any MTLTexture)
        case diffusion(Diffusion)
    }

    case uniform(levels: UInt32, strength: Float = 1, diffusion: Diffusion)
    case palette(ImageColorTable, strength: Float = 1, method: PaletteMethod, period: UInt32 = 0)

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        switch self {
        case .uniform(let levels, let strength, let diffusion):
            try RenderingError.require(levels > 1 && (0...1).contains(strength), .parameters)
            let settings = ImageGPU.attach(
                UniformQuantizationParameters(maxCode: Float(levels - 1), amount: strength, dither: .init(thresholds: .init(), weights: .init(), offset: diffusion.offset, period: 0)),
                [(\.dither.weights, diffusion.weights.texture)])
            return try Self.wavefront("uniform_diffusion_kernel", from: [source], into: target, record: .value(settings), diffusion: diffusion)
        case .palette(let entries, let strength, let method, let period):
            try RenderingError.require((0...1).contains(strength) && entries.count == entries.texture.width * entries.texture.height, .parameters)
            switch method {
            case .diffusion(let diffusion):
                let settings = ImageGPU.attach(
                    PaletteParameters(strength: strength, dither: .init(thresholds: .init(), weights: .init(), offset: diffusion.offset, period: 0)), [(\.dither.weights, diffusion.weights.texture)])
                return try Self.wavefront("palette_diffusion_kernel", from: [source, entries.texture], into: target, record: .value(settings), diffusion: diffusion)
            case .ordered(let thresholds): return [try Self.ditheredPalette("palette_ordered", source, target, entries.texture, strength, thresholds, period)]
            case .whiteNoise: return [try Self.ditheredPalette("palette_white_noise", source, target, entries.texture, strength, nil, period)]
            case .blueNoise(let thresholds): return [try Self.ditheredPalette("palette_blue_noise", source, target, entries.texture, strength, thresholds, period)]
            }
        }
    }

    private static func ditheredPalette(
        _ function: String, _ source: any MTLTexture, _ target: any MTLTexture, _ entries: any MTLTexture, _ strength: Float, _ thresholds: (any MTLTexture)?, _ period: UInt32
    ) throws(RenderingError) -> Pass {
        let reads = thresholds.map { [$0] } ?? []
        try ImageGPU.requireDisjoint(reads, from: target)
        let settings = ImageGPU.attach(PaletteParameters(strength: strength, dither: .init(thresholds: .init(), weights: .init(), offset: 0, period: period)), [(\.dither.thresholds, thresholds)])
        return ImageGPU.kernel(function, into: target, reading: [source, entries], buffers: [.value(settings), ImageGPU.origin], indirectReads: reads)
    }

    private static func wavefront(_ function: String, from inputs: [any MTLTexture], into target: any MTLTexture, record: Pass.Argument, diffusion: Diffusion) throws(RenderingError) -> [Pass] {
        try RenderingError.require(target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, .pixelFormat(.rgba16Float))
        let tileWidth = Int(DitherTile.width.rawValue)
        let tileHeight = Int(DitherTile.height.rawValue)
        let groups = Pass.Grid.threadgroups(
            MTLSize(width: (target.width + tileWidth - 1) / tileWidth, height: (target.height + tileHeight - 1) / tileHeight, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        let weights = diffusion.weights.texture
        let rows = min(Int(DitherTile.rows.rawValue), weights.height)
        let bytes = rows * Int(DitherTile.span.rawValue) * 3 * MemoryLayout<Float>.stride
        let argument = record.declaringAccesses([PassResourceUsage(resource: weights, access: .read(stages: .dispatch))])
        let bindings = Pass.bindings([target] + inputs, buffers: [argument]).merging([.threadgroupMemory(0): .threadgroupMemory(bytes)]) { _, length in length }
        return [Pass(function, bindings: bindings, library: .rendering, grid: groups)]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JPEGColorSpace {
    public var minimumCodedUnit: SIMD2<Int> {
        let lumaBlocks: SIMD2<Int> =
            switch self {
            case .yCbCr422: SIMD2(2, 1)
            case .yCbCr420: SIMD2(2, 2)
            case .yCbCr411: SIMD2(4, 1)
            case .yCbCr410: SIMD2(4, 2)
            case .luminance, .yCbCr444, .rgb, .cmyk, .ycck: SIMD2(repeating: 1)
            }
        return lumaBlocks &* 8
    }
}

// --- [DAMAGE] --------------------------------------------------------------------------

extension GlitchOffsets: ImageKernel {
    public static let function = "glitch_offsets"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, .pixelFormat(.rgba16Float))
        try RenderingError.require(tearPeriod > 0 && blocks.isGlitch(at: aspect), .parameters)
    }

    public func passes(attaching coverage: [(WritableKeyPath<Self, TextureTableHandle>, (any MTLTexture)?)] = [], into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, attaching: coverage)]
    }
}

extension GlitchCorruption: ImageKernel {
    public static let function = "glitch_corruption"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try RenderingError.require(stops.isFinite && blocks.isGlitch(at: aspect), .parameters) }

    public func passes(
        from source: any MTLTexture, attaching coverage: [(WritableKeyPath<Self, TextureTableHandle>, (any MTLTexture)?)] = [], into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [source], attaching: coverage)] }
}

extension ScatterParameters {
    fileprivate func isGlitch(at aspect: Float) -> Bool {
        aspect.isFinite && aspect > 0 && spacing.isFinite && spacing > 0 && (1...32).contains(levels) && [density, size, gain].allSatisfy { $0.value.isFinite && $0.least.isFinite }
    }
}

extension VideoSyncParameters: ImageKernel {
    public static let function = "video_sync"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, .pixelFormat(.rgba16Float))
        try RenderingError.require(lines > 0 && wrinkleBand > 0 && switchBand > 0, .parameters)
    }

    public func passes(taps: ImageColorTable, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(taps.texture.height == 1, .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [taps.texture], buffers: [ImageGPU.origin])]
    }
}

extension JPEGParameters: ImageKernel {
    public static let function = "jpeg"

    public init(quality: Int32, color: JPEGColorSpace, generations: Int32 = 1, codedSize: SIMD2<UInt32>? = nil) {
        self.init(quality: quality, color: color, generations: generations, hasCodedSize: codedSize == nil ? 0 : 1, width: codedSize?.x ?? 0, height: codedSize?.y ?? 0)
    }

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        let limit = UInt32(target.device.maximumTexture2DExtent)
        let colors = JPEGColorSpace.luminance.rawValue...JPEGColorSpace.ycck.rawValue
        try RenderingError.require(
            (1...100).contains(quality) && colors.contains(color.rawValue) && generations >= 0 && (hasCodedSize == 0 || ((1...limit).contains(width) && (1...limit).contains(height))), .parameters)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, sampling: [source], buffers: [ImageGPU.origin])]
    }
}
