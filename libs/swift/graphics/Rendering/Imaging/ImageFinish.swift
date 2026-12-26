public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageQuantization: Sendable {
    public struct Diffusion: Sendable {
        let weights: ImageColorTable
        let offset: Int32

        public init(weights: [[Float]], offset: Int32, on device: any MTLDevice) throws(RenderingError) {
            let width = weights.first?.count ?? 0
            try RenderingError.require(
                offset >= 0 && offset < width && weights.allSatisfy { row in row.count == width && row.allSatisfy { weight in weight.isFinite && weight >= 0 } }
                    && weights[0].prefix(Int(offset) + 1).allSatisfy { $0 == 0 } && weights.flatMap(\.self).reduce(0, +) <= 1 + Float.ulpOfOne && width <= Int(DitherTile.reach.rawValue)
                    && weights.count <= Int(DitherTile.rows.rawValue) && width * weights.count <= Int(PaletteLimit.weights.rawValue), .parameters)
            self.offset = offset
            self.weights = try ImageColorTable(weights.flatMap { row in row.map { SIMD4($0, 0, 0, 0) } }, on: device, rowWidth: width)
        }
    }

    public enum PaletteMethod: Sendable {
        case dithered(DitherParameters = .init(.sequence), thresholds: (any MTLTexture)? = nil, mixture: UInt32 = 0)
        case diffusion(Diffusion)

        public static func ordered(thresholds: any MTLTexture, period: UInt32 = 0) -> Self { .dithered(DitherParameters(.screen, period: period), thresholds: thresholds) }
    }

    case uniform(levels: UInt32, strength: Float = 1, curve: CodeCurve = .linear, diffusion: Diffusion)
    case palette(ImageColorTable, strength: Float = 1, curve: CodeCurve = .linear, method: PaletteMethod)

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        switch self {
        case .uniform(let levels, let strength, let curve, let diffusion):
            try RenderingError.require(levels > 1 && (0...1).contains(strength), .parameters)
            return try Self.diffused(source, by: diffusion, QuantizationParameters.standard.with { ($0.maxCode, $0.amount, $0.curve) = (Float(levels - 1), strength, curve) }, into: target)
        case .palette(let entries, let strength, let curve, let method):
            let limit = Int(PaletteLimit.entries.rawValue)
            try RenderingError.require((0...1).contains(strength) && entries.count == entries.texture.width * entries.texture.height, .parameters)
            try RenderingError.require(entries.count <= limit, .capacity(entries.count, limit: limit))
            let settings = QuantizationParameters.standard.with { ($0.maxCode, $0.amount, $0.curve) = (1, strength, curve) }
            switch method {
            case .diffusion(let diffusion):
                let cached = Int(PaletteLimit.cached.rawValue)
                try RenderingError.require(entries.count <= cached, .capacity(entries.count, limit: cached))
                return try Self.diffused(source, by: diffusion, settings, palette: entries.texture, into: target)
            case .dithered(let dither, let thresholds, let mixture):
                try RenderingError.require(mixture <= PaletteLimit.mixture.rawValue && (thresholds != nil || (dither.source != .screen && dither.source != .masks)), .parameters)
                let record = settings.with { ($0.dither, $0.mixture) = (dither, mixture) }
                let reads = [thresholds].compactMap(\.self)
                try ImageGPU.requireDisjoint([entries.texture] + reads, from: target)
                return [
                    ImageGPU.kernel(
                        "palette_mapped", into: target, reading: [source, entries.texture], buffers: [.value(ImageGPU.attach(record, [(\.dither.thresholds, thresholds)]))], indirectReads: reads)
                ]
            }
        }
    }

    private static func diffused(
        _ source: any MTLTexture, by diffusion: Diffusion, _ settings: QuantizationParameters, palette: (any MTLTexture)? = nil, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, .pixelFormat(.rgba16Float))
        try ImageGPU.requireDisjoint([palette].compactMap(\.self), from: target)
        let (width, height) = (Int(DitherTile.width.rawValue), Int(DitherTile.height.rawValue))
        let groups = Pass.Grid.threadgroups(
            MTLSize(width: (target.width + width - 1) / width, height: (target.height + height - 1) / height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: Int(DitherTile.rows.rawValue), height: 1, depth: 1))
        let weights = diffusion.weights.texture
        let bytes = weights.height * Int(DitherTile.span.rawValue) * 3 * MemoryLayout<Float>.stride
        let record = ImageGPU.attach(settings.with { $0.dither.offset = diffusion.offset }, [(\.dither.weights, weights)])
        let argument = Pass.Argument.value(record, accesses: [PassResourceUsage(resource: weights, access: .read(stages: .dispatch))])
        let bindings = Pass.bindings([target, source, palette], buffers: [argument]).merging([.threadgroupMemory(0): .threadgroupMemory((bytes + 15) & ~15)]) { _, length in length }
        return [Pass("diffused", bindings: bindings, library: .rendering, grid: groups)]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CodeCurve { public static let linear = Self(kind: .power, exponent: 1, offset: 0) }

extension DitherParameters {
    public init(_ source: ThresholdSource, period: UInt32 = 0, frames: UInt32 = 1, doublings: UInt32 = 3, cell: Float = 1) {
        self.init(thresholds: .init(), weights: .init(), offset: 0, period: period, frames: frames, doublings: doublings, source: source, cell: cell)
    }
}

extension JPEGColorSpace { public var minimumCodedUnit: SIMD2<Int> { SIMD2(8 << Int(rawValue >> 8 & 3), 8 << Int(rawValue >> 12 & 3)) } }

// --- [THRESHOLDS] ----------------------------------------------------------------------

extension NoiseMaskParameters: ImageKernel {
    public static let function = "noise_mask_values"

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let (texels, most) = (target.width * target.height, Int(NoiseMaskLimit.texels.rawValue))
        try RenderingError.require(texels <= most, .capacity(texels, limit: most))
        try RenderingError.require(frames > 0 && target.height.isMultiple(of: Int(max(frames, 1))) && spread.isFinite && spread > 0 && persistence.isFinite && persistence > 0, .parameters)
        let steps = min(Int(NoiseMaskLimit.steps.rawValue), max(1, Int(NoiseMaskLimit.visits.rawValue) / texels - 1))
        let ranks = try ImageGPU.surface(target)
        func round(from first: Int) -> Self {
            var record = self
            (record.first, record.steps) = (UInt32(first), UInt32(min(steps, texels - first)))
            return record
        }
        let ranked = stride(from: 0, to: texels, by: steps).map { first in
            ImageGPU.kernel(
                "noise_mask_ranks", into: ranks, buffers: [.value(round(from: first))],
                grid: .threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: Int(NoiseMaskLimit.threads.rawValue), height: 1, depth: 1)))
        }
        return ranked + [ImageGPU.kernel(Self.function, into: target, reading: [ranks], buffers: [.value(self)])]
    }
}

// --- [DAMAGE] --------------------------------------------------------------------------

extension GlitchParameters: ImageKernel {
    public static let function = "glitch"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        let coverage = [blocks.density, blocks.size, blocks.gain]
        try RenderingError.require(
            stops.isFinite && band.isFinite && band >= 0 && strip.isFinite && strip >= 0 && (0...1).contains(torn) && (0...1).contains(smear) && aspect.isFinite && aspect > 0
                && blocks.spacing.isFinite && blocks.spacing > 0 && (1...32).contains(blocks.levels) && coverage.allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
    }

    public func passes(
        from source: any MTLTexture, attaching coverage: [(WritableKeyPath<Self, TextureTableHandle>, (any MTLTexture)?)] = [], into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target, matching: [source], attaching: coverage)] }
}

extension JPEGParameters: ImageKernel {
    public static let function = "jpeg_generation"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require((1...100).contains(quality), .parameters) }

    public func passes(from source: any MTLTexture, into target: any MTLTexture, generations: Int = 1, codedSize: SIMD2<Int>? = nil) throws(RenderingError) -> [Pass] {
        let limit = Int(JPEGLimit.generations.rawValue)
        try ImageGPU.match([source], target)
        try RenderingError.require(1...limit ~= generations, .capacity(generations, limit: limit))
        let coded = codedSize ?? SIMD2(source.width, source.height)
        try RenderingError.require(1...source.width ~= coded.x && 1...source.height ~= coded.y, .parameters)
        let isResampled = coded != SIMD2(source.width, source.height)
        let columns = try isResampled ? ImageGPU.surface(source, width: coded.x) : source
        let pictures = try (0..<min(2, generations - (isResampled ? 0 : 1))).map { _ throws(RenderingError) in try ImageGPU.surface(source, width: coded.x, height: coded.y) }
        let first = try isResampled ? ImageGPU.surface(source, width: coded.x, height: coded.y) : source
        let reduced = isResampled ? [ImageGPU.kernel("cell_means", into: columns, reading: [source]), ImageGPU.kernel("cell_means", into: first, reading: [columns])] : []
        let last = isResampled ? pictures[(generations - 1) % 2] : target
        let tile = MTLSize(width: Int(JPEGLimit.tileWidth.rawValue), height: Int(JPEGLimit.tileHeight.rawValue), depth: 1)
        let tiles = MTLSize(width: 1 + (coded.x - 1) / tile.width, height: 1 + (coded.y - 1) / tile.height, depth: 1)
        let coding = try (0..<generations).map { generation throws(RenderingError) in
            let output = generation == generations - 1 ? last : pictures[generation % 2]
            return try ImageGPU.pass(self, into: output, matching: [generation == 0 ? first : pictures[(generation - 1) % 2]], grid: .threadgroups(tiles, threadsPerThreadgroup: tile))
        }
        return reduced + coding + (isResampled ? [ImageGPU.kernel("cubic_upsample", into: target, reading: [last])] : [])
    }
}
