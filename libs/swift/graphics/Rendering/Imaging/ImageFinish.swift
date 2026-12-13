public import ImagingLayout
internal import ShadingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public enum ImageFinish: Sendable {
    case damage(FilmDamageMarks, rule: any MTLTexture)
    case flicker(FlickerGain)
    case glitch(GlitchCorruption)
    case jpeg(quality: Int32, color: JPEGColorSpace, generations: Int32 = 1, codedSize: SIMD2<UInt32>? = nil)

    public func pass(from image: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        try ImageGPU.match([image], target, "Image finish")
        switch self {
        case .damage(let settings, let rule):
            try ImageGPU.requireDisjoint([rule], from: target, "Film damage")
            return ImageGPU.kernel("damage_marks", into: target, reading: [image, rule], buffers: [.value(settings)])
        case .flicker(let settings): return ImageGPU.kernel("flicker_gain", into: target, reading: [image], buffers: [.value(settings)])
        case .glitch(let settings):
            try PassGraph.require(settings.block.x > 0 && settings.block.y > 0, subject: "Glitch corruption", message: "Block width and height must be positive")
            return ImageGPU.kernel("glitch_corruption", into: target, reading: [image], buffers: [.value(settings)])
        case .jpeg(let quality, let color, let generations, let codedSize):
            let colorCodes = JPEGColorSpace.luminance.rawValue...JPEGColorSpace.ycck.rawValue
            try PassGraph.require(
                (1...100).contains(quality) && colorCodes.contains(color.rawValue) && generations >= 0
                    && (codedSize.map { size in (1...16_384).contains(size.x) && (1...16_384).contains(size.y) } ?? true), subject: "JPEG",
                message: "Quality must be in 1...100 with a supported color layout, nonnegative generations, and a valid coded extent")
            let record = JPEGParameters(quality: quality, color: color, generations: generations, hasCodedSize: codedSize == nil ? 0 : 1, width: codedSize?.x ?? 0, height: codedSize?.y ?? 0)
            return ImageGPU.kernel("jpeg", into: target, reading: [image], buffers: [.value(record), ImageGPU.origin])
        }
    }

    public enum Offsets: Sendable {
        case glitch(GlitchOffsets)
        case video(VideoSyncParameters, taps: ImageColorTable)

        public func pass(into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
            try PassGraph.require(
                target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, subject: "Image offsets", message: "Offsets require a signed, four-channel floating-point texture")
            switch self {
            case .glitch(let settings):
                try PassGraph.require(settings.block.x > 0 && settings.block.y > 0 && settings.tearPeriod > 0, subject: "Glitch offsets", message: "Block size and tear period must be positive")
                return ImageGPU.kernel("glitch_offsets", into: target, buffers: [.value(settings)])
            case .video(let settings, let taps):
                try PassGraph.require(
                    taps.texture.height == 1 && settings.lines > 0 && settings.wrinkleBand > 0 && settings.switchBand > 0, subject: "Video sync",
                    message: "Provide positive scanline and band widths and one row of jitter weights")
                return ImageGPU.kernel("video_sync", into: target, reading: [taps.texture], buffers: [.value(settings), ImageGPU.origin])
            }
        }
    }
}

public enum ImageQuantization: Sendable {
    public struct Diffusion: Sendable {
        let weights: ImageColorTable
        let offset: Int32

        public init(weights: [[Float]], offset: Int32, on device: any MTLDevice) throws(MetalPipelineError) {
            let width = weights.first?.count ?? 0
            try PassGraph.require(
                offset >= 0 && offset < width && weights.allSatisfy { row in row.count == width && row.allSatisfy { weight in weight.isFinite && weight >= 0 } }
                    && weights[0].prefix(Int(offset) + 1).allSatisfy { $0 == 0 } && weights.flatMap(\.self).reduce(0, +) <= 1 + Float.ulpOfOne, subject: "Error diffusion",
                message: "Weights must form a normalized grid distributing error only to later pixels")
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
    case palette(ImageColorTable, strength: Float = 1, method: PaletteMethod)

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> [Pass] {
        try ImageGPU.match([source], target, "Image quantization")
        switch self {
        case .uniform(let levels, let strength, let diffusion):
            try PassGraph.require(levels > 1 && (0...1).contains(strength), subject: "Uniform quantization", message: "Provide at least two levels and strength in 0...1")
            let settings = ImageGPU.attach(
                UniformQuantizationParameters(maxCode: Float(levels - 1), amount: strength, dither: .init(thresholds: .init(), weights: .init(), offset: diffusion.offset)),
                [(\.dither.weights, diffusion.weights.texture)])
            return try Self.wavefront("uniform_diffusion_kernel", from: [source], into: target, record: .value(settings), diffusion: diffusion, comparisons: 1)
        case .palette(let entries, let strength, let method):
            try PassGraph.require(
                (0...1).contains(strength) && entries.count == entries.texture.width * entries.texture.height, subject: "Palette quantization",
                message: "Use strength in 0...1 and a texture with one color in each texel")
            switch method {
            case .diffusion(let diffusion):
                let settings = ImageGPU.attach(
                    PaletteParameters(strength: strength, dither: .init(thresholds: .init(), weights: .init(), offset: diffusion.offset)), [(\.dither.weights, diffusion.weights.texture)])
                return try Self.wavefront("palette_diffusion_kernel", from: [source, entries.texture], into: target, record: .value(settings), diffusion: diffusion, comparisons: entries.count)
            case .ordered(let thresholds): return [try Self.ditheredPalette("palette_ordered", source, target, entries.texture, strength, thresholds)]
            case .whiteNoise: return [try Self.ditheredPalette("palette_white_noise", source, target, entries.texture, strength, nil)]
            case .blueNoise(let thresholds): return [try Self.ditheredPalette("palette_blue_noise", source, target, entries.texture, strength, thresholds)]
            }
        }
    }

    private static func ditheredPalette(
        _ function: String, _ source: any MTLTexture, _ target: any MTLTexture, _ entries: any MTLTexture, _ strength: Float, _ thresholds: (any MTLTexture)?
    ) throws(MetalPipelineError) -> Pass {
        let reads = thresholds.map { [$0] } ?? []
        try ImageGPU.requireDisjoint(reads, from: target, "Palette quantization")
        let settings = ImageGPU.attach(PaletteParameters(strength: strength, dither: .init()), [(\.dither.thresholds, thresholds)])
        return ImageGPU.kernel(function, into: target, reading: [source, entries], buffers: [.value(settings), ImageGPU.origin], indirectReads: reads)
    }

    private static func wavefront(
        _ function: String, from inputs: [any MTLTexture], into target: any MTLTexture, record: Pass.Argument, diffusion: Diffusion, comparisons: Int
    ) throws(MetalPipelineError) -> [Pass] {
        try PassGraph.require(
            target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, subject: "Error diffusion", message: "The working texture needs floating-point shader read and write support")
        let kernel = diffusion.weights.texture
        let steps = target.width + kernel.width * (target.height - 1)
        let active = min(target.height, (target.width + kernel.width - 1) / kernel.width)
        let stepWork = active * (diffusion.weights.count + comparisons)
        let span = ((1 << 30) - target.width * target.height) / stepWork
        try PassGraph.require(span > 0, subject: "Error diffusion", message: "The kernel exceeds the amount of work that fits in one wavefront")
        let groups = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 4, depth: 1))
        return stride(from: 0, to: steps, by: span).map { start in
            let window = ImageStepWindow(start: UInt32(start), end: UInt32(min(steps, start + span)))
            return ImageGPU.kernel(function, into: target, reading: inputs, buffers: [record, .value(window)], grid: groups, indirectReads: [kernel])
        }
    }
}
