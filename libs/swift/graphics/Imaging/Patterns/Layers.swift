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
