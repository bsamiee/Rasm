internal import Foundation
internal import ShaderLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum UniformLayout: Sendable {
    case effect
    case ripple
    case transition
    case clearGlass
    case liquidLens
}

internal enum EffectShaderID: String, CaseIterable, Sendable {
    case gaussianBlur = "gaussian_blur"
    case dualKawaseBlur = "dual_kawase_blur"
    case variableMaskBlur = "variable_mask_blur"
    case backdropBlur = "backdrop_blur"
    case directionalRadialBlur = "directional_radial_blur"
    case spectralRainbowBlur = "spectral_rainbow_blur"
    case opticalBokehDoF = "optical_bokeh_dof"
    case velocityMotionBlur = "velocity_motion_blur"
    case anisotropicKuwahara = "anisotropic_kuwahara"
    case adaptiveSharpen = "adaptive_sharpen"
    case nonLocalMeansDenoise = "non_local_means_denoise"
    case diffractionPSF = "diffraction_psf"
    case chromaticFringe = "chromatic_fringe"
    case clearGlassSurface = "clear_glass_surface"
    case liquidLensSurface = "liquid_lens_surface"
    case glassEnclosureBevel = "glass_enclosure_bevel"
    case glassReliefSurface = "glass_relief_surface"
    case organicLiquidGlass = "organic_liquid_glass"
    case orbitingRefractiveDrops = "orbiting_refractive_drops"
    case volumetricJellySDF = "volumetric_jelly_sdf"
    case waterCausticRefraction = "water_caustic_refraction"
    case iridescentFoil = "iridescent_foil"
    case microGlitter = "micro_glitter"
    case metallicCoat = "metallic_coat"
    case specularSweep = "specular_sweep"
    case physicalBloom = "physical_bloom"
    case proceduralLensFlare = "procedural_lens_flare"
    case volumetricGodRays = "volumetric_god_rays"
    case subjectRimLight = "subject_rim_light"
    case layerStylesSDF = "layer_styles_sdf"
    case backlitIconTile = "backlit_icon_tile"
    case ambientWashMesh = "ambient_wash_mesh"
    case radianceCascadesGI = "radiance_cascades_gi"
    case screenSpaceIndirectLighting = "screen_space_indirect_lighting"
    case multiWaveRipple = "multi_wave_ripple"
    case heatVibrationWarp = "heat_vibration_warp"
    case parametricDisplacement = "parametric_displacement"
    case brownConradyLensWarp = "brown_conrady_lens_warp"
    case projectionReproject = "projection_reproject"
    case curvedEdgeScrollWarp = "curved_edge_scroll_warp"
    case embossRelief = "emboss_relief"
    case pixelSortSpans = "pixel_sort_spans"
    case interactiveLiquify = "interactive_liquify"
    case waveEquationWarp = "wave_equation_warp"
    case meshDeformWarp = "mesh_deform_warp"
    case wideGamutColorSpace = "wide_gamut_color_space"
    case primaryCDLGrade = "primary_cdl_grade"
    case perceptualColorMixer = "perceptual_color_mixer"
    case parametricCurvesLUT = "parametric_curves_lut"
    case hdrToneMap = "hdr_tone_map"
    case localToneClarity = "local_tone_clarity"
    case w3cCompositeBlend = "w3c_composite_blend"
    case falseColorThermal = "false_color_thermal"
    case chromaKeyMatte = "chroma_key_matte"
    case lensVignette = "lens_vignette"
    case thresholdEdgeMatte = "threshold_edge_matte"
    case photographicFilmGrain = "photographic_film_grain"
    case filmDamageFlicker = "film_damage_flicker"
    case crtRasterPhosphor = "crt_raster_phosphor"
    case analogVHSStatic = "analog_vhs_static"
    case digitalBlockGlitch = "digital_block_glitch"
    case jpegCodecDegrade = "jpeg_codec_degrade"
    case ditherQuantize = "dither_quantize"
    case halftoneScreen = "halftone_screen"
    case mosaicPixelate = "mosaic_pixelate"
    case asciiGlyphMosaic = "ascii_glyph_mosaic"
    case themeBackdrop = "theme_backdrop"
    case warpStarfieldNebula = "warp_starfield_nebula"
    case volumetricDepthFog = "volumetric_depth_fog"
    case multiBasisNoiseField = "multi_basis_noise_field"
    case plasmaEnergyField = "plasma_energy_field"
    case proceduralLightningBolt = "procedural_lightning_bolt"
    case aaPatternGrid = "aa_pattern_grid"
    case sdfShapeComposer = "sdf_shape_composer"
    case jumpFloodOutline = "jump_flood_outline"
    case reactionDiffusionPattern = "reaction_diffusion_pattern"
    case fluidDustVeil = "fluid_dust_veil"
    case bokehParticleField = "bokeh_particle_field"
    case transitionLiquidWipe = "transition_liquid_wipe"
    case transitionGenieWarp = "transition_genie_warp"
    case transitionCrosswarp = "transition_crosswarp"
    case transitionSwirl = "transition_swirl"
    case transitionPixellate = "transition_pixellate"
    case transitionRadialSweep = "transition_radial_sweep"
    case transitionWindDissolve = "transition_wind_dissolve"
    case transitionGeometricGrid = "transition_geometric_grid"
    case transitionFluidDust = "transition_fluid_dust"

    // --- [TRAITS]

    internal var traits: (usage: Shader.UsageType, layout: UniformLayout, dithersColor: Bool) {
        switch self {
            case .iridescentFoil, .metallicCoat, .proceduralLensFlare, .backlitIconTile, .ambientWashMesh,
                .wideGamutColorSpace, .primaryCDLGrade, .perceptualColorMixer, .parametricCurvesLUT,
                .hdrToneMap, .lensVignette, .themeBackdrop, .warpStarfieldNebula, .volumetricDepthFog,
                .multiBasisNoiseField, .plasmaEnergyField, .reactionDiffusionPattern:
                (.colorEffect, .effect, true)
            case .microGlitter, .specularSweep, .w3cCompositeBlend, .falseColorThermal,
                .chromaKeyMatte, .thresholdEdgeMatte, .photographicFilmGrain, .ditherQuantize,
                .proceduralLightningBolt, .aaPatternGrid, .sdfShapeComposer, .fluidDustVeil,
                .bokehParticleField:
                (.colorEffect, .effect, false)
            case .heatVibrationWarp, .brownConradyLensWarp, .projectionReproject,
                .curvedEdgeScrollWarp, .interactiveLiquify, .waveEquationWarp, .meshDeformWarp:
                (.distortionEffect, .effect, false)
            case .clearGlassSurface:
                (.layerEffect, .clearGlass, false)
            case .liquidLensSurface:
                (.layerEffect, .liquidLens, false)
            case .multiWaveRipple:
                (.layerEffect, .ripple, false)
            case .transitionRadialSweep, .transitionGeometricGrid:
                (.colorEffect, .transition, false)
            case .transitionLiquidWipe, .transitionGenieWarp, .transitionCrosswarp, .transitionSwirl,
                .transitionPixellate, .transitionWindDissolve, .transitionFluidDust:
                (.layerEffect, .transition, false)
            case .gaussianBlur, .dualKawaseBlur, .variableMaskBlur, .backdropBlur,
                .directionalRadialBlur, .spectralRainbowBlur, .opticalBokehDoF, .velocityMotionBlur,
                .anisotropicKuwahara, .adaptiveSharpen, .nonLocalMeansDenoise, .diffractionPSF,
                .chromaticFringe, .glassEnclosureBevel, .glassReliefSurface, .organicLiquidGlass,
                .orbitingRefractiveDrops, .volumetricJellySDF, .waterCausticRefraction,
                .physicalBloom, .volumetricGodRays, .subjectRimLight,
                .layerStylesSDF, .radianceCascadesGI, .screenSpaceIndirectLighting,
                .parametricDisplacement, .embossRelief, .pixelSortSpans, .localToneClarity,
                .filmDamageFlicker, .crtRasterPhosphor, .analogVHSStatic,
                .digitalBlockGlitch, .jpegCodecDegrade, .halftoneScreen, .mosaicPixelate,
                .asciiGlyphMosaic, .jumpFloodOutline:
                (.layerEffect, .effect, false)
        }
    }

    internal func shader<Uniforms: BitwiseCopyable>(_ uniforms: Uniforms, in library: ShaderLibrary = EffectLibrary.shaderLibrary) -> Shader {
        let function = ShaderFunction(library: library, name: rawValue)
        var built = Shader(function: function, arguments: [.boundingRect, .data(packBitwiseCopyable(uniforms))])
        built.dithersColor = traits.dithersColor
        return built
    }

    internal func scaledPass(
        scale: CGFloat,
        budget: EffectBudget,
        p1: CGFloat = 0,
        p2: CGFloat = 0,
        p3: CGFloat = 0,
        mode: UInt32 = 0,
        seed: UInt32 = 0,
        time: Double = 0,
    ) -> InlinePass {
        let effective = Float(scale) * Float(budget.sampleScale)
        let uniforms = rasm_effect_uniforms.make(
            params0: SIMD4(effective, Float(p1), Float(p2), Float(p3)),
            mode: mode,
            seed: seed,
            time: Float(time),
        )
        let pad = CGSize(width: abs(CGFloat(effective)), height: abs(CGFloat(effective)))
        return inlinePass(shader(uniforms), maxSampleOffset: pad)
    }

    internal func inlinePass(_ built: Shader, maxSampleOffset: CGSize = .zero) -> InlinePass {
        switch traits.usage {
            case .colorEffect: .color(built)
            case .distortionEffect: .distortion(built, maxSampleOffset: maxSampleOffset)
            case .layerEffect, _: .layer(built, maxSampleOffset: maxSampleOffset)
        }
    }

    internal func emptyDescriptor(in library: ShaderLibrary) -> (shader: Shader, usage: Shader.UsageType) {
        let built: Shader =
            switch traits.layout {
                case .effect: shader(rasm_effect_uniforms(), in: library)
                case .ripple: shader(rasm_ripple_uniforms(), in: library)
                case .transition: shader(rasm_transition_uniforms(), in: library)
                case .clearGlass: shader(rasm_clear_glass_uniforms(), in: library)
                case .liquidLens: shader(rasm_liquid_lens_uniforms(), in: library)
            }
        return (built, traits.usage)
    }
}

// --- [MODELS] --------------------------------------------------------------------------

extension rasm_effect_uniforms {
    internal static func make(
        primary: SIMD4<Float> = .zero,
        secondary: SIMD4<Float> = .zero,
        params0: SIMD4<Float> = .zero,
        params1: SIMD4<Float> = .zero,
        params2: SIMD4<Float> = .zero,
        flags: UInt32 = 0,
        mode: UInt32 = 0,
        seed: UInt32 = 0,
        time: Float = 0,
    ) -> Self {
        Self(primary: primary, secondary: secondary, params0: params0, params1: params1, params2: params2, flags: flags, mode: mode, seed: seed, time: time)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public enum ShaderCatalog: Sendable {
    public static let allEntries: [(name: String, usage: Shader.UsageType)] =
        EffectShaderID.allCases.map { id in (id.rawValue, id.traits.usage) }

    public static func allDescriptors(in library: ShaderLibrary = EffectLibrary.shaderLibrary) -> [(shader: Shader, usage: Shader.UsageType)] {
        EffectShaderID.allCases.map { id in id.emptyDescriptor(in: library) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func packBitwiseCopyable<Uniforms: BitwiseCopyable>(_ uniforms: Uniforms) -> Data {
    withUnsafeBytes(of: uniforms) { rawBuffer in
        unsafe Data(rawBuffer)
    }
}
