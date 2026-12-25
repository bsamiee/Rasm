public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

<<<<<<< rebuild
||||||| base
public enum ImageFinish: Sendable {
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
                return ImageGPU.kernel("video_sync", into: target, reading: [taps.texture], buffers: [.value(settings)])
            }
        }
    }

    case glitch(GlitchCorruption, densityCoverage: (any MTLTexture)? = nil, sizeCoverage: (any MTLTexture)? = nil, gainCoverage: (any MTLTexture)? = nil)
    case jpeg(quality: Int32, color: JPEGColorSpace, generations: Int32 = 1, codedSize: SIMD2<UInt32>? = nil)

    public func pass(from image: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .glitch(let settings, let density, let size, let gain):
            try ImageGPU.match([image], target)
            try RenderingError.require(settings.stops.isFinite, .parameters)
            return try Self.glitch(settings, \.blocks, settings.aspect, density, size, gain, into: target, reading: [image], function: "glitch_corruption")
        case .jpeg(let quality, let color, let generations, let codedSize):
            try ImageGPU.match([], target, sampling: [image])
            let limit = UInt32(target.device.maximumTexture2DExtent)
            let colorCodes = JPEGColorSpace.luminance.rawValue...JPEGColorSpace.ycck.rawValue
            try RenderingError.require(
                (1...100).contains(quality) && colorCodes.contains(color.rawValue) && generations >= 0
                    && (codedSize.map { size in (1...limit).contains(size.x) && (1...limit).contains(size.y) } ?? true), .parameters)
            let record = JPEGParameters(quality: quality, color: color, generations: generations, hasCodedSize: codedSize == nil ? 0 : 1, width: codedSize?.x ?? 0, height: codedSize?.y ?? 0)
            return ImageGPU.kernel("jpeg", into: target, reading: [image], buffers: [.value(record)])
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
}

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
        return ImageGPU.kernel("match_apply", into: target, reading: [source, model], buffers: [.value(settings)])
    }

    public func passes(from source: any MTLTexture, reference: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let model = try ImageGPU.surface(target, width: 64, height: 3, format: .rgba32Float)
        return try Self.fit(source: source, reference: reference, into: model) + [pass(from: source, model: model, into: target)]
    }
}

=======
public enum ImageFinish: Sendable {
    public enum Offsets: Sendable {
        case glitch(GlitchOffsets, densityCoverage: (any MTLTexture)? = nil, sizeCoverage: (any MTLTexture)? = nil, gainCoverage: (any MTLTexture)? = nil)

        public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
            try RenderingError.require(target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, .pixelFormat(.rgba16Float))
            switch self {
            case .glitch(let settings, let density, let size, let gain):
                try RenderingError.require(settings.tearPeriod > 0, .parameters)
                return try ImageFinish.glitch(settings, \.blocks, settings.aspect, density, size, gain, into: target, reading: [], function: "glitch_offsets")
            }
        }
    }

    case glitch(GlitchCorruption, densityCoverage: (any MTLTexture)? = nil, sizeCoverage: (any MTLTexture)? = nil, gainCoverage: (any MTLTexture)? = nil)
    case jpeg(JPEGParameters)

    public func pass(from image: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .glitch(let settings, let density, let size, let gain):
            try ImageGPU.match([image], target)
            try RenderingError.require(settings.stops.isFinite, .parameters)
            return try Self.glitch(settings, \.blocks, settings.aspect, density, size, gain, into: target, reading: [image], function: "glitch_corruption")
        case .jpeg(let settings):
            try ImageGPU.match([image], target)
            try RenderingError.require((1...100).contains(settings.quality), .parameters)
            let tile = MTLSize(width: Int(JPEGLimit.tileWidth.rawValue), height: Int(JPEGLimit.tileHeight.rawValue), depth: 1)
            let tiles = MTLSize(width: 1 + (target.width - 1) / tile.width, height: 1 + (target.height - 1) / tile.height, depth: 1)
            return ImageGPU.kernel("jpeg_generation", into: target, reading: [image], buffers: [.value(settings)], grid: .threadgroups(tiles, threadsPerThreadgroup: tile))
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
}

public struct ImageColorMatch: Sendable {
    public static let standard = ColorMatchParameters(
        strength: 0.65, tone: 1, color: 1, limit: 0.25, neutralProtection: 0.75, neutralReach: 0.03, protectedColor: .init(x: 0.7, y: 0.05, z: 0.06), protectedReach: 0.1, protection: 0.75)

    public let lattice: any MTLTexture
    public let fitting: [Pass]

    public init(
        source: any MTLTexture, references: [any MTLTexture], side: Int = 25, rounds: Int = 12, smoothing: Int = 2, seed: UInt32 = 0, adaptation: Float = 0.75, span: Float = 1.25, clipping: Float = 0.98
    ) throws(RenderingError) {
        try RenderingError.require(!references.isEmpty && 2...128 ~= side && 0...256 ~= rounds && 0...64 ~= smoothing && 0...1 ~= adaptation && span > 0 && span.isFinite, .parameters)
        let tables = (
            try ImageGPU.surface(source, width: side * side, height: side, format: .rgba16Float), try ImageGPU.surface(source, width: side * side, height: side, format: .rgba16Float)
        )
        let curve = try ImageGPU.surface(source, width: 256, height: 1, format: .r32Float)
        let whole = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        func table(_ step: Int) -> any MTLTexture { step.isMultiple(of: 2) ? tables.0 : tables.1 }
        let matched = (0..<max(rounds, 1)).flatMap { round in
            let record = Pass.Argument.value(ColorMatchRound(round: UInt32(round), seed: seed, adaptation: rounds == 0 ? 0 : adaptation, span: span, clipping: clipping))
            return [
                ImageGPU.kernel("color_match_curve", into: curve, reading: [source, references[round % references.count], table(round)], buffers: [record], grid: whole),
                ImageGPU.kernel("color_match_displaced", into: table(round + 1), reading: [table(round), curve], buffers: [record])
            ]
        }
        let settled = max(rounds, 1)
        fitting = matched + (settled..<(settled + smoothing)).map { step in ImageGPU.kernel("color_match_smoothed", into: table(step + 1), reading: [table(step)]) }
        lattice = table(settled + smoothing)
    }

    public func pass(from source: any MTLTexture, into target: any MTLTexture, settings: ColorMatchParameters = standard, protection: (any MTLTexture)? = nil) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target, sampling: [lattice] + [protection].compactMap(\.self))
        try RenderingError.require(
            [settings.strength, settings.tone, settings.color, settings.neutralProtection, settings.protection].allSatisfy { 0...1 ~= $0 }
                && [settings.limit, settings.neutralReach, settings.protectedReach].allSatisfy { $0 > 0 && $0.isFinite }, .parameters)
        return Pass("color_match_applied", bindings: Pass.bindings([target, source, lattice, protection], buffers: [.value(settings)]), library: .rendering)
    }
}

>>>>>>> shaders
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
        case blueNoise(mask: (any MTLTexture)? = nil)
        case diffusion(Diffusion)
    }

    case uniform(levels: UInt32, strength: Float = 1, curve: CodeCurve = CodeCurve(kind: .power, exponent: 1, offset: 0), diffusion: Diffusion)
    case palette(ImageColorTable, strength: Float = 1, method: PaletteMethod, period: UInt32 = 0)

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        switch self {
        case .uniform(let levels, let strength, let curve, let diffusion):
            try RenderingError.require(levels > 1 && (0...1).contains(strength), .parameters)
            let settings = ImageGPU.attach(
                UniformQuantizationParameters(maxCode: Float(levels - 1), amount: strength, evenness: 0, curve: curve, dither: .init(thresholds: .init(), weights: .init(), offset: diffusion.offset, period: 0, frames: 1, reserved: 0)),
                [(\.dither.weights, diffusion.weights.texture)])
            return try Self.wavefront("uniform_diffusion_kernel", from: [source], into: target, record: .value(settings), diffusion: diffusion)
        case .palette(let entries, let strength, let method, let period):
            try RenderingError.require((0...1).contains(strength) && entries.count == entries.texture.width * entries.texture.height && entries.count <= Int(PaletteLimit.entries.rawValue), .parameters)
            switch method {
            case .diffusion(let diffusion):
                let settings = ImageGPU.attach(
                    PaletteParameters(strength: strength, dither: .init(thresholds: .init(), weights: .init(), offset: diffusion.offset, period: 0, frames: 1, reserved: 0)), [(\.dither.weights, diffusion.weights.texture)])
                return try Self.wavefront("palette_diffusion_kernel", from: [source, entries.texture], into: target, record: .value(settings), diffusion: diffusion)
            case .ordered(let thresholds): return [try Self.ditheredPalette("palette_ordered", source, target, entries.texture, strength, thresholds, period)]
            case .whiteNoise: return [try Self.ditheredPalette("palette_white_noise", source, target, entries.texture, strength, nil, period)]
            case .blueNoise(let mask): return [try Self.ditheredPalette("palette_blue_noise", source, target, entries.texture, strength, mask, period)]
            }
        }
    }

    private static func ditheredPalette(
        _ function: String, _ source: any MTLTexture, _ target: any MTLTexture, _ entries: any MTLTexture, _ strength: Float, _ thresholds: (any MTLTexture)?, _ period: UInt32
    ) throws(RenderingError) -> Pass {
        let reads = thresholds.map { [$0] } ?? []
        try ImageGPU.requireDisjoint(reads, from: target)
        let settings = ImageGPU.attach(PaletteParameters(strength: strength, dither: .init(thresholds: .init(), weights: .init(), offset: 0, period: period, frames: 1, reserved: 0)), [(\.dither.thresholds, thresholds)])
        return ImageGPU.kernel(function, into: target, reading: [source, entries], buffers: [.value(settings)], indirectReads: reads)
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
    public var minimumCodedUnit: SIMD2<Int> { SIMD2(8 << Int(rawValue >> 8 & 3), 8 << Int(rawValue >> 12 & 3)) }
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

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require(stops.isFinite && blocks.isGlitch(at: aspect), .parameters) }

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
        return [try ImageGPU.pass(self, into: target, sampling: [taps.texture])]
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
        [try ImageGPU.pass(self, into: target, sampling: [source])]
    }
}
