public import Color
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageColorTable: Sendable {
    public let count: Int
    let texture: any MTLTexture

    public init(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(RenderingError) {
        count = samples.count
        texture = try ImageGPU.table(samples, on: device, rowWidth: rowWidth)
    }
}

public enum ImageAtmosphere: Sendable {
    case fog(depth: any MTLTexture, colors: ImageColorTable, settings: FogLayer, densityCoverage: (any MTLTexture)? = nil)
    case stars(colors: ImageColorTable, settings: StarfieldLayer, densityCoverage: (any MTLTexture)? = nil, sizeCoverage: (any MTLTexture)? = nil, gainCoverage: (any MTLTexture)? = nil)

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .fog(let depth, let colors, let settings, let densityCoverage):
            let reads = densityCoverage.map { [$0] } ?? []
            try ImageGPU.match([depth], target)
            try ImageGPU.requireDisjoint(reads, from: target)
            try RenderingError.require(
                target.width == Int(settings.lens.width) && target.height == Int(settings.lens.height) && colors.texture.height == 1 && settings.density.value.isFinite
                    && settings.density.least.isFinite && settings.start.isFinite && settings.start >= 0 && settings.extinction.isFinite && settings.extinction >= 0
                    && settings.cutoff >= settings.start && settings.variation.isFinite && settings.variation >= 0, .parameters)
            let record = ImageGPU.attach(settings, [(\.density.coverage, densityCoverage)])
            return ImageGPU.kernel("fog_layer", into: target, reading: [colors.texture, depth], buffers: [.value(record)], indirectReads: reads)
        case .stars(let colors, let settings, let densityCoverage, let sizeCoverage, let gainCoverage):
            let reads = [densityCoverage, sizeCoverage, gainCoverage].compactMap(\.self)
            try ImageGPU.requireDisjoint(reads, from: target)
            let elements = settings.stars.elements
            try RenderingError.require(
                colors.texture.height == 1 && settings.starColorCount > 0 && Int(settings.starColorCount) <= colors.count && elements.spacing.isFinite && elements.spacing > 0 && elements.levels > 0
                    && settings.stars.points > 0 && [elements.density, elements.size, elements.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
            let record = ImageGPU.attach(
                settings, [(\.stars.elements.density.coverage, densityCoverage), (\.stars.elements.size.coverage, sizeCoverage), (\.stars.elements.gain.coverage, gainCoverage)])
            return ImageGPU.kernel("starfield_layer", into: target, reading: [colors.texture], buffers: [.value(record)], indirectReads: reads)
        }
    }
}

public enum ImageMosaic: Sendable {
    case grid(cell: SIMD2<Float>)
    case sites(MosaicSites)
    case glyphs(atlas: any MTLTexture, glyphCount: Int, cell: SIMD2<Float>, colors: ImageColorTable, settings: GlyphTiles)

    public static func voronoi(pitch: Float, randomness: Float = 1, distanceExponent: Float = 2, seed: SeedParameters = .init()) -> Self {
        let cells = NoiseSourceParameters(
            scaleX: 1, scaleY: 1, driftX: 0, driftY: 0, evolution: 0, octaves: .init(detail: 0, roughness: 0.5, lacunarity: 2), distortion: 0, dimensions: 2, basis: .voronoi, perlin: .init(),
            voronoi: .init(feature: .f1, exponent: distanceExponent, randomness: randomness, smoothness: 0), gabor: .init(), magic: .init(), wave: .init())
        return .sites(MosaicSites(pitch: pitch, cells: cells, seed: seed))
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        switch self {
        case .grid(let cell):
            let means = try Self.means(for: source, cell: cell)
            return [ImageGPU.kernel("cell_means", into: means, reading: [source]), ImageGPU.kernel("mosaic_cells", into: target, reading: [source, means])]
        case .sites(let settings):
            let cells = settings.cells
            let validVoronoi = cells.basis != .voronoi || (cells.voronoi.exponent.isFinite && cells.voronoi.exponent > 0 && (0...1).contains(cells.voronoi.randomness))
            try RenderingError.require(settings.pitch.isFinite && settings.pitch > 0 && validVoronoi && (1...4).contains(cells.dimensions), .parameters)
            return [ImageGPU.kernel("mosaic_sites", into: target, reading: [source], buffers: [.value(settings)])]
        case .glyphs(let atlas, let glyphCount, let cell, let colors, let settings):
            try ImageGPU.requireDisjoint([atlas], from: target)
            let side = Int(settings.side)
            try RenderingError.require(
                side > 0 && atlas.width.isMultiple(of: side) && atlas.height.isMultiple(of: side) && glyphCount > 0 && glyphCount <= (atlas.width / side) * (atlas.height / side)
                    && colors.texture.width >= 2, .parameters)
            let means = try Self.means(for: source, cell: cell)
            let glyphMeans = try ImageGPU.surface(target, width: atlas.width / side, height: atlas.height / side)
            let ranks = try ImageGPU.surface(target, width: glyphCount, height: 1)
            return [
                ImageGPU.kernel("cell_means", into: means, reading: [source]), ImageGPU.kernel("cell_means", into: glyphMeans, reading: [atlas]),
                ImageGPU.kernel("glyph_ranks", into: ranks, reading: [glyphMeans]),
                ImageGPU.kernel("glyph_tiles", into: target, reading: [source, atlas, means, ranks, colors.texture], buffers: [.value(settings)])
            ]
        }
    }

    private static func means(for source: any MTLTexture, cell: SIMD2<Float>) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(cell.x.isFinite && cell.y.isFinite && cell.x > 0 && cell.y > 0, .parameters)
        let count = { (pixels: Int, size: Float) in Int(min(Float(pixels), max(1, (Float(pixels) / size).rounded(.toNearestOrEven)))) }
        return try ImageGPU.surface(source, width: count(source.width, cell.x), height: count(source.height, cell.y))
    }
}

public struct ImageHalftone: Sendable {
    public struct Plate: Sendable {
        public var radians: Float
        public var phase: SIMD2<Float>

        public init(radians: Float, phase: SIMD2<Float> = .zero) {
            self.radians = radians
            self.phase = phase
        }

        fileprivate func frame(pitch: Float) -> PackedFloat3x2 {
            let rotation = SIMD2<Float>(cos(radians), sin(radians)) / pitch
            return .init(rows: (rotation, SIMD2(-rotation.y, rotation.x), phase))
        }
    }

    public enum Separation: Sendable {
        case monochrome(Plate)
        case process(cyan: Plate, magenta: Plate, yellow: Plate, key: Plate)
    }

    public let separation: Separation
    public let pitch: Float
    public let shape: HalftoneSpot
    public let crossOnset: Float
    public let luminance: SIMD3<Float>
    public let inks: ImageColorTable

    public init(separation: Separation, pitch: Float, inks: ImageColorTable, shape: HalftoneSpot = .round, crossOnset: Float = 1, luminance: SIMD3<Float> = PerceptualColor.rec709LuminanceWeightsFloat)
    {
        self.separation = separation
        self.pitch = pitch
        self.shape = shape
        self.crossOnset = crossOnset
        self.luminance = luminance
        self.inks = inks
    }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target)
        try RenderingError.require(pitch.isFinite && pitch > 0 && (0...1).contains(crossOnset) && (1...2).contains(inks.count) && inks.texture.height == 1, .parameters)
        let plates: (code: HalftoneSeparation, cyan: Plate, magenta: Plate, yellow: Plate, key: Plate) =
            switch separation {
            case .monochrome(let key): (.monochrome, key, key, key, key)
            case .process(let cyan, let magenta, let yellow, let key): (.process, cyan, magenta, yellow, key)
            }
        try RenderingError.require(
            [plates.cyan, plates.magenta, plates.yellow, plates.key].allSatisfy { plate in plate.radians.isFinite && plate.phase.x.isFinite && plate.phase.y.isFinite }, .parameters)
        let settings = HalftonePlates(
            cyan: plates.cyan.frame(pitch: pitch), magenta: plates.magenta.frame(pitch: pitch), yellow: plates.yellow.frame(pitch: pitch), key: plates.key.frame(pitch: pitch),
            luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), crossOnset: crossOnset, spot: shape, separation: plates.code)
        return ImageGPU.kernel("halftone_plates", into: target, reading: [source, inks.texture], buffers: [.value(settings)])
    }
}

public enum ImageGlassRelief: Sendable {
    case raindrops(RaindropSurfaceParameters)
    case blocks(SurfaceParameters)
    case canvas(SurfaceParameters)
    case frosted(FrostedSurfaceParameters)
    case tinyLens(SurfaceParameters)

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        let specification: (function: String, surface: SurfaceParameters, record: Pass.Argument) =
            switch self {
            case .raindrops(let settings): ("surface_raindrops", settings.surface, .value(settings))
            case .blocks(let settings): ("surface_blocks", settings, .value(settings))
            case .canvas(let settings): ("surface_canvas", settings, .value(settings))
            case .frosted(let settings): ("surface_frosted", settings.surface, .value(settings))
            case .tinyLens(let settings): ("surface_tiny_lens", settings, .value(settings))
            }
        try RenderingError.require(
            specification.surface.scale.isFinite && specification.surface.scale > 0 && specification.surface.time.isFinite
                && (target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float), .parameters)
        return ImageGPU.kernel(specification.function, into: target, buffers: [specification.record])
    }
}
