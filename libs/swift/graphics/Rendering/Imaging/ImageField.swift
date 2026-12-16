public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [MODELS] --------------------------------------------------------------------------

public enum ImageField: Sendable {
    case noise(NoiseParameters)
    case gaussian(seed: SeedParameters, lines: Int32? = nil)
    case tile(any MTLTexture, frame: PackedFloat3x2, seed: SeedParameters? = nil)
    case coloredNoise(NoiseLayer, colors: ImageColorTable)
    case cornerColors(ImageColorTable)
    case grid(GridLayer, colors: ImageColorTable)
    case solid(SIMD4<Float>)
    case scatterCoverage(ScatterCoverageParameters, densityCoverage: (any MTLTexture)? = nil, sizeCoverage: (any MTLTexture)? = nil, gainCoverage: (any MTLTexture)? = nil)

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .noise(let settings):
            try RenderingError.require(settings.source.scaleX > 0 && settings.source.scaleY > 0, .parameters)
            return ImageGPU.kernel("noise", into: target, buffers: [.value(settings)])
        case .gaussian(let seed, let lines):
            try RenderingError.require(lines.map { $0 > 0 } ?? true, .parameters)
            let settings = RandomNormalParameters(seed: seed, hasLines: lines == nil ? 0 : 1, lines: lines ?? 0)
            return ImageGPU.kernel("normals", into: target, buffers: [.value(settings)])
        case .tile(let tile, let frame, let seed):
            try ImageGPU.requireDisjoint([tile], from: target)
            let record = ImageGPU.attach(TiledNoiseParameters(tile: .init(), frame: frame, hasSeed: seed == nil ? 0 : 1, seed: seed ?? .init()), [(\.tile, tile)])
            return ImageGPU.kernel("tiled", into: target, buffers: [.value(record)], indirectReads: [tile])
        case .coloredNoise(let settings, let colors):
            try RenderingError.require(colors.texture.height == 1 && settings.colors > 0 && Int(settings.colors) <= colors.count && settings.noise.scaleX > 0 && settings.noise.scaleY > 0, .parameters)
            return ImageGPU.kernel("noise_layer", into: target, reading: [colors.texture], buffers: [.value(settings)])
        case .cornerColors(let colors):
            try RenderingError.require(colors.texture.height == 1 && colors.count == 4, .parameters)
            return ImageGPU.kernel("corner_colors", into: target, reading: [colors.texture])
        case .grid(let settings, let colors):
            try RenderingError.require(
                colors.texture.height == 1 && colors.count == 3 && settings.rowHeight > 0 && settings.brickWidth > 0 && settings.band > 0 && (settings.squashFrequency <= 0 || settings.squash > 0),
                .parameters)
            return ImageGPU.kernel("grid_layer", into: target, reading: [colors.texture], buffers: [.value(settings)])
        case .solid(let color): return ImageGPU.kernel("signal_color", into: target, buffers: [.value(SignalColor(color: color)), ImageGPU.origin])
        case .scatterCoverage(let settings, let densityCoverage, let sizeCoverage, let gainCoverage):
            let reads = [densityCoverage, sizeCoverage, gainCoverage].compactMap(\.self)
            try ImageGPU.requireDisjoint(reads, from: target)
            let scatter = settings.scatter
            try RenderingError.require(
                scatter.spacing.isFinite && scatter.spacing > 0 && scatter.levels > 0 && settings.softness.isFinite && settings.softness >= 0
                    && [scatter.density, scatter.size, scatter.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
            let record = ImageGPU.attach(settings, [(\.scatter.density.coverage, densityCoverage), (\.scatter.size.coverage, sizeCoverage), (\.scatter.gain.coverage, gainCoverage)])
            return ImageGPU.kernel("scatter_coverage", into: target, buffers: [.value(record), ImageGPU.origin], indirectReads: reads)
        }
    }
}

public struct ImageRamp: Sendable {
    public enum Pattern: Sendable {
        case gradient(RampGradient)
        case stripes(StripeLayer, profile: WaveProfile)
    }

    public var colors: ImageColorTable
    public var pattern: Pattern
    public var offset: Float

    public init(_ colors: ImageColorTable, pattern: Pattern, offset: Float = 0) {
        self.colors = colors
        self.pattern = pattern
        self.offset = offset
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(colors.texture.height == 1 && offset.isFinite, .parameters)
        let (name, profile, parameters): (String, WaveProfile, Pass.Argument) =
            switch pattern {
            case .gradient(let settings) where settings.extent.x > 0 && settings.extent.y > 0: ("ramp_gradient", .sawtooth, .value(settings))
            case .stripes(let settings, let profile) where settings.wavelength.isFinite && settings.wavelength > 0: ("stripe_layer", profile, .value(settings))
            case .gradient, .stripes: throw .init(.unmet(.parameters))
            }
        let groupsPerRow = 8
        let blockRows = 8
        let binsPerRow = 64
        let bins = try ImageGPU.surface(target, width: binsPerRow, height: groupsPerRow * blockRows)
        let within = try ImageGPU.surface(bins)
        let totals = try ImageGPU.surface(target, width: groupsPerRow, height: blockRows)
        let groups = try ImageGPU.surface(totals)
        let describe = RampBins(profile: profile, offset: offset)
        return [
            ImageGPU.kernel("ramp_bins", into: bins, reading: [colors.texture], buffers: [.value(describe)]), Self.scan(bins, into: within, inclusive: false),
            ImageGPU.kernel("ramp_totals", into: totals, reading: [bins, within]), Self.scan(totals, into: groups, inclusive: true),
            ImageGPU.kernel(name, into: target, reading: [bins, within, totals, groups], buffers: [parameters])
        ]
    }

    private static func scan(_ source: any MTLTexture, into target: any MTLTexture, inclusive: Bool) -> Pass {
        let extent = MTLSize(width: source.width, height: source.height, depth: 1)
        let row = MTLSize(width: source.width, height: 1, depth: 1)
        return ImageGPU.kernel("image_row_prefix", into: target, reading: [source], buffers: [.value(UInt32(inclusive ? 1 : 0))], grid: .threads(extent, threadsPerThreadgroup: row))
    }
}

public struct ImageDistanceProgram: Sendable {
    private let layout: DistanceFieldHeader
    private let steps: [ImageRecord]

    public init(_ instructions: [DistanceFieldInstruction]) throws(RenderingError) {
        let limit = Int(DistanceFieldLimit.stackDepth.rawValue)
        let depths = instructions.reduce((depth: 0, peak: 0, valid: true)) { state, instruction in
            let required: Int =
                switch instruction.operation {
                case .empty, .ellipse, .box, .polygon, .ring, .cross, .heart, .triangle, .capsule: 0
                case .placed, .inverted: 1
                default: 2
                }
            let depth = state.depth + 1 - required
            return (depth, max(state.peak, depth), state.valid && state.depth >= required && depth <= limit && instruction.operation.rawValue <= DistanceFieldOperation.morph.rawValue)
        }
        try RenderingError.require(depths.peak <= limit, .capacity(depths.peak, limit: limit))
        try RenderingError.require(depths.valid && depths.depth == 1 && UInt32(exactly: instructions.count) != nil, .parameters)
        layout = .init(count: UInt32(instructions.count), depth: UInt32(depths.peak))
        steps = instructions.map { ImageRecord($0) }
    }

    public func distances(into target: any MTLTexture) throws(RenderingError) -> Pass {
        let program = ImageRecord(layout, prefixed: false, followedBy: steps)
        let data = try target.device.buffer(copying: program.bytes.span)
        return ImageGPU.kernel("distance", into: target, buffers: [.buffer(data), ImageGPU.origin])
    }

    public func focus(feather: Float, power: Int32, cap: Float, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try RenderingError.require(feather.isFinite && feather > 0 && power > 0 && cap.isFinite && cap >= 0, .parameters)
        let record = DistanceFieldFocusParameters(program: layout, feather: feather, power: power, cap: cap)
        let program = ImageRecord(record, prefixed: false, followedBy: steps)
        let data = try target.device.buffer(copying: program.bytes.span)
        return ImageGPU.kernel("focus", into: target, buffers: [.buffer(data), ImageGPU.origin])
    }
}

public enum ImageShapeLayer: Sendable {
    public static func paint(_ distances: any MTLTexture, colors: ImageColorTable, settings: ShapeLayer, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([distances], target)
        try RenderingError.require((1...2).contains(colors.count) && colors.texture.height == 1 && settings.band > 0 && settings.outlineWidth >= 0, .parameters)
        return ImageGPU.kernel("shape_layer", into: target, reading: [distances, colors.texture], buffers: [.value(settings)])
    }

    public static func bolt(_ path: BoltPath, frame: PackedFloat3x2, branches: Int, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let levels = Int(BoltLimit.levels.rawValue)
        try RenderingError.require((0..<1 << levels).contains(branches) && (0...Int32(levels)).contains(path.depth), .parameters)
        let paths = try ImageGPU.surface(target, width: (1 << levels) + 1, height: branches + 1)
        return [ImageGPU.kernel("bolt_path", into: paths, buffers: [.value(path)]), ImageGPU.kernel("bolt_field", into: target, reading: [paths], buffers: [.value(BoltField(frame: frame))])]
    }
}
