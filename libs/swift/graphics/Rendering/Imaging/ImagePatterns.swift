public import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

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
    case stars(
        colors: ImageColorTable, settings: StarfieldLayer, densityCoverage: (any MTLTexture)? = nil, sizeCoverage: (any MTLTexture)? = nil, gainCoverage: (any MTLTexture)? = nil,
        nebulaCoverage: (any MTLTexture)? = nil, dustCoverage: (any MTLTexture)? = nil)

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .fog(let depth, let colors, let settings, let densityCoverage):
            let reads = densityCoverage.map { [$0] } ?? []
            try ImageGPU.match([depth], target)
            try ImageGPU.requireDisjoint(reads, from: target)
            try RenderingError.require(
                target.width == Int(settings.lens.width) && target.height == Int(settings.lens.height) && colors.texture.height == 1 && settings.density.value.isFinite
                    && settings.density.least.isFinite && settings.start.isFinite && settings.start >= 0 && settings.extinction.isFinite && settings.extinction >= 0
                    && settings.cutoff >= settings.start && settings.variation.isFinite && settings.variation >= 0 && settings.falloff.isFinite && settings.falloff >= 0 && settings.glow.isFinite
                    && settings.glow >= 0 && abs(settings.forward) < 1, .parameters)
            let record = ImageGPU.attach(settings, [(\.density.coverage, densityCoverage)])
            return ImageGPU.kernel("fog_layer", into: target, reading: [colors.texture, depth], buffers: [.value(record)], indirectReads: reads)
        case .stars(let colors, let settings, let densityCoverage, let sizeCoverage, let gainCoverage, let nebulaCoverage, let dustCoverage):
            let masks: [(WritableKeyPath<StarfieldLayer, TextureTableHandle>, (any MTLTexture)?)] = [
                (\.stars.population.elements.density.coverage, densityCoverage), (\.stars.population.elements.size.coverage, sizeCoverage), (\.stars.population.elements.gain.coverage, gainCoverage), (\.nebulaMask, nebulaCoverage),
                (\.dustMask, dustCoverage)
            ]
            let reads = masks.compactMap(\.1)
            try ImageGPU.requireDisjoint([colors.texture] + reads, from: target)
            try RenderingError.require(([colors.texture] + reads).allSatisfy { $0.device === target.device }, .sameDevice)
            try RenderingError.require(reads.allSatisfy { $0.textureType == .type2D }, .textureType(.type2D))
            try RenderingError.require(reads.allSatisfy { !$0.isFramebufferOnly }, .framebufferAccess)
            try RenderingError.require(reads.allSatisfy { $0.storageMode != .memoryless }, .storageMode(.memoryless))
            switch reads.first(where: { !$0.usage.isEmpty && !$0.usage.contains(.shaderRead) }) {
            case let texture?: throw .init(.unmet(.textureUsage(texture.usage)))
            case nil: ()
            }
            let elements = settings.stars.population.elements
            let clouded = settings.nebulaGain > 0 && settings.nebulaDensity > 0
            let optics = settings.stars
            let starScalars = [
                elements.separation, elements.attraction, elements.launch, elements.wander, elements.lifetime, elements.onset, elements.time, elements.zoom, elements.parallax, elements.fade,
                optics.flight, optics.halo, optics.spikes, optics.twinkle, optics.twinkleRate, optics.crowding
            ]
            try RenderingError.require(
                colors.texture.height == 1 && Int(settings.starColorCount) <= colors.count && (!clouded || Int(settings.starColorCount) < colors.count) && (0...1).contains(settings.nebulaDensity)
                    && settings.nebulaGain.isFinite && settings.nebulaGain >= 0 && settings.dust.isFinite && settings.dust >= 0 && (0...1).contains(settings.dimming)
                    && (settings.starColorCount == 0 || elements.spacing.isFinite && elements.spacing > 0 && optics.floor > 0) && starScalars.allSatisfy(\.isFinite)
                    && [elements.density, elements.size, elements.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
            var record = ImageGPU.attach(settings, masks)
            record.stars.population.elements.levels = min(elements.levels, UInt32(UInt32.bitWidth))
            record.stars.population.elements.evenness = Self.unit(elements.evenness)
            record.stars.population.elements.density.value = Self.unit(elements.density.value)
            return ImageGPU.kernel("starfield_layer", into: target, reading: [colors.texture], buffers: [.value(record)], indirectReads: reads)
        }
    }

    fileprivate static func unit(_ value: Float) -> Float { value.isFinite ? min(max(value, 0), 1) : 0 }
}

public enum ImageMosaic: Sendable {
    case grid(cell: SIMD2<Float>, finish: MosaicFinish = .init(), grout: SIMD4<Float> = SIMD4(0, 0, 0, 1))
    case sites(MosaicSites, grout: SIMD4<Float> = SIMD4(0, 0, 0, 1))
    case glyphs(atlas: any MTLTexture, glyphCount: Int, cell: SIMD2<Float>, colors: ImageColorTable, settings: GlyphTiles, followEdges: Float = 0)

    public static func voronoi(
        pitch: Float, randomness: Float = 1, distanceExponent: Float = 2, seed: SeedParameters = .init(), finish: MosaicFinish = .init(), grout: SIMD4<Float> = SIMD4(0, 0, 0, 1)
    ) -> Self {
        let cells = NoiseSourceParameters(
            scaleX: 1, scaleY: 1, driftX: 0, driftY: 0, evolution: 0, octaves: .init(detail: 0, roughness: 0.5, lacunarity: 2), distortion: 0, dimensions: 2, basis: .voronoi, perlin: .init(),
            voronoi: .init(feature: .f1, exponent: distanceExponent, randomness: randomness, smoothness: 0), gabor: .init(), magic: .init(), wave: .init())
        return .sites(MosaicSites(pitch: pitch, cells: cells, seed: seed, finish: finish), grout: grout)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        switch self {
        case .grid(let cell, let finish, let grout):
            let means = try Self.means(for: source, cell: cell)
            return try Self.tiled("mosaic_cells", from: source, mean: means, to: target, grout: grout, finish: finish, settings: .value(finish))
        case .sites(let settings, let grout):
            let cells = settings.cells
            let validVoronoi = cells.basis != .voronoi || (cells.voronoi.exponent.isFinite && cells.voronoi.exponent > 0 && (0...1).contains(cells.voronoi.randomness))
            try RenderingError.require(settings.pitch.isFinite && settings.pitch > 0 && validVoronoi && (1...4).contains(cells.dimensions), .parameters)
            let plain =
                settings.pitch >= 1 && cells.basis == .voronoi && cells.dimensions == 2 && cells.octaves.detail == 0 && cells.distortion == 0 && cells.voronoi.smoothness == 0
                && cells.voronoi.feature == .f1
            return try plain
                ? Self.siteTiled(from: source, to: target, grout: grout, settings: settings)
                : Self.tiled(
                    "mosaic_sites", from: source, mean: Self.means(for: source, cell: SIMD2(repeating: settings.pitch)), to: target, grout: grout, finish: settings.finish, settings: .value(settings))
        case .glyphs(let atlas, let glyphCount, let cell, let colors, let settings, let followEdges):
            try ImageGPU.requireDisjoint([atlas], from: target)
            let side = Int(settings.side)
            try RenderingError.require(
                side > 0 && atlas.width.isMultiple(of: side) && atlas.height.isMultiple(of: side) && glyphCount > 0 && glyphCount <= (atlas.width / side) * (atlas.height / side)
                    && colors.texture.width >= 2 && (0...1).contains(followEdges), .parameters)
            let means = try Self.means(for: source, cell: cell)
            let glyphMeans = try ImageGPU.surface(target, width: atlas.width / side, height: atlas.height / side)
            let ranks = try ImageGPU.surface(target, width: glyphCount, height: 1)
            let alignment = try followEdges > 0 ? ImageGPU.surface(target, width: means.width, height: means.height) : nil
            let record = ImageGPU.attach(settings, [(\.alignment, alignment)])
            let aligned = alignment.map { texture in
                ImageGPU.kernel("glyph_alignment", into: texture, reading: [means], buffers: [.value(GlyphAlignment(luminance: settings.luminance, follow: followEdges))])
            }
            return try Self.averaged(source, into: means) + Self.averaged(atlas, into: glyphMeans) + [
                ImageGPU.kernel("glyph_ranks", into: ranks, reading: [glyphMeans])
            ] + (aligned.map { [$0] } ?? []) + [
                ImageGPU.kernel("glyph_tiles", into: target, reading: [source, atlas, means, ranks, colors.texture], buffers: [.value(record)], indirectReads: alignment.map { [$0] })
            ]
        }
    }

    private static func requireFinish(_ finish: MosaicFinish) throws(RenderingError) {
        try RenderingError.require(finish.grout.isFinite && finish.grout >= 0 && finish.bevel.isFinite && finish.bevel >= 0 && finish.light.x.isFinite && finish.light.y.isFinite, .parameters)
    }

    private static func siteTiled(from source: any MTLTexture, to target: any MTLTexture, grout: SIMD4<Float>, settings: MosaicSites) throws(RenderingError) -> [Pass] {
        try Self.requireFinish(settings.finish)
        let voronoi = settings.cells.voronoi
        let jitter = Double(voronoi.randomness)
        let exponent = Double(voronoi.exponent)
        let axis = 0.5 * (1 + jitter)
        let support = exponent < 1 ? 2 * axis + 2 : Double.infinity
        let reach = jitter == 0 ? 0.5 : min(axis * exp2(1 / exponent), support)
        let padding = 2 * (Int((reach + jitter).rounded(.up)) + 1)
        func slots(_ pixels: Int) -> Int { Int((1 / (settings.pitch / Float(pixels))).rounded(.up)) + padding }
        let siteMeans = try ImageGPU.surface(source, width: slots(source.width), height: slots(source.height))
        let fine = try settings.pitch > 4 ? Self.means(for: source, cell: SIMD2(repeating: settings.pitch / 4)) : nil
        let joint = try ImageGPU.table([grout], on: target.device)
        let prepass = try fine.map { means throws(RenderingError) in try Self.averaged(source, into: means) } ?? []
        return prepass + [
            ImageGPU.kernel("mosaic_site_means", into: siteMeans, reading: [source, fine ?? source], buffers: [.value(settings)]),
            ImageGPU.kernel("mosaic_sites", into: target, reading: [source, siteMeans, joint], buffers: [.value(settings)])
        ]
    }

    private static func tiled(
        _ kernel: String, from source: any MTLTexture, mean: any MTLTexture, to target: any MTLTexture, grout: SIMD4<Float>, finish: MosaicFinish, settings: Pass.Argument
    ) throws(RenderingError) -> [Pass] {
        try Self.requireFinish(finish)
        let joint = try ImageGPU.table([grout], on: target.device)
        return try Self.averaged(source, into: mean) + [ImageGPU.kernel(kernel, into: target, reading: [source, mean, joint], buffers: [settings])]
    }

    private static func averaged(_ source: any MTLTexture, into means: any MTLTexture) throws(RenderingError) -> [Pass] {
        let rows = try ImageGPU.surface(source, width: means.width)
        return [ImageGPU.kernel("cell_means", into: rows, reading: [source]), ImageGPU.kernel("cell_means", into: means, reading: [rows])]
    }

    private static func means(for source: any MTLTexture, cell: SIMD2<Float>) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(cell.x.isFinite && cell.y.isFinite && cell.x > 0 && cell.y > 0, .parameters)
        let count = { (pixels: Int, size: Float) in Int(min(Float(pixels), max(1, (Float(pixels) / size).rounded(.toNearestOrEven)))) }
        return try ImageGPU.surface(source, width: count(source.width, cell.x), height: count(source.height, cell.y))
    }
}

public struct ImageHalftone: Sendable {
    public struct Plate: Equatable, Sendable {
        public var radians: Float
        public var phase: SIMD2<Float>

        public init(radians: Float, phase: SIMD2<Float> = .zero) {
            self.radians = radians
            self.phase = phase
        }

        public func frame(pitch: Float) -> PackedFloat3x2 {
            let rotation = SIMD2<Float>(cos(radians), sin(radians)) / pitch
            return .init(rows: (SIMD2(rotation.x, -rotation.y), SIMD2(rotation.y, rotation.x), phase))
        }
    }

    public enum Separation: Equatable, Sendable {
        case monochrome(Plate)
        case process(cyan: Plate, magenta: Plate, yellow: Plate, key: Plate)

        public static let offset: Self = .process(cyan: Plate(radians: .pi / 12), magenta: Plate(radians: 5 * .pi / 12), yellow: Plate(radians: 0), key: Plate(radians: .pi / 4))
    }

    public let separation: Separation
    public let pitch: Float
    public let shape: HalftoneSpot
    public let crossOnset: Float
    public let luminance: SIMD3<Float>
    public let inks: ImageColorTable
    public let dotGain: Float
    public let blackReplacement: Float
    public let inkLimit: Float
    public let inkGamma: Float
    public let centerOffset: SIMD2<Float>

    public init(
        separation: Separation, pitch: Float, inks: ImageColorTable, shape: HalftoneSpot = .round, crossOnset: Float = 1, luminance: SIMD3<Float> = PerceptualColor.rec709LuminanceWeightsFloat,
        dotGain: Float = 0.06, blackReplacement: Float = 1, inkLimit: Float = 3, inkGamma: Float = 1, centerOffset: SIMD2<Float> = .zero
    ) {
        self.separation = separation
        self.pitch = pitch
        self.shape = shape
        self.crossOnset = crossOnset
        self.luminance = luminance
        self.inks = inks
        self.dotGain = dotGain
        self.blackReplacement = blackReplacement
        self.inkLimit = inkLimit
        self.inkGamma = inkGamma
        self.centerOffset = centerOffset
    }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target)
        try RenderingError.require(
            pitch.isFinite && pitch > 0 && (0...1).contains(crossOnset) && (0...0.25).contains(dotGain) && (0...1).contains(blackReplacement) && (1...4).contains(inkLimit) && inkGamma.isFinite
                && inkGamma > 0 && centerOffset.x.isFinite && centerOffset.y.isFinite && (1...2).contains(inks.count) && inks.texture.height == 1, .parameters)
        let plates: (code: HalftoneSeparation, cyan: Plate, magenta: Plate, yellow: Plate, key: Plate) =
            switch separation {
            case .monochrome(let key): (.monochrome, key, key, key, key)
            case .process(let cyan, let magenta, let yellow, let key): (.process, cyan, magenta, yellow, key)
            }
        try RenderingError.require(
            [plates.cyan, plates.magenta, plates.yellow, plates.key].allSatisfy { plate in plate.radians.isFinite && plate.phase.x.isFinite && plate.phase.y.isFinite }, .parameters)
        let settings = HalftonePlates(
            cyan: plates.cyan.frame(pitch: pitch), magenta: plates.magenta.frame(pitch: pitch), yellow: plates.yellow.frame(pitch: pitch), key: plates.key.frame(pitch: pitch),
            luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), crossOnset: crossOnset, spot: shape, separation: plates.code, dotGain: dotGain, blackReplacement: blackReplacement,
            inkLimit: inkLimit, inkGamma: inkGamma, centerOffset: centerOffset, inks: .init(cyan: .init(x: 0.0015, y: 0.3535, z: 0.772), magenta: .init(x: 0.7977, y: 0.004, z: 0.2162), yellow: .init(x: 1, y: 0.8512, z: 0.0015)))
        return ImageGPU.kernel("halftone_plates", into: target, reading: [source, inks.texture], buffers: [.value(settings)])
    }
}

public enum ImageGlassRelief: Sendable {
    case raindrops(RaindropSurfaceParameters, densityCoverage: (any MTLTexture)? = nil, sizeCoverage: (any MTLTexture)? = nil, gainCoverage: (any MTLTexture)? = nil)
    case blocks(SurfaceParameters)
    case canvas(SurfaceParameters)
    case frosted(FrostedSurfaceParameters)
    case tinyLens(SurfaceParameters)

    public func pass(into target: any MTLTexture) throws(RenderingError) -> Pass {
        try RenderingError.require(target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, .parameters)
        let specification: (function: String, surface: SurfaceParameters, record: Pass.Argument)
        switch self {
        case .raindrops(let settings, let density, let size, let gain):
            let reads = [density, size, gain].compactMap(\.self)
            try ImageGPU.requireDisjoint(reads, from: target)
            let drops = settings.elements
            try RenderingError.require(
                drops.spacing.isFinite && drops.spacing > 0 && (1...32).contains(drops.levels) && drops.time.isFinite
                    && [drops.density, drops.size, drops.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite } && settings.length.isFinite && settings.length >= 1
                    && (0...1).contains(settings.variation) && (0...1).contains(settings.softness), .parameters)
            let record = ImageGPU.attach(settings, [(\.elements.density.coverage, density), (\.elements.size.coverage, size), (\.elements.gain.coverage, gain)])
            return ImageGPU.kernel("surface_raindrops", into: target, buffers: [.value(record)], indirectReads: reads)
        case .blocks(let settings): specification = ("surface_blocks", settings, .value(settings))
        case .canvas(let settings): specification = ("surface_canvas", settings, .value(settings))
        case .frosted(let settings): specification = ("surface_frosted", settings.surface, .value(settings))
        case .tinyLens(let settings): specification = ("surface_tiny_lens", settings, .value(settings))
        }
        try RenderingError.require(specification.surface.scale.isFinite && specification.surface.scale > 0, .parameters)
        return ImageGPU.kernel(specification.function, into: target, buffers: [specification.record])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StarfieldLayer {
    public init(
        stars: StarParameters, frame: PackedFloat3x2, within: PackedFloat3x2, starColorCount: UInt32, nebula: NoiseSourceParameters, nebulaDensity: Float = 0.5, nebulaGain: Float = 0, dust: Float = 0,
        dimming: Float = 0, dustNoise: NoiseSourceParameters? = nil, dustBand: ClosedRange<Float> = 0.42...0.68, extinction: SIMD3<Float> = SIMD3(0.8, 1, 1.3), nebulaPower: Float = 2,
        densityAlignment: (nebula: Float, dust: Float) = (1, 1)
    ) {
        func magnitude(_ value: Float) -> Float { value.isFinite ? max(0, value) : 0 }
        let low = ImageAtmosphere.unit(dustBand.lowerBound)
        self.init(
            stars: stars, nebula: nebula, frame: frame, within: within, starColorCount: starColorCount, nebulaDensity: nebulaDensity, nebulaGain: nebulaGain, dust: dust, dimming: dimming,
            dustNoise: dustNoise ?? nebula, nebulaMask: .init(), dustMask: .init(),
            dustBand: SIMD2(low, max(low, ImageAtmosphere.unit(dustBand.upperBound))), extinction: .init(x: magnitude(extinction.x), y: magnitude(extinction.y), z: magnitude(extinction.z)),
            nebulaPower: nebulaPower.isFinite ? max(Float.ulpOfOne, nebulaPower) : 2, nebulaAlignment: ImageAtmosphere.unit(densityAlignment.nebula),
            dustAlignment: ImageAtmosphere.unit(densityAlignment.dust), reserved: 0)
    }
}
