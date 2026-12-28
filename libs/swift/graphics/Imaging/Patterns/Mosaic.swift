internal import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageColorTable: Sendable {
    public let count: Int
    public let texture: any MTLTexture

    public init(_ samples: [SIMD4<Float>], on device: any MTLDevice, rowWidth: Int? = nil) throws(RenderingError) {
        count = samples.count
        texture = try ImageGPU.table(samples, on: device, rowWidth: rowWidth)
    }
}

public enum ImageMosaic: Sendable {
    case grid(cell: SIMD2<Float>, finish: Mosaic_finish = .init(), grout: SIMD4<Float> = SIMD4(0, 0, 0, 1))
    case sites(Mosaic_sites, grout: SIMD4<Float> = SIMD4(0, 0, 0, 1))
    case glyphs(atlas: any MTLTexture, glyphCount: Int, cell: SIMD2<Float>, colors: ImageColorTable, settings: Glyph_tiles, followEdges: Float = 0)

    public static func voronoi(
        pitch: Float, randomness: Float = 1, distanceExponent: Float = 2, seed: metal_seed_parameters = .init(), finish: Mosaic_finish = .init(), grout: SIMD4<Float> = SIMD4(0, 0, 0, 1)
    ) -> Self {
        let cells = metal_noise_source_parameters(
            scale_x: 1, scale_y: 1, drift_x: 0, drift_y: 0, evolution: 0, octaves: .init(detail: 0, roughness: 0.5, lacunarity: 2, damping: 0, advection: 0, turn: 0), distortion: 0, stages: 0,
            dimensions: 2, basis: .voronoi, perlin: .init(), voronoi: .init(feature: .f1, exponent: distanceExponent, randomness: randomness, smoothness: 0), gabor: .init(), magic: .init(),
            wave: .init(), shard: .init())
        return .sites(Mosaic_sites(pitch: pitch, cells: cells, seed: seed, finish: finish), grout: grout)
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
            try RenderingError.requireDisjoint([atlas], from: target)
            let side = Int(settings.side)
            try RenderingError.require(
                side > 0 && atlas.width.isMultiple(of: side) && atlas.height.isMultiple(of: side) && glyphCount > 0 && glyphCount <= (atlas.width / side) * (atlas.height / side)
                    && colors.texture.width >= 2 && (0...1).contains(followEdges), .parameters)
            let means = try Self.means(for: source, cell: cell)
            let glyphMeans = try ImageGPU.surface(target, width: atlas.width / side, height: atlas.height / side)
            let inks = try ImageGPU.surface(target, width: glyphCount, height: 1)
            let ranks = try ImageGPU.surface(inks)
            let alignment = try followEdges > 0 ? ImageGPU.surface(target, width: means.width, height: means.height) : nil
            let record = Pass.attach(settings, [(\.alignment, alignment)])
            let aligned = alignment.map { texture in
                ImageGPU.kernel("glyph_alignment", into: texture, reading: [means], buffers: [.value(Glyph_alignment(luminance: settings.luminance, follow: followEdges))])
            }
            let measured = try Self.averaged(source, into: means) + Self.averaged(atlas, into: glyphMeans) + [ImageGPU.kernel("glyph_inks", into: inks, reading: [glyphMeans])]
            let tiles = ImageGPU.kernel("glyph_tiles", into: target, reading: [source, atlas, means, ranks, colors.texture], buffers: [.value(record)], indirectReads: alignment.map { [$0] })
            return try measured + ImageSorting.rows(of: inks, by: inks, into: ranks, channel: 1) + [aligned].compactMap(\.self) + [tiles]
        }
    }

    private static func requireFinish(_ finish: Mosaic_finish) throws(RenderingError) {
        try RenderingError.require(finish.grout.isFinite && finish.grout >= 0 && finish.bevel.isFinite && finish.bevel >= 0 && finish.light.x.isFinite && finish.light.y.isFinite, .parameters)
    }

    private static func siteTiled(from source: any MTLTexture, to target: any MTLTexture, grout: SIMD4<Float>, settings: Mosaic_sites) throws(RenderingError) -> [Pass] {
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
        _ kernel: String, from source: any MTLTexture, mean: any MTLTexture, to target: any MTLTexture, grout: SIMD4<Float>, finish: Mosaic_finish, settings: Pass.Argument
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Starfield_layer: ImageKernel {
    public static let function = "starfield_layer"

    public init(
        stars: metal_star_parameters, frame: metal_packed_float3x2, within: metal_packed_float3x2, starColorCount: UInt32, nebula: metal_noise_source_parameters, nebulaDensity: Float = 0.5,
        nebulaGain: Float = 0, dust: Float = 0, dimming: Float = 0, dustNoise: metal_noise_source_parameters? = nil, dustBand: ClosedRange<Float> = 0.42...0.68,
        extinction: SIMD3<Float> = SIMD3(0.8, 1, 1.3), nebulaPower: Float = 2, densityAlignment: (nebula: Float, dust: Float) = (1, 1)
    ) {
        func magnitude(_ value: Float) -> Float { value.isFinite ? max(0, value) : 0 }
        let low = Self.unit(dustBand.lowerBound)
        self.init(
            stars: stars, nebula: nebula, frame: frame, within: within, star_color_count: starColorCount, nebula_density: nebulaDensity, nebula_gain: nebulaGain,
            nebula_power: nebulaPower.isFinite ? max(Float.ulpOfOne, nebulaPower) : 2, dust: dust, dimming: dimming, dust_noise: dustNoise ?? nebula, nebula_mask: .init(), dust_mask: .init(),
            dust_band: SIMD2(low, max(low, Self.unit(dustBand.upperBound))), extinction: .init(x: magnitude(extinction.x), y: magnitude(extinction.y), z: magnitude(extinction.z)),
            nebula_alignment: Self.unit(densityAlignment.nebula), dust_alignment: Self.unit(densityAlignment.dust), reserved: 0)
    }

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        let elements = stars.population.elements
        let scalars = [
            elements.separation, elements.attraction, elements.launch, elements.wander, elements.lifetime, elements.onset, elements.time, elements.zoom, elements.parallax, elements.fade, stars.flight,
            stars.halo, stars.spikes, stars.twinkle, stars.twinkle_rate, stars.crowding
        ]
        try RenderingError.require(
            (0...1).contains(nebula_density) && nebula_gain.isFinite && nebula_gain >= 0 && dust.isFinite && dust >= 0 && (0...1).contains(dimming)
                && (star_color_count == 0 || elements.spacing.isFinite && elements.spacing > 0 && stars.floor > 0) && scalars.allSatisfy(\.isFinite)
                && [elements.density, elements.size, elements.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite }, .parameters)
    }

    public func passes(
        coloring palette: ImageColorTable, attaching coverage: [(WritableKeyPath<Self, metal_table_texture>, (any MTLTexture)?)] = [], into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let clouded = nebula_gain > 0 && nebula_density > 0
        try RenderingError.require(palette.texture.height == 1 && Int(star_color_count) <= palette.count && (!clouded || Int(star_color_count) < palette.count), .parameters)
        let bounded = with { layer in
            layer.stars.population.elements.levels = min(layer.stars.population.elements.levels, UInt32(metal_scatter_levels))
            layer.stars.population.elements.evenness = Self.unit(layer.stars.population.elements.evenness)
            layer.stars.population.elements.density.value = Self.unit(layer.stars.population.elements.density.value)
        }
        return [try ImageGPU.pass(bounded, into: target, sampling: [palette.texture], attaching: coverage)]
    }

    private static func unit(_ value: Float) -> Float { value.isFinite ? min(max(value, 0), 1) : 0 }
}

extension Fog_layer: ImageKernel {
    public static let function = "fog_layer"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            target.width == Int(view.camera.lens.width) && target.height == Int(view.camera.lens.height) && density.value.isFinite && density.least.isFinite && start.isFinite && start >= 0
                && extinction.isFinite && extinction >= 0 && cutoff >= start && variation.isFinite && variation >= 0 && falloff.isFinite && falloff >= 0 && glow.isFinite && glow >= 0
                && abs(forward) < 1, .parameters)
    }

    public func passes(
        through depth: any MTLTexture, coloring palette: ImageColorTable, attaching coverage: [(WritableKeyPath<Self, metal_table_texture>, (any MTLTexture)?)] = [], into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([depth], target, sampling: [palette.texture])
        try RenderingError.require(palette.texture.height == 1, .parameters)
        return [try Pass(self, into: target, reading: [palette.texture, depth], attaching: coverage)]
    }
}

// --- [RELIEFS] -------------------------------------------------------------------------

extension Glass_texture: ImageKernel {
    public static let function = "glass_texture"

    public static func blocks(cell: Float, seed: metal_seed_parameters = .init()) -> Self { Self(seed: seed, cell: cell, edge: 4, corners: 1, dome: 1, mean: 0.64) }

    public static func canvas(cell: Float, seed: metal_seed_parameters = .init()) -> Self { Self(seed: seed, cell: cell / 2, edge: 2, corners: 1, dome: 1, woven: 1, mean: 0.5) }

    public static func tinyLens(cell: Float, seed: metal_seed_parameters = .init()) -> Self { Self(seed: seed, cell: cell, edge: 2, corners: 0, dome: 0.5, mean: .pi / 6) }

    public static func frosted(cell: Float, roughness: Float = 1, octaves: metal_octaves_parameters, seed: metal_seed_parameters = .init()) -> Self {
        Self(seed: seed, cell: cell, edge: 2, corners: 0, dome: 1, mean: 0, pressed: 0, roughness: roughness, octaves: octaves)
    }

    private init(
        seed: metal_seed_parameters, cell: Float, edge: Float, corners: Float, dome: Float, woven: Float = 0, mean: Float, pressed: Float = 1, roughness: Float = 0,
        octaves: metal_octaves_parameters = .init()
    ) {
        self.init()
        (self.seed, self.cell, self.edge, self.corners, self.dome) = (seed, cell, edge, corners, dome)
        (self.woven, self.mean, self.pressed, self.roughness, self.octaves) = (woven, mean, pressed, roughness, octaves)
    }

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float, .pixelFormat(target.pixelFormat))
        try RenderingError.require(cell.isFinite && cell > 0 && [edge, corners, dome, woven, mean, pressed, roughness].allSatisfy(\.isFinite), .parameters)
    }

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}

extension Surface_raindrops_parameters: ImageKernel {
    public static let function = "surface_raindrops"

    public func validate(into target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(
            (target.pixelFormat == .rgba16Float || target.pixelFormat == .rgba32Float) && elements.spacing.isFinite && elements.spacing > 0 && (1...32).contains(elements.levels)
                && elements.time.isFinite && [elements.density, elements.size, elements.gain].allSatisfy { $0.value.isFinite && $0.least.isFinite } && length.isFinite && length >= 1
                && (0...1).contains(variation) && (0...1).contains(softness), .parameters)
    }

    public func passes(attaching coverage: [(WritableKeyPath<Self, metal_table_texture>, (any MTLTexture)?)] = [], into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, attaching: coverage)]
    }
}
