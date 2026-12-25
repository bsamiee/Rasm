public import Color
public import ImagingLayout
internal import MemberwiseInit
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
            return [
                ImageGPU.kernel("cell_means", into: means, reading: [source]), ImageGPU.kernel("cell_means", into: glyphMeans, reading: [atlas]),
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
        let prepass = fine.map { [ImageGPU.kernel("cell_means", into: $0, reading: [source])] } ?? []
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
        return [ImageGPU.kernel("cell_means", into: mean, reading: [source]), ImageGPU.kernel(kernel, into: target, reading: [source, mean, joint], buffers: [settings])]
    }

    private static func means(for source: any MTLTexture, cell: SIMD2<Float>) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(cell.x.isFinite && cell.y.isFinite && cell.x > 0 && cell.y > 0, .parameters)
        let count = { (pixels: Int, size: Float) in Int(min(Float(pixels), max(1, (Float(pixels) / size).rounded(.toNearestOrEven)))) }
        return try ImageGPU.surface(source, width: count(source.width, cell.x), height: count(source.height, cell.y))
    }
}

@MemberwiseInit(.public) public struct ImageHalftone: Sendable {
    @MemberwiseInit(.public) public struct Plate: Equatable, Sendable {
        public var radians: Float
        public var phase: SIMD2<Float> = .zero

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
    public let inks: ImageColorTable
    public var shape: HalftoneSpot = .round
    public var crossOnset: Float = 1
    public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    public var dotGain: Float = 0.06
    public var blackReplacement: Float = 1
    public var inkLimit: Float = 3
    public var inkGamma: Float = 1
    public var centerOffset: SIMD2<Float> = .zero

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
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
            inkLimit: inkLimit, inkGamma: inkGamma, centerOffset: centerOffset)
        return [ImageGPU.kernel("halftone_plates", into: target, reading: [source, inks.texture], buffers: [.value(settings)])]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StarfieldLayer: ImageKernel {
    public static let function = "starfield_layer"

    public init(
        stars: StarParameters, frame: PackedFloat3x2, within: PackedFloat3x2, starColorCount: UInt32, nebula: NoiseSourceParameters, nebulaDensity: Float = 0.5, nebulaGain: Float = 0, dust: Float = 0,
        dimming: Float = 0, dustNoise: NoiseSourceParameters? = nil, dustBand: ClosedRange<Float> = 0.42...0.68, extinction: SIMD3<Float> = SIMD3(0.8, 1, 1.3), nebulaPower: Float = 2,
        densityAlignment: (nebula: Float, dust: Float) = (1, 1), placementJitter: Float? = nil, variationInStops: (size: Float, gain: Float) = (0, 0), spikeRotation: Float = 0, spikeWidth: Float = 1
    ) {
        func magnitude(_ value: Float) -> Float { value.isFinite ? max(0, value) : 0 }
        let low = Self.unit(dustBand.lowerBound)
        self.init(
            stars: stars, nebula: nebula, frame: frame, within: within, starColorCount: starColorCount, nebulaDensity: nebulaDensity, nebulaGain: nebulaGain, dust: dust, dimming: dimming,
            jitter: placementJitter.map(Self.unit) ?? -1, dustNoise: dustNoise ?? nebula, nebulaMask: .init(), dustMask: .init(), dustBand: SIMD2(low, max(low, Self.unit(dustBand.upperBound))),
            extinction: .init(x: magnitude(extinction.x), y: magnitude(extinction.y), z: magnitude(extinction.z)), nebulaPower: nebulaPower.isFinite ? max(Float.ulpOfOne, nebulaPower) : 2,
            nebulaAlignment: Self.unit(densityAlignment.nebula), dustAlignment: Self.unit(densityAlignment.dust),
            variation: SIMD2(magnitude(abs(variationInStops.size)), magnitude(abs(variationInStops.gain))),
            spikeRotation: spikeRotation.isFinite ? spikeRotation.truncatingRemainder(dividingBy: 2 * .pi) : 0, spikeWidth: magnitude(spikeWidth))
    }
    public func validate(into target: any MTLTexture) throws(RenderingError) {
        let elements = stars.elements
        let scalars = [
            elements.growth, elements.rise, elements.lifetime, elements.onset, elements.time, elements.zoom, elements.parallax, elements.fade, stars.flight, stars.halo, stars.spikes, stars.points,
            stars.twinkle, stars.rate
        ]
        try RenderingError.require(
            (0...1).contains(nebulaDensity) && nebulaGain.isFinite && nebulaGain >= 0 && dust.isFinite && dust >= 0 && (0...1).contains(dimming)
                && (starColorCount == 0 || elements.spacing.isFinite && elements.spacing > 0) && scalars.allSatisfy(\.isFinite)
                && [elements.density, elements.size, elements.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
    }

    public func passes(
        coloring palette: ImageColorTable, attaching coverage: [(WritableKeyPath<Self, TextureTableHandle>, (any MTLTexture)?)] = [], into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let clouded = nebulaGain > 0 && nebulaDensity > 0
        try RenderingError.require(palette.texture.height == 1 && Int(starColorCount) <= palette.count && (!clouded || Int(starColorCount) < palette.count), .parameters)
        let bounded = with { layer in
            layer.stars.elements.levels = min(layer.stars.elements.levels, UInt32(UInt32.bitWidth))
            layer.stars.elements.evenness = Self.unit(layer.stars.elements.evenness)
            layer.stars.elements.density.value = layer.stars.elements.density.value.isFinite ? Self.unit(layer.stars.elements.density.value) : .nan
        }
        return [try ImageGPU.pass(bounded, into: target, sampling: [palette.texture], attaching: coverage)]
    }

    private static func unit(_ value: Float) -> Float { value.isFinite ? min(max(value, 0), 1) : 0 }
}

extension FogLayer: ImageKernel {
    public static let function = "fog_layer"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            target.width == Int(lens.width) && target.height == Int(lens.height) && density.value.isFinite && density.least.isFinite && start.isFinite && start >= 0 && extinction.isFinite
                && extinction >= 0 && cutoff >= start && variation.isFinite && variation >= 0 && falloff.isFinite && falloff >= 0 && glow.isFinite && glow >= 0 && abs(forward) < 1, .parameters)
    }

    public func passes(
        through depth: any MTLTexture, coloring palette: ImageColorTable, attaching coverage: [(WritableKeyPath<Self, TextureTableHandle>, (any MTLTexture)?)] = [], into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([depth], target, sampling: [palette.texture])
        try RenderingError.require(palette.texture.height == 1, .parameters)
        return [try Pass(self, into: target, reading: [palette.texture, depth], attaching: coverage)]
    }
}

// --- [RELIEFS] -------------------------------------------------------------------------

extension SurfaceParameters: ImageKernel {
    public static let function = "surface_blocks"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require((target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float) && scale.isFinite && scale > 0, .parameters)
    }

    public func blocks(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }

    public func canvas(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, function: "surface_canvas", into: target)] }

    public func tinyLens(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, function: "surface_tiny_lens", into: target)] }
}

extension FrostedSurfaceParameters: ImageKernel {
    public static let function = "surface_frosted"

    public func validate(into target: any MTLTexture) throws(RenderingError) { try surface.validate(into: target) }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension RaindropSurfaceParameters: ImageKernel {
    public static let function = "surface_raindrops"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            (target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float) && elements.spacing.isFinite && elements.spacing > 0 && (1...32).contains(elements.levels)
                && elements.time.isFinite && [elements.density, elements.size, elements.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite } && length.isFinite && length >= 1
                && (0...1).contains(variation) && (0...1).contains(softness), .parameters)
    }

    public func passes(attaching coverage: [(WritableKeyPath<Self, TextureTableHandle>, (any MTLTexture)?)] = [], into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, attaching: coverage)]
    }
}
