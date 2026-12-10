internal import Foundation
internal import ShaderABI
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

internal protocol EmptyUniformInitializable {
    init()
}

internal protocol CatalogDescriptor: Sendable {
    var entry: (name: String, usage: Shader.UsageType) { get }
    func emptyDescriptor(in library: ShaderLibrary) -> (shader: Shader, usage: Shader.UsageType)
}

internal struct EffectUniforms: BitwiseCopyable, EmptyUniformInitializable, Sendable {
    var primary: SIMD4<Float>
    var secondary: SIMD4<Float>
    var params0: SIMD4<Float>
    var params1: SIMD4<Float>
    var params2: SIMD4<Float>
    var flags: UInt32
    var mode: UInt32
    var seed: UInt32
    var time: Float

    init() {
        self.init(primary: .zero)
    }

    init(
        primary: SIMD4<Float> = .zero,
        secondary: SIMD4<Float> = .zero,
        params0: SIMD4<Float> = .zero,
        params1: SIMD4<Float> = .zero,
        params2: SIMD4<Float> = .zero,
        flags: UInt32 = 0,
        mode: UInt32 = 0,
        seed: UInt32 = 0,
        time: Float = 0,
    ) {
        self.primary = primary
        self.secondary = secondary
        self.params0 = params0
        self.params1 = params1
        self.params2 = params2
        self.flags = flags
        self.mode = mode
        self.seed = seed
        self.time = time
    }
}

internal struct RippleWaveUniform: BitwiseCopyable, Sendable {
    static let empty = Self(originTime: .zero, ampFreqSpeedDecay: .zero)

    var originTime: SIMD4<Float>
    var ampFreqSpeedDecay: SIMD4<Float>
}

internal struct RippleUniforms: BitwiseCopyable, EmptyUniformInitializable, Sendable {
    var waves: [8 of RippleWaveUniform] = .init(repeating: .empty)
    var count: UInt32 = 0
    var time: Float = 0
    var peakOffset: Float = 0
    var reserved: Float = 0

    init() {}

    init(
        waves: [RippleWaveUniform],
        time: Float,
        peakOffset: Float,
    ) {
        self.waves = [8 of RippleWaveUniform] { index in
            index < waves.count ? waves[index] : .empty
        }
        self.count = UInt32(min(waves.count, 8))
        self.time = time
        self.peakOffset = peakOffset
    }
}

internal struct TransitionUniforms: BitwiseCopyable, EmptyUniformInitializable, Sendable {
    var color: SIMD4<Float> = .zero
    var params: SIMD4<Float> = .zero
    var progress: Float = 0
    var mode: UInt32 = 0
    var edge: UInt32 = 0
    var rtl: UInt32 = 0
}

extension rasm_clear_glass_uniforms: EmptyUniformInitializable {}
extension rasm_liquid_lens_uniforms: EmptyUniformInitializable {}

public struct EffectShader<Uniforms: BitwiseCopyable & Sendable>: Sendable {
    public let name: String
    public let usage: Shader.UsageType
    public let dithersColor: Bool

    public init(name: String, usage: Shader.UsageType, dithersColor: Bool = false) {
        self.name = name
        self.usage = usage
        self.dithersColor = dithersColor
    }

    public func shader(_ uniforms: Uniforms, in library: ShaderLibrary = EffectLibrary.shaderLibrary) -> Shader {
        let function = ShaderFunction(library: library, name: name)
        var built = Shader(function: function, arguments: [.boundingRect, .data(packBitwiseCopyable(uniforms))])
        built.dithersColor = dithersColor
        return built
    }
}

extension EffectShader: CatalogDescriptor where Uniforms: EmptyUniformInitializable {
    internal var entry: (name: String, usage: Shader.UsageType) {
        (name, usage)
    }

    internal func emptyDescriptor(in library: ShaderLibrary) -> (shader: Shader, usage: Shader.UsageType) {
        (shader(Uniforms(), in: library), usage)
    }
}

extension EffectShader where Uniforms == EffectUniforms {
    internal func scaledOffsetPass(
        scale: CGFloat,
        budget: EffectBudget,
        p1: CGFloat = 0,
        p2: CGFloat = 0,
        p3: CGFloat = 0,
        mode: UInt32 = 0,
        seed: UInt32 = 0,
        time: Double = 0,
    ) -> (shader: Shader, maxSampleOffset: CGSize) {
        let effective = Float(scale) * Float(budget.sampleScale)
        let uniforms = EffectUniforms(
            params0: SIMD4(effective, Float(p1), Float(p2), Float(p3)),
            mode: mode,
            seed: seed,
            time: Float(time),
        )
        return (shader(uniforms), CGSize(width: CGFloat(effective), height: CGFloat(effective)))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public enum ShaderCatalog: Sendable {
    // --- [BLUR_AND_OPTICS]

    internal static let gaussianBlur = EffectShader<EffectUniforms>(name: "gaussian_blur", usage: .layerEffect)
    internal static let dualKawaseBlur = EffectShader<EffectUniforms>(name: "dual_kawase_blur", usage: .layerEffect)
    internal static let variableMaskBlur = EffectShader<EffectUniforms>(name: "variable_mask_blur", usage: .layerEffect)
    internal static let backdropBlur = EffectShader<EffectUniforms>(name: "backdrop_blur", usage: .layerEffect)
    internal static let directionalRadialBlur = EffectShader<EffectUniforms>(name: "directional_radial_blur", usage: .layerEffect)
    internal static let spectralRainbowBlur = EffectShader<EffectUniforms>(name: "spectral_rainbow_blur", usage: .layerEffect)
    internal static let opticalBokehDoF = EffectShader<EffectUniforms>(name: "optical_bokeh_dof", usage: .layerEffect)
    internal static let velocityMotionBlur = EffectShader<EffectUniforms>(name: "velocity_motion_blur", usage: .layerEffect)
    internal static let anisotropicKuwahara = EffectShader<EffectUniforms>(name: "anisotropic_kuwahara", usage: .layerEffect)
    internal static let adaptiveSharpen = EffectShader<EffectUniforms>(name: "adaptive_sharpen", usage: .layerEffect)
    internal static let nonLocalMeansDenoise = EffectShader<EffectUniforms>(name: "non_local_means_denoise", usage: .layerEffect)
    internal static let diffractionPSF = EffectShader<EffectUniforms>(name: "diffraction_psf", usage: .layerEffect)
    internal static let chromaticFringe = EffectShader<EffectUniforms>(name: "chromatic_fringe", usage: .layerEffect)

    // --- [GLASS_AND_LIQUID]

    internal static let clearGlassSurface = EffectShader<rasm_clear_glass_uniforms>(name: "clear_glass_surface", usage: .layerEffect)
    internal static let liquidLensSurface = EffectShader<rasm_liquid_lens_uniforms>(name: "liquid_lens_surface", usage: .layerEffect)
    internal static let glassEnclosureBevel = EffectShader<EffectUniforms>(name: "glass_enclosure_bevel", usage: .layerEffect)
    internal static let glassReliefSurface = EffectShader<EffectUniforms>(name: "glass_relief_surface", usage: .layerEffect)
    internal static let organicLiquidGlass = EffectShader<EffectUniforms>(name: "organic_liquid_glass", usage: .layerEffect)
    internal static let orbitingRefractiveDrops = EffectShader<EffectUniforms>(name: "orbiting_refractive_drops", usage: .layerEffect)
    internal static let volumetricJellySDF = EffectShader<EffectUniforms>(name: "volumetric_jelly_sdf", usage: .layerEffect)
    internal static let waterCausticRefraction = EffectShader<EffectUniforms>(name: "water_caustic_refraction", usage: .layerEffect)

    // --- [LIGHT_AND_FINISH]

    internal static let iridescentFoil = EffectShader<EffectUniforms>(name: "iridescent_foil", usage: .colorEffect, dithersColor: true)
    internal static let microGlitter = EffectShader<EffectUniforms>(name: "micro_glitter", usage: .colorEffect)
    internal static let metallicCoat = EffectShader<EffectUniforms>(name: "metallic_coat", usage: .colorEffect, dithersColor: true)
    internal static let specularSweep = EffectShader<EffectUniforms>(name: "specular_sweep", usage: .colorEffect)
    internal static let physicalBloom = EffectShader<EffectUniforms>(name: "physical_bloom", usage: .layerEffect)
    internal static let proceduralLensFlare = EffectShader<EffectUniforms>(name: "procedural_lens_flare", usage: .layerEffect)
    internal static let volumetricGodRays = EffectShader<EffectUniforms>(name: "volumetric_god_rays", usage: .layerEffect)
    internal static let subjectRimLight = EffectShader<EffectUniforms>(name: "subject_rim_light", usage: .layerEffect)
    internal static let layerStylesSDF = EffectShader<EffectUniforms>(name: "layer_styles_sdf", usage: .layerEffect)
    internal static let backlitIconTile = EffectShader<EffectUniforms>(name: "backlit_icon_tile", usage: .layerEffect)
    internal static let ambientWashMesh = EffectShader<EffectUniforms>(name: "ambient_wash_mesh", usage: .colorEffect, dithersColor: true)
    internal static let radianceCascadesGI = EffectShader<EffectUniforms>(name: "radiance_cascades_gi", usage: .layerEffect)
    internal static let screenSpaceIndirectLighting = EffectShader<EffectUniforms>(name: "screen_space_indirect_lighting", usage: .layerEffect)

    // --- [DISTORTION_AND_WARP]

    internal static let multiWaveRipple = EffectShader<RippleUniforms>(name: "multi_wave_ripple", usage: .layerEffect)
    internal static let heatVibrationWarp = EffectShader<EffectUniforms>(name: "heat_vibration_warp", usage: .distortionEffect)
    internal static let parametricDisplacement = EffectShader<EffectUniforms>(name: "parametric_displacement", usage: .layerEffect)
    internal static let brownConradyLensWarp = EffectShader<EffectUniforms>(name: "brown_conrady_lens_warp", usage: .distortionEffect)
    internal static let projectionReproject = EffectShader<EffectUniforms>(name: "projection_reproject", usage: .distortionEffect)
    internal static let curvedEdgeScrollWarp = EffectShader<EffectUniforms>(name: "curved_edge_scroll_warp", usage: .distortionEffect)
    internal static let embossRelief = EffectShader<EffectUniforms>(name: "emboss_relief", usage: .layerEffect)
    internal static let pixelSortSpans = EffectShader<EffectUniforms>(name: "pixel_sort_spans", usage: .layerEffect)
    internal static let interactiveLiquify = EffectShader<EffectUniforms>(name: "interactive_liquify", usage: .distortionEffect)
    internal static let waveEquationWarp = EffectShader<EffectUniforms>(name: "wave_equation_warp", usage: .distortionEffect)
    internal static let meshDeformWarp = EffectShader<EffectUniforms>(name: "mesh_deform_warp", usage: .distortionEffect)

    // --- [COLOR_GRADE_AND_COMPOSITE]

    internal static let wideGamutColorSpace = EffectShader<EffectUniforms>(name: "wide_gamut_color_space", usage: .colorEffect, dithersColor: true)
    internal static let primaryCDLGrade = EffectShader<EffectUniforms>(name: "primary_cdl_grade", usage: .colorEffect, dithersColor: true)
    internal static let perceptualColorMixer = EffectShader<EffectUniforms>(name: "perceptual_color_mixer", usage: .colorEffect, dithersColor: true)
    internal static let parametricCurvesLUT = EffectShader<EffectUniforms>(name: "parametric_curves_lut", usage: .colorEffect, dithersColor: true)
    internal static let hdrToneMap = EffectShader<EffectUniforms>(name: "hdr_tone_map", usage: .colorEffect, dithersColor: true)
    internal static let localToneClarity = EffectShader<EffectUniforms>(name: "local_tone_clarity", usage: .layerEffect)
    internal static let w3cCompositeBlend = EffectShader<EffectUniforms>(name: "w3c_composite_blend", usage: .colorEffect)
    internal static let falseColorThermal = EffectShader<EffectUniforms>(name: "false_color_thermal", usage: .colorEffect)
    internal static let chromaKeyMatte = EffectShader<EffectUniforms>(name: "chroma_key_matte", usage: .colorEffect)
    internal static let lensVignette = EffectShader<EffectUniforms>(name: "lens_vignette", usage: .colorEffect, dithersColor: true)
    internal static let thresholdEdgeMatte = EffectShader<EffectUniforms>(name: "threshold_edge_matte", usage: .layerEffect)

    // --- [FILM_AND_QUANTIZE]

    internal static let photographicFilmGrain = EffectShader<EffectUniforms>(name: "photographic_film_grain", usage: .colorEffect)
    internal static let filmDamageFlicker = EffectShader<EffectUniforms>(name: "film_damage_flicker", usage: .layerEffect)
    internal static let crtRasterPhosphor = EffectShader<EffectUniforms>(name: "crt_raster_phosphor", usage: .layerEffect)
    internal static let analogVHSStatic = EffectShader<EffectUniforms>(name: "analog_vhs_static", usage: .layerEffect)
    internal static let digitalBlockGlitch = EffectShader<EffectUniforms>(name: "digital_block_glitch", usage: .layerEffect)
    internal static let jpegCodecDegrade = EffectShader<EffectUniforms>(name: "jpeg_codec_degrade", usage: .layerEffect)
    internal static let ditherQuantize = EffectShader<EffectUniforms>(name: "dither_quantize", usage: .colorEffect)
    internal static let halftoneScreen = EffectShader<EffectUniforms>(name: "halftone_screen", usage: .layerEffect)
    internal static let mosaicPixelate = EffectShader<EffectUniforms>(name: "mosaic_pixelate", usage: .layerEffect)
    internal static let asciiGlyphMosaic = EffectShader<EffectUniforms>(name: "ascii_glyph_mosaic", usage: .layerEffect)

    // --- [PROCEDURAL_FIELDS]

    internal static let themeBackdrop = EffectShader<EffectUniforms>(name: "theme_backdrop", usage: .colorEffect, dithersColor: true)
    internal static let warpStarfieldNebula = EffectShader<EffectUniforms>(name: "warp_starfield_nebula", usage: .colorEffect, dithersColor: true)
    internal static let volumetricDepthFog = EffectShader<EffectUniforms>(name: "volumetric_depth_fog", usage: .colorEffect, dithersColor: true)
    internal static let multiBasisNoiseField = EffectShader<EffectUniforms>(name: "multi_basis_noise_field", usage: .colorEffect, dithersColor: true)
    internal static let plasmaEnergyField = EffectShader<EffectUniforms>(name: "plasma_energy_field", usage: .colorEffect, dithersColor: true)
    internal static let proceduralLightningBolt = EffectShader<EffectUniforms>(name: "procedural_lightning_bolt", usage: .colorEffect)
    internal static let aaPatternGrid = EffectShader<EffectUniforms>(name: "aa_pattern_grid", usage: .colorEffect)
    internal static let sdfShapeComposer = EffectShader<EffectUniforms>(name: "sdf_shape_composer", usage: .colorEffect)
    internal static let jumpFloodOutline = EffectShader<EffectUniforms>(name: "jump_flood_outline", usage: .layerEffect)
    internal static let reactionDiffusionPattern = EffectShader<EffectUniforms>(name: "reaction_diffusion_pattern", usage: .colorEffect, dithersColor: true)
    internal static let fluidDustVeil = EffectShader<EffectUniforms>(name: "fluid_dust_veil", usage: .colorEffect)
    internal static let bokehParticleField = EffectShader<EffectUniforms>(name: "bokeh_particle_field", usage: .colorEffect)

    // --- [TRANSITIONS]

    internal static let transitionLiquidWipe = EffectShader<TransitionUniforms>(name: "transition_liquid_wipe", usage: .layerEffect)
    internal static let transitionGenieWarp = EffectShader<TransitionUniforms>(name: "transition_genie_warp", usage: .layerEffect)
    internal static let transitionCrosswarp = EffectShader<TransitionUniforms>(name: "transition_crosswarp", usage: .layerEffect)
    internal static let transitionSwirl = EffectShader<TransitionUniforms>(name: "transition_swirl", usage: .layerEffect)
    internal static let transitionPixellate = EffectShader<TransitionUniforms>(name: "transition_pixellate", usage: .layerEffect)
    internal static let transitionRadialSweep = EffectShader<TransitionUniforms>(name: "transition_radial_sweep", usage: .layerEffect)
    internal static let transitionWindDissolve = EffectShader<TransitionUniforms>(name: "transition_wind_dissolve", usage: .layerEffect)
    internal static let transitionGeometricGrid = EffectShader<TransitionUniforms>(name: "transition_geometric_grid", usage: .layerEffect)
    internal static let transitionFluidDust = EffectShader<TransitionUniforms>(name: "transition_fluid_dust", usage: .layerEffect)

    // --- [CATALOG]

    private static let catalogDescriptors: [any CatalogDescriptor] = [
        gaussianBlur,
        dualKawaseBlur,
        variableMaskBlur,
        backdropBlur,
        directionalRadialBlur,
        spectralRainbowBlur,
        opticalBokehDoF,
        velocityMotionBlur,
        anisotropicKuwahara,
        adaptiveSharpen,
        nonLocalMeansDenoise,
        diffractionPSF,
        chromaticFringe,
        clearGlassSurface,
        liquidLensSurface,
        glassEnclosureBevel,
        glassReliefSurface,
        organicLiquidGlass,
        orbitingRefractiveDrops,
        volumetricJellySDF,
        waterCausticRefraction,
        iridescentFoil,
        microGlitter,
        metallicCoat,
        specularSweep,
        physicalBloom,
        proceduralLensFlare,
        volumetricGodRays,
        subjectRimLight,
        layerStylesSDF,
        backlitIconTile,
        ambientWashMesh,
        radianceCascadesGI,
        screenSpaceIndirectLighting,
        multiWaveRipple,
        heatVibrationWarp,
        parametricDisplacement,
        brownConradyLensWarp,
        projectionReproject,
        curvedEdgeScrollWarp,
        embossRelief,
        pixelSortSpans,
        interactiveLiquify,
        waveEquationWarp,
        meshDeformWarp,
        wideGamutColorSpace,
        primaryCDLGrade,
        perceptualColorMixer,
        parametricCurvesLUT,
        hdrToneMap,
        localToneClarity,
        w3cCompositeBlend,
        falseColorThermal,
        chromaKeyMatte,
        lensVignette,
        thresholdEdgeMatte,
        photographicFilmGrain,
        filmDamageFlicker,
        crtRasterPhosphor,
        analogVHSStatic,
        digitalBlockGlitch,
        jpegCodecDegrade,
        ditherQuantize,
        halftoneScreen,
        mosaicPixelate,
        asciiGlyphMosaic,
        themeBackdrop,
        warpStarfieldNebula,
        volumetricDepthFog,
        multiBasisNoiseField,
        plasmaEnergyField,
        proceduralLightningBolt,
        aaPatternGrid,
        sdfShapeComposer,
        jumpFloodOutline,
        reactionDiffusionPattern,
        fluidDustVeil,
        bokehParticleField,
        transitionLiquidWipe,
        transitionGenieWarp,
        transitionCrosswarp,
        transitionSwirl,
        transitionPixellate,
        transitionRadialSweep,
        transitionWindDissolve,
        transitionGeometricGrid,
        transitionFluidDust,
    ]

    public static let allEntries: [(name: String, usage: Shader.UsageType)] = catalogDescriptors.map(\.entry)

    public static let computeEntries: [String] = [
        "surface_luma_reduce"
    ]

    public static func allDescriptors(in library: ShaderLibrary = EffectLibrary.shaderLibrary) -> [(shader: Shader, usage: Shader.UsageType)] {
        catalogDescriptors.map { descriptor in descriptor.emptyDescriptor(in: library) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func packBitwiseCopyable<Uniforms: BitwiseCopyable>(_ uniforms: Uniforms) -> Data {
    withUnsafeBytes(of: uniforms) { rawBuffer in
        unsafe Data(rawBuffer)
    }
}
