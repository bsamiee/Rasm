public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [MODELS] --------------------------------------------------------------------------

public enum ImageFinish: Sendable {
    case glitch(GlitchCorruption, densityCoverage: (any MTLTexture)? = nil, sizeCoverage: (any MTLTexture)? = nil, gainCoverage: (any MTLTexture)? = nil)
    case jpeg(quality: Int32, color: JPEGColorSpace, generations: Int32 = 1, codedSize: SIMD2<UInt32>? = nil)

    public func pass(from image: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([image], target)
        switch self {
        case .glitch(let settings, let density, let size, let gain):
            try RenderingError.require(settings.stops.isFinite, .parameters)
            return try Self.glitch(settings, \.blocks, settings.aspect, density, size, gain, into: target, reading: [image], function: "glitch_corruption")
        case .jpeg(let quality, let color, let generations, let codedSize):
            let limit = UInt32(target.device.maximumTexture2DExtent)
            let colorCodes = JPEGColorSpace.luminance.rawValue...JPEGColorSpace.ycck.rawValue
            try RenderingError.require(
                (1...100).contains(quality) && colorCodes.contains(color.rawValue) && generations >= 0
                    && (codedSize.map { size in (1...limit).contains(size.x) && (1...limit).contains(size.y) } ?? true), .parameters)
            let record = JPEGParameters(quality: quality, color: color, generations: generations, hasCodedSize: codedSize == nil ? 0 : 1, width: codedSize?.x ?? 0, height: codedSize?.y ?? 0)
            return ImageGPU.kernel("jpeg", into: target, reading: [image], buffers: [.value(record), ImageGPU.origin])
        }
    }

    private static func glitch<T: BitwiseCopyable>(
        _ settings: T, _ path: WritableKeyPath<T, ScatterParameters>, _ aspect: Float, _ density: (any MTLTexture)?, _ size: (any MTLTexture)?, _ gain: (any MTLTexture)?, into target: any MTLTexture,
        reading inputs: [any MTLTexture], function: String
    ) throws(RenderingError) -> Pass {
        let reads = [density, size, gain].compactMap(\.self)
        try ImageGPU.requireDisjoint(reads, from: target)
        let blocks = settings[keyPath: path]
        try RenderingError.require(
            aspect.isFinite && aspect > 0 && blocks.spacing.isFinite && blocks.spacing > 0 && (1...32).contains(blocks.levels)
                && [blocks.density, blocks.size, blocks.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
        let record = ImageGPU.attach(settings, [(path.appending(path: \.density.coverage), density), (path.appending(path: \.size.coverage), size), (path.appending(path: \.gain.coverage), gain)])
        return ImageGPU.kernel(function, into: target, reading: inputs, buffers: [.value(record)], indirectReads: reads)
    }

    public enum Offsets: Sendable {
        case glitch(GlitchOffsets, densityCoverage: (any MTLTexture)? = nil, sizeCoverage: (any MTLTexture)? = nil, gainCoverage: (any MTLTexture)? = nil)
        case video(VideoSyncParameters, taps: ImageColorTable)

        public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
            try RenderingError.require(target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, .pixelFormat(.rgba16Float))
            switch self {
            case .glitch(let settings, let density, let size, let gain):
                try RenderingError.require(settings.tearPeriod > 0, .parameters)
                return try ImageFinish.glitch(settings, \.blocks, settings.aspect, density, size, gain, into: target, reading: [], function: "glitch_offsets")
            case .video(let settings, let taps):
                try RenderingError.require(taps.texture.height == 1 && settings.lines > 0 && settings.wrinkleBand > 0 && settings.switchBand > 0, .parameters)
                return ImageGPU.kernel("video_sync", into: target, reading: [taps.texture], buffers: [.value(settings), ImageGPU.origin])
            }
        }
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
            return try Self.wavefront("uniform_diffusion_kernel", from: [source], into: target, record: .value(settings), diffusion: diffusion, comparisons: 1)
        case .palette(let entries, let strength, let method, let period):
            try RenderingError.require((0...1).contains(strength) && entries.count == entries.texture.width * entries.texture.height, .parameters)
            switch method {
            case .diffusion(let diffusion):
                let settings = ImageGPU.attach(
                    PaletteParameters(strength: strength, dither: .init(thresholds: .init(), weights: .init(), offset: diffusion.offset, period: 0)), [(\.dither.weights, diffusion.weights.texture)])
                return try Self.wavefront("palette_diffusion_kernel", from: [source, entries.texture], into: target, record: .value(settings), diffusion: diffusion, comparisons: entries.count)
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

    private static func wavefront(
        _ function: String, from inputs: [any MTLTexture], into target: any MTLTexture, record: Pass.Argument, diffusion: Diffusion, comparisons: Int
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, .pixelFormat(.rgba16Float))
        let kernel = diffusion.weights.texture
        let steps = target.width + kernel.width * (target.height - 1)
        let active = min(target.height, (target.width + kernel.width - 1) / kernel.width)
        let stepWork = active * (diffusion.weights.count + comparisons)
        let span = ((1 << 30) - target.width * target.height) / stepWork
        try RenderingError.require(span > 0, .capacity(target.width * target.height + stepWork, limit: 1 << 30))
        let groups = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 4, depth: 1))
        return stride(from: 0, to: steps, by: span).map { start in
            let window = ImageStepWindow(start: UInt32(start), end: UInt32(min(steps, start + span)))
            return ImageGPU.kernel(function, into: target, reading: inputs, buffers: [record, .value(window)], grid: groups, indirectReads: [kernel])
        }
    }
}
