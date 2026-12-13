internal import Darwin
public import ImagingLayout
public import ShadingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageColorTable: Sendable {
    public let count: Int
    let texture: any MTLTexture

    public init(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(MetalPipelineError) {
        count = samples.count
        texture = try ImageGPU.table(samples, on: device, rowWidth: rowWidth)
    }
}

public enum ImageAtmosphere: Sendable {
    case fog(depth: any MTLTexture, colors: ImageColorTable, settings: FogLayer)
    case stars(colors: ImageColorTable, settings: StarfieldLayer)

    public func pass(into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        switch self {
        case .fog(let depth, let colors, let settings):
            try ImageGPU.match([depth], target, "Depth fog")
            try PassGraph.require(
                target.width == Int(settings.lens.width) && target.height == Int(settings.lens.height) && colors.texture.height == 1 && settings.start.isFinite && settings.start >= 0
                    && settings.extinction.isFinite && settings.extinction >= 0 && settings.cutoff >= settings.start && settings.variation.isFinite && settings.variation >= 0, subject: "Depth fog",
                message: "Projection and depth must cover the destination, with a single-row ramp and valid extinction")
            return ImageGPU.kernel("fog_layer", into: target, reading: [colors.texture, depth], buffers: [.value(settings)])
        case .stars(let colors, let settings):
            try PassGraph.require(
                colors.texture.height == 1 && settings.starColorCount > 0 && Int(settings.starColorCount) <= colors.count, subject: "Stars",
                message: "Provide a row of star colors followed by optional nebula colors")
            return ImageGPU.kernel("starfield_layer", into: target, reading: [colors.texture], buffers: [.value(settings)])
        }
    }
}

public enum ImageMosaic: Sendable {
    case grid(cell: SIMD2<Float>)
    case sites(MosaicSites)
    case glyphs(atlas: any MTLTexture, glyphCount: Int, cell: SIMD2<Float>, colors: ImageColorTable, settings: GlyphTiles)

    public static func voronoi(pitch: Float, randomness: Float = 1, distanceExponent: Float = 2, seed: SeedParameters = .init()) -> Self {
        let cells = NoiseSourceParameters(
            scaleX: 1, scaleY: 1, driftX: 0, driftY: 0, evolution: 0, octaves: .init(detail: 0, roughness: 0.5, lacunarity: 2), distortion: 0, first: distanceExponent, second: randomness, third: 0,
            basis: .voronoi, dimensions: 2, variant: VoronoiFeature.f1.rawValue, profile: .sine)
        return .sites(MosaicSites(pitch: pitch, cells: cells, seed: seed))
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> [Pass] {
        try ImageGPU.match([source], target, "Image mosaic")
        switch self {
        case .grid(let cell):
            let means = try Self.means(for: source, cell: cell)
            return [ImageGPU.kernel("cell_means", into: means, reading: [source]), ImageGPU.kernel("mosaic_cells", into: target, reading: [source, means])]
        case .sites(let settings):
            let cells = settings.cells
            let validVoronoi = cells.basis != .voronoi || (cells.first.isFinite && cells.first > 0 && (0...1).contains(cells.second))
            try PassGraph.require(
                settings.pitch.isFinite && settings.pitch > 0 && validVoronoi && (1...4).contains(cells.dimensions), subject: "Image mosaic",
                message: "Site pitch and the parameters of the selected noise basis must be valid")
            return [ImageGPU.kernel("mosaic_sites", into: target, reading: [source], buffers: [.value(settings)])]
        case .glyphs(let atlas, let glyphCount, let cell, let colors, let settings):
            try ImageGPU.requireDisjoint([atlas], from: target, "Glyph mosaic")
            let side = Int(settings.side)
            try PassGraph.require(
                side > 0 && atlas.width.isMultiple(of: side) && atlas.height.isMultiple(of: side) && glyphCount > 0 && glyphCount <= (atlas.width / side) * (atlas.height / side)
                    && colors.texture.width >= 2, subject: "Glyph mosaic", message: "The atlas must contain a square-cell grid, with an ink and paper color")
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

    private static func means(for source: any MTLTexture, cell: SIMD2<Float>) throws(MetalPipelineError) -> any MTLTexture {
        try PassGraph.require(cell.x.isFinite && cell.y.isFinite && cell.x > 0 && cell.y > 0, subject: "Image mosaic", message: "Cell width and height must be positive")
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

    public init(separation: Separation, pitch: Float, inks: ImageColorTable, shape: HalftoneSpot = .round, crossOnset: Float = 1, luminance: SIMD3<Float> = SIMD3(0.2126, 0.7152, 0.0722)) {
        self.separation = separation
        self.pitch = pitch
        self.shape = shape
        self.crossOnset = crossOnset
        self.luminance = luminance
        self.inks = inks
    }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        try ImageGPU.match([source], target, "Halftone")
        try PassGraph.require(
            pitch.isFinite && pitch > 0 && (0...1).contains(crossOnset) && (1...2).contains(inks.count) && inks.texture.height == 1, subject: "Halftone",
            message: "Provide a positive dot pitch, a cross onset in 0...1, and the key ink followed by optional paper")
        let plates: (code: HalftoneSeparation, cyan: Plate, magenta: Plate, yellow: Plate, key: Plate) =
            switch separation {
            case .monochrome(let key): (.monochrome, key, key, key, key)
            case .process(let cyan, let magenta, let yellow, let key): (.process, cyan, magenta, yellow, key)
            }
        try PassGraph.require(
            [plates.cyan, plates.magenta, plates.yellow, plates.key].allSatisfy { plate in plate.radians.isFinite && plate.phase.x.isFinite && plate.phase.y.isFinite }, subject: "Halftone",
            message: "Screen angles and phases must be finite")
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

    public func pass(into target: any MTLTexture) throws(MetalPipelineError) -> Pass {
        let specification: (function: String, surface: SurfaceParameters, record: Pass.Argument) =
            switch self {
            case .raindrops(let settings): ("surface_raindrops", settings.surface, .value(settings))
            case .blocks(let settings): ("surface_blocks", settings, .value(settings))
            case .canvas(let settings): ("surface_canvas", settings, .value(settings))
            case .frosted(let settings): ("surface_frosted", settings.surface, .value(settings))
            case .tinyLens(let settings): ("surface_tiny_lens", settings, .value(settings))
            }
        try PassGraph.require(
            specification.surface.scale.isFinite && specification.surface.scale > 0 && specification.surface.time.isFinite
                && (target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float), subject: "Glass relief",
            message: "Use a positive cell scale, finite time, and a four-channel floating-point destination for offsets, height, and coverage")
        return ImageGPU.kernel(specification.function, into: target, buffers: [specification.record])
    }
}
