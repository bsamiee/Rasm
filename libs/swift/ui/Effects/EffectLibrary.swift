internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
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

    private enum ColorRole {
        case primary
        case secondary
    }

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

// --- [SERVICES] ------------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    public enum Pipeline: Hashable, Sendable {
        case compute(String, constants: FunctionConstants = [:])
        case render(vertex: String, fragment: String, blend: PipelineBlendMode = .disabled, vertexConstants: FunctionConstants = [:])
    }

    // --- [STATE]

    public static let bundle = Bundle.module
    internal static let shaderLibrary = ShaderLibrary.bundle(bundle)
    @TaskLocal internal static var prepared: PipelineLibrary?

    // --- [PIPELINES]

    public static func pipelineLibrary(on device: any MTLDevice) throws(RenderingError) -> PipelineLibrary {
        switch prepared {
        case let library? where library.device === device: library
        case .some: throw .init(.unmet(.sameDevice))
        case nil: try Renderer.shared(for: device).pipelineLibrary(bundle: bundle)
        }
    }

    internal static func stitchableDescriptors(image: Image) -> [(shader: Shader, usage: Shader.UsageType)] {
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let gainMap: FinishingGainMap =
            switch Result(catching: { () throws(RenderingError) in try FinishingGainMap(minimumLogGain: .zero, maximumLogGain: .one, headroom: 1...4) }) {
            case .success(let map): map
            case .failure(let error): preconditionFailure("Invalid prewarm gain map: \(error)")
            }
        let antialiasing = FinishingAntialiasing(encoding: .displayEncoded)
        let engraving = FinishingEngraving(spacing: 3, primaryAngle: .zero, crossAngle: .degrees(60), bend: 0.1, ink: .black, paper: .white)
        let region = SurfaceRegion(bounds.insetBy(dx: 10, dy: 10), radius: 6)
        let paired: [ImageTransition] = [
            .linearCrossfade(), .mapWipe(.noise()), .containerMorph(from: region.frame, to: bounds), .displaceCrossfade(), .crossZoom(), .whipPan(), .pageCurl(), .tileFlip(), .panelFold()
        ]
        let effects: [any InlineSurfaceEffect] =
            [
                BackgroundEffect.colorField(points: [.init(position: SIMD2(0.5, 0.5), color: .blue)], falloff: 4),
                BlurEffect.variableRadius(maxRadius: 8, field: CoverageField(.linear(start: .leading, end: .trailing))), BlurEffect.variableRadius(maxRadius: 8, field: CoverageField(.image(image))),
                FinishingEffect.gainMap(image, gainMap, displayHeadroom: 2), FinishingEffect.lightLeak(.init(color: .yellow)), FinishingEffect.deband(.init()),
                FinishingEffect.edgeAntialias(antialiasing), FinishingEffect.edgeAntialias(antialiasing, protection: image), FinishingEffect.lineEngraving(engraving),
                FinishingEffect.lineEngraving(engraving, relief: .height(image)), FlutedGlassEffect(pitch: 12, depth: 4), MaterialEffect(pattern: .lit()),
                MaterialEffect(pattern: .lit()).masked(by: CoverageField(.image(image))), InterfaceEffect.controlMerge([.init(region)]), InterfaceEffect.mergedContent([region]),
                SurfaceFinishEffect.pointGlare(radius: 24), SurfaceFinishEffect.foil().masked(by: CoverageField(.image(image))), InterfaceEffect.pointerLight(.init(at: CGPoint(x: 80, y: 60))),
                InterfaceEffect.contrastVeil(text: .white), InterfaceEffect.contrastVeil(text: .white, luminance: image), InterfaceEffect.spotlight([region]),
                InterfaceEffect.spotlight([region], source: .layer), InterfaceEffect.selectionAnts(distance: image, range: 16), InterfaceEffect.voiceOrb(.init()),
                InterfaceEffect.pixelLoupe(center: CGPoint(x: 80, y: 60), zoom: 2), InterfaceEffect.liquidLevel(value: 0.5), InterfaceEffect.holdFill(progress: 0.5, press: CGPoint(x: 80, y: 60)),
                InterfaceEffect.scanReveal(progress: 0.5, analysis: image), IsolineBands(interval: 0.1, indexEvery: 5, lineWidth: 1, bandFill: 0.5, low: .blue, high: .red, ink: .black),
                GlyphRevealEffect(glyphs: [.init(span: 0..<12, index: 0)], elapsed: 0.15, stagger: 0.04, duration: 0.25), RadialGaugeEffect(value: 0.4, range: 0...1, width: 6, ramp: [.white]),
                ImageComparisonEffect(candidate: image, mode: .perceptual(tolerance: 0.02, gain: 1, alignmentRadius: 3), ramp: [.blue, .red])
            ] + paired.flatMap { transition in [transition.frame(at: 0.5), transition.frame(at: 0.5, to: image)] }
        return EffectShaderID.allCases.map { ($0.zeroed, $0.traits.usage) } + [(GlyphRevealEffect.groupShader(phase: 0.5, radius: 2, grain: 0, vertical: false), .layerEffect)]
            + effects.map { effect in
                let native = effect.inlinePass(in: bounds.size, context: .idle, budget: .full).configuration
                return (native.shader, native.usage)
            }
    }

    public static func prewarm() async -> [RenderingError] {
        await withTaskGroup(of: RenderingError?.self) { group in
            stitchableDescriptors(image: Image(systemName: "square.fill")).forEach { shader, usage in
                group.addTask {
                    let compiled = await Result { () async throws(RenderingError) in
                        try await RenderingError.bridging(as: { error in .pipelineCompilationFailed(shader.function.name, error) }) { try await shader.compile(as: usage) }
                    }
                    return switch compiled {
                    case .failure(let error): error
                    case .success: nil
                    }
                }
            }
            return await group.compactMap(\.self).reduce(into: []) { failures, failure in failures.append(failure) }
        }
    }

    @concurrent internal static func prepare(_ pipelines: Set<Pipeline>, device: any MTLDevice, format: MTLPixelFormat) async throws(RenderingError) -> (renderer: Renderer, library: PipelineLibrary?)
    {
        let renderer = try Renderer.shared(for: device)
        switch pipelines.first {
        case nil: return (renderer, nil)
        case .some:
            let library = try renderer.pipelineLibrary(bundle: bundle)
            let failure = await withTaskGroup(of: RenderingError?.self) { group in
                pipelines.forEach { pipeline in
                    _ = group.addTaskUnlessCancelled {
                        do throws(RenderingError) {
                            switch pipeline {
                            case .compute(let function, let constants):
                                _ = try await library.computePipeline(functionName: function, constantValues: constants, reflection: PipelineLibrary.bindingReflection)
                            case .render(let vertex, let fragment, let blend, let constants):
                                _ = try await library.renderPipeline(
                                    vertexFunction: vertex, fragmentFunction: fragment, colorPixelFormats: [format], blendModes: [blend], vertexConstants: constants,
                                    reflection: PipelineLibrary.bindingReflection)
                            }
                            return nil
                        } catch { return error }
                    }
                }
                return await group.compactMap(\.self).first { _ in true }
            }
            switch failure {
            case let failure?: throw failure
            case nil: return (renderer, library)
            }
        }
    }

    internal static func computePipeline(_ kernel: String, device: any MTLDevice, constants: FunctionConstants = [:]) throws(RenderingError) -> any MTLComputePipelineState {
        try pipelineLibrary(on: device).directComputePipeline(functionName: kernel, constants: constants, reflection: PipelineLibrary.bindingReflection, prepared: prepared != nil)
    }

    internal static func additivePipeline(
        vertex: String, fragment: String, pixelFormat: MTLPixelFormat, device: any MTLDevice, constants: FunctionConstants = [:]
    ) throws(RenderingError) -> any MTLRenderPipelineState {
        try pipelineLibrary(on: device).directRenderPipeline(
            vertex: vertex, fragment: fragment, format: pixelFormat, blend: .additive, vertexConstants: constants, reflection: PipelineLibrary.bindingReflection, prepared: prepared != nil)
    }

    // --- [ENCODING]

    internal static func pass(_ function: String, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument] = [], constants: FunctionConstants = [:], grid: Pass.Grid? = nil) -> Pass {
        let textureBindings = textures.enumerated().map { index, texture in (Pass.Binding.texture(index), texture.map(Pass.Argument.texture) ?? .optionalTexture(nil)) }
        let bufferBindings = buffers.enumerated().map { index, argument in (Pass.Binding.buffer(index), argument) }
        return Pass(function, bindings: Dictionary(uniqueKeysWithValues: textureBindings + bufferBindings), library: .bundle(bundle), constants: constants, grid: grid)
    }

    internal static func seed(_ function: String, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument] = [], arguments: any MTLBuffer, record: Int = 0) -> Pass {
        pass(function, textures: textures, buffers: buffers, grid: .indirect(arguments: arguments, offset: record * MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride))
    }

    internal static func jumpFlood(_ source: any MTLTexture, session: ComputeEffectSession, label: String) throws(RenderingError) -> (seedTarget: any MTLTexture, passes: [Pass], field: any MTLTexture)
    {
        let (width, height) = (source.width, source.height)
        let exponent = Int.bitWidth - (max(width, height) - 1).leadingZeroBitCount
        let count = exponent == 0 ? 0 : exponent + 1
        let labels = try (0..<min(count + 1, 2)).map { index throws(RenderingError) in try session.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "\(label).\(index)") }
        let passes = (0..<count).map { index in
            let step = Int32(1) << max(0, exponent - index - 1)
            return pass("field_jump_flood", textures: [labels[(index + 1) % 2], labels[index % 2]], buffers: [.value(step)])
        }
        return (labels[0], passes, labels[passes.count % 2])
    }

    internal static func encode(
        _ passes: [Pass], into graph: inout PassGraph, label: String? = nil, retiring seeds: (any MTLBuffer)? = nil, preserving copies: [(from: any MTLTexture, to: any MTLTexture)] = []
    ) throws(RenderingError) {
        let owner = try pipelineLibrary(on: graph.commandQueue.device)
        let trailingCopies = copies.map { Pass.copy(from: $0.from, to: $0.to) }
        let retirements = seeds.map { arguments in
            stride(from: 0, to: arguments.length, by: MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride).map { offset in
                Pass.fill(arguments, range: offset..<(offset + 3 * MemoryLayout<UInt32>.stride), value: 0)
            }
        }
        try graph.encode(passes + trailingCopies + (retirements ?? []), using: owner, preparedOnly: prepared != nil, label: label)
    }
}
