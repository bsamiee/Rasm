internal import Foundation
internal import ShaderLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal var traits: (usage: Shader.UsageType, uniformBytes: Int, dithersColor: Bool) {
        let effect = MemoryLayout<EffectUniforms>.size
        return switch self {
        case .iridescentFoil, .metallicCoat, .proceduralLensFlare, .backlitIconTile, .ambientWashMesh, .wideGamutColorSpace, .primaryCDLGrade, .perceptualColorMixer, .parametricCurvesLUT, .hdrToneMap,
            .lensVignette, .themeBackdrop, .warpStarfieldNebula, .volumetricDepthFog, .multiBasisNoiseField, .plasmaEnergyField, .reactionDiffusionPattern:
            (.colorEffect, effect, true)
        case .microGlitter, .specularSweep, .w3cCompositeBlend, .falseColorThermal, .chromaKeyMatte, .thresholdEdgeMatte, .photographicFilmGrain, .ditherQuantize, .proceduralLightningBolt,
            .aaPatternGrid, .sdfShapeComposer, .fluidDustVeil, .bokehParticleField:
            (.colorEffect, effect, false)
        case .heatVibrationWarp, .brownConradyLensWarp, .projectionReproject, .curvedEdgeScrollWarp, .interactiveLiquify, .waveEquationWarp, .meshDeformWarp: (.distortionEffect, effect, false)
        case .clearGlassSurface: (.layerEffect, MemoryLayout<ClearGlassUniforms>.size, false)
        case .liquidLensSurface: (.layerEffect, MemoryLayout<LiquidLensUniforms>.size, false)
        case .layerStylesSDF: (.layerEffect, MemoryLayout<LayerEffectUniforms>.size, false)
        case .multiWaveRipple: (.layerEffect, MemoryLayout<RippleUniforms>.size, false)
        case .transitionRadialSweep, .transitionGeometricGrid: (.colorEffect, MemoryLayout<TransitionUniforms>.size, false)
        case .transitionLiquidWipe, .transitionGenieWarp, .transitionCrosswarp, .transitionSwirl, .transitionPixellate, .transitionWindDissolve, .transitionFluidDust:
            (.layerEffect, MemoryLayout<TransitionUniforms>.size, false)
        case .gaussianBlur, .dualKawaseBlur, .variableMaskBlur, .backdropBlur, .directionalRadialBlur, .spectralRainbowBlur, .opticalBokehDoF, .velocityMotionBlur, .anisotropicKuwahara,
            .adaptiveSharpen, .nonLocalMeansDenoise, .diffractionPSF, .chromaticFringe, .glassEnclosureBevel, .glassReliefSurface, .organicLiquidGlass, .orbitingRefractiveDrops, .volumetricJellySDF,
            .waterCausticRefraction, .physicalBloom, .volumetricGodRays, .subjectRimLight, .radianceCascadesGI, .screenSpaceIndirectLighting, .parametricDisplacement, .embossRelief, .pixelSortSpans,
            .localToneClarity, .filmDamageFlicker, .crtRasterPhosphor, .analogVHSStatic, .digitalBlockGlitch, .jpegCodecDegrade, .halftoneScreen, .mosaicPixelate, .asciiGlyphMosaic, .jumpFloodOutline:
            (.layerEffect, effect, false)
        }
    }

    private enum ColorRole { case primary, secondary }

    private var colorRoles: [ColorRole] {
        switch self {
        case .backdropBlur, .perceptualColorMixer, .w3cCompositeBlend, .chromaKeyMatte, .glassReliefSurface, .orbitingRefractiveDrops, .waterCausticRefraction, .iridescentFoil, .microGlitter,
            .specularSweep, .physicalBloom, .volumetricGodRays, .subjectRimLight, .volumetricDepthFog, .fluidDustVeil, .aaPatternGrid, .jumpFloodOutline:
            [.primary]
        case .thresholdEdgeMatte, .asciiGlyphMosaic, .glassEnclosureBevel, .organicLiquidGlass, .volumetricJellySDF, .metallicCoat, .proceduralLensFlare, .backlitIconTile, .ambientWashMesh,
            .themeBackdrop, .warpStarfieldNebula, .multiBasisNoiseField, .reactionDiffusionPattern, .plasmaEnergyField, .proceduralLightningBolt, .bokehParticleField, .sdfShapeComposer:
            [.primary, .secondary]
        case .halftoneScreen: [.secondary]
        case .clearGlassSurface, .liquidLensSurface: [.primary, .secondary]
        default: []
        }
    }

    // --- [PASSES]

    internal var zeroed: Shader {
        switch self {
        case .layerStylesSDF: shader(LayerEffectUniforms())
        case .clearGlassSurface: shader(ClearGlassUniforms(), material: .bk7)
        case .liquidLensSurface: shader(LiquidLensUniforms(), material: .bk7)
        default: built(from: Data(count: traits.uniformBytes), colors: colorRoles.map { _ in .clear })
        }
    }

    internal func shader(_ uniforms: some BitwiseCopyable) -> Shader { withUnsafeBytes(of: uniforms) { bytes in built(from: unsafe Data(bytes)) } }

    internal func shader(_ uniforms: EffectUniforms) -> Shader { shader(uniforms, primary: uniforms.primary, secondary: uniforms.secondary) }

    internal func shader(_ uniforms: ClearGlassUniforms, material: GlassEffect.Material) -> Shader {
        shader(uniforms, primary: uniforms.tintColor, secondary: uniforms.rimColor, arguments: [.float(Float(material.rawValue))])
    }

    internal func shader(_ uniforms: LiquidLensUniforms, material: GlassEffect.Material) -> Shader {
        shader(uniforms, primary: uniforms.tintColor, secondary: uniforms.rimColor, arguments: [.float(Float(material.rawValue))])
    }

    internal func shader(_ uniforms: LayerEffectUniforms) -> Shader {
        let colors = [
            uniforms.dropShadowColor, uniforms.innerShadowColor, uniforms.outerGlowColor, uniforms.innerGlowColor, uniforms.strokeColor, uniforms.bevelHighlightColor, uniforms.bevelShadowColor
        ].map(EffectContext.color(inLinearDisplayP3:))
        return withUnsafeBytes(of: uniforms) { bytes in built(from: unsafe Data(bytes), colors: colors) }
    }

    private func shader(_ uniforms: some BitwiseCopyable, primary: SIMD4<Float>, secondary: SIMD4<Float>, arguments: [Shader.Argument] = []) -> Shader {
        let colors = colorRoles.map { role in EffectContext.color(inLinearDisplayP3: role == .primary ? primary : secondary) }
        return withUnsafeBytes(of: uniforms) { bytes in built(from: unsafe Data(bytes), colors: colors, arguments: arguments) }
    }

    internal func pass<Uniforms: BitwiseCopyable>(uniforms: Uniforms, reach: (Uniforms) -> SIMD2<Double> = { _ in .zero }) -> InlinePass { pass(shader(uniforms), reach: reach(uniforms)) }

    internal func pass(_ built: Shader, reach offset: SIMD2<Double> = .zero) -> InlinePass {
        let maxSampleOffset = CGSize(width: abs(offset.x), height: abs(offset.y))
        return switch (traits.usage, offset.x.isFinite && offset.y.isFinite) {
        case (_, false): .disabled
        case (.colorEffect, true): .color(built)
        case (.distortionEffect, true): .distortion(built, maxSampleOffset: maxSampleOffset)
        case (_, true): .layer(built, maxSampleOffset: maxSampleOffset)
        }
    }

    internal func pass(
        _ params0: SIMD4<Double> = .zero, _ params1: SIMD4<Double> = .zero, _ params2: SIMD4<Double> = .zero, primary: SIMD4<Float> = .zero, secondary: SIMD4<Float> = .zero, flags: UInt32 = 0,
        mode: UInt32 = 0, seed: UInt32 = 0, time: Double = 0, reach: (SIMD4<Double>) -> SIMD2<Double> = { _ in .zero }
    ) -> InlinePass {
        let uniforms = EffectUniforms(
            primary: primary, secondary: secondary, params0: SIMD4(params0), params1: SIMD4(params1), params2: SIMD4(params2), flags: flags, mode: mode, seed: seed, time: Float(time))
        return pass(shader(uniforms), reach: reach(SIMD4(uniforms.params0)))
    }

    private func built(from uniforms: Data, colors: [Color] = [], arguments: [Shader.Argument] = []) -> Shader {
        let colorProbes: [Shader.Argument] =
            switch self {
            case .gaussianBlur, .dualKawaseBlur, .variableMaskBlur, .backdropBlur, .directionalRadialBlur, .spectralRainbowBlur: VisualShaderParameters.destinationColorArguments
            default: []
            }
        var shader = Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: rawValue), arguments: [.boundingRect, .data(uniforms)] + colors.map(Shader.Argument.color) + colorProbes + arguments)
        shader.dithersColor = traits.dithersColor
        return shader
    }
}

// --- [MODELS] --------------------------------------------------------------------------

extension EffectUniforms {
    internal static func make(
        primary: SIMD4<Float> = .zero, secondary: SIMD4<Float> = .zero, params0: SIMD4<Float> = .zero, params1: SIMD4<Float> = .zero, params2: SIMD4<Float> = .zero, flags: UInt32 = 0,
        mode: UInt32 = 0, seed: UInt32 = 0, time: Float = 0
    ) -> Self { Self(primary: primary, secondary: secondary, params0: params0, params1: params1, params2: params2, flags: flags, mode: mode, seed: seed, time: time) }
}
