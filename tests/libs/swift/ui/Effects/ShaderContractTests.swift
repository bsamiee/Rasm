import CoreGraphics
import EffectsLayout
import Foundation
@unsafe @preconcurrency import Metal
import Rendering
import SwiftUI
import TestSupport
import Testing
import TestingSupport

@testable import Effects

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Effects Shader & ABI Contracts", .metal4) struct ShaderContractTests {
    @Test("The effect bundle includes and validates every SwiftUI stitchable shader") func validateAllSwiftUIShaders() async throws {
        let harness = try MetalOracleHarness()
        let library = try harness.device.makeDefaultLibrary(bundle: EffectLibrary.bundle)
        let exportedNames = Set(library.functionNames)

        let image = Image(decorative: try OffscreenCanvas.makeSolidImage(.init(width: 4, height: 4, gamut: .sRGB), red: 0.2, green: 0.4, blue: 0.6), scale: 1)
        let descriptors = EffectLibrary.stitchableDescriptors(image: image)
        let expectedNames = Set(descriptors.map(\.shader.function.name))
        let missingNames = expectedNames.subtracting(exportedNames)
        let namesMatch = missingNames.isEmpty
        let countMatches = descriptors.count == expectedNames.count
        #expect(namesMatch, "Missing stitchable exports: \(missingNames)")
        try #require(countMatches)

        let radialIsColor = descriptors.first { descriptor in descriptor.shader.function.name == "transition_radial_sweep" }?.usage == .colorEffect
        let gridIsColor = descriptors.first { descriptor in descriptor.shader.function.name == "transition_geometric_grid" }?.usage == .colorEffect
        let dissolveIsLayer = descriptors.first { descriptor in descriptor.shader.function.name == "transition_wind_dissolve" }?.usage == .layerEffect
        #expect(radialIsColor)
        #expect(gridIsColor)
        #expect(dissolveIsLayer)

        func verify(_ remaining: ArraySlice<(shader: Shader, usage: Shader.UsageType)>) async {
            switch remaining.first {
            case let descriptor?:
                do { try await harness.verifySwiftUIShader(descriptor.shader, usage: descriptor.usage) } catch {
                    Issue.record("Shader.compile failed for \(descriptor.shader.function.name): \(error)")
                }
                await verify(remaining.dropFirst())
            case nil: ()
            }
        }
        await verify(descriptors[...])
    }

    @Test("surface_luma_reduce reflection matches the shared result layout") func verifyLumaSensorReflection() async throws {
        let harness = try MetalOracleHarness()
        let library = try PipelineLibrary.loadEffectsLibrary(device: harness.device, bundle: EffectLibrary.bundle)
        let resultBinding = try await BufferBindingContract(in: harness.reflectComputeBindings(in: library, functionName: "surface_luma_reduce"), index: 0)
        try MetalOracleHarness.verifyStructLayout(
            LumaReduceResult.self, against: resultBinding,
            expectedOffsets: ["sum_luma": try #require(MemoryLayout<LumaReduceResult>.offset(of: \.sumLuma)), "sum_weight": try #require(MemoryLayout<LumaReduceResult>.offset(of: \.sumWeight))])
    }

    @Test("EffectsLayout uniform layouts match Metal4Effects compute reflection") func verifyShaderLayoutComputeContracts() async throws {
        let harness = try MetalOracleHarness()
        let metal4Library = try PipelineLibrary.loadEffectsLibrary(device: harness.device, bundle: EffectLibrary.bundle)

        let clearGlassUniforms = try await BufferBindingContract(in: harness.reflectComputeBindings(in: metal4Library, functionName: "clear_glass_effect"), index: 0)
        try MetalOracleHarness.verifyStructLayout(
            ClearGlassUniforms.self, against: clearGlassUniforms,
            expectedOffsets: [
                "bounds": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.bounds)), "corner_radii": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.cornerRadii)),
                "tint_color": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.tintColor)), "rim_color": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.rimColor)),
                "feather": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.feather)), "bend": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.bend)),
                "dispersion": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.dispersion)), "frost": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.frost)),
                "rim_width": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.rimWidth)), "refractive_index": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.refractiveIndex)),
                "flags": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.flags)), "specular_strength": try #require(MemoryLayout<ClearGlassUniforms>.offset(of: \.specularStrength))
            ])

        let liquidLensUniforms = try await BufferBindingContract(in: harness.reflectComputeBindings(in: metal4Library, functionName: "liquid_lens_effect"), index: 0)
        try MetalOracleHarness.verifyStructLayout(
            LiquidLensUniforms.self, against: liquidLensUniforms,
            expectedOffsets: [
                "bounds": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.bounds)), "tint_color": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.tintColor)),
                "rim_color": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.rimColor)), "center": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.center)),
                "extent": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.extent)), "corner_radius": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.cornerRadius)),
                "thickness": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.thickness)), "refractive_index": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.refractiveIndex)),
                "dispersion": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.dispersion)), "fresnel_strength": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.fresnelStrength)),
                "band_angle": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.bandAngle)), "band_width": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.bandWidth)),
                "flags": try #require(MemoryLayout<LiquidLensUniforms>.offset(of: \.flags))
            ])

        let blurUniforms = try await BufferBindingContract(in: harness.reflectComputeBindings(in: metal4Library, functionName: "blur_karis_downsample"), index: 0)
        try MetalOracleHarness.verifyStructLayout(
            BlurUniforms.self, against: blurUniforms,
            expectedOffsets: [
                "direction": try #require(MemoryLayout<BlurUniforms>.offset(of: \.direction)), "radius": try #require(MemoryLayout<BlurUniforms>.offset(of: \.radius)),
                "sigma": try #require(MemoryLayout<BlurUniforms>.offset(of: \.sigma)), "tap_count": try #require(MemoryLayout<BlurUniforms>.offset(of: \.tapCount)),
                "flags": try #require(MemoryLayout<BlurUniforms>.offset(of: \.flags))
            ])

        let rdUniforms = try await BufferBindingContract(in: harness.reflectComputeBindings(in: metal4Library, functionName: "field_reaction_diffusion"), index: 0)
        try MetalOracleHarness.verifyStructLayout(
            ReactionDiffusionUniforms.self, against: rdUniforms,
            expectedOffsets: [
                "feed_rate": try #require(MemoryLayout<ReactionDiffusionUniforms>.offset(of: \.feedRate)), "kill_rate": try #require(MemoryLayout<ReactionDiffusionUniforms>.offset(of: \.killRate)),
                "diffusion_a": try #require(MemoryLayout<ReactionDiffusionUniforms>.offset(of: \.diffusionA)),
                "diffusion_b": try #require(MemoryLayout<ReactionDiffusionUniforms>.offset(of: \.diffusionB)),
                "delta_time": try #require(MemoryLayout<ReactionDiffusionUniforms>.offset(of: \.deltaTime)), "tint_shift": try #require(MemoryLayout<ReactionDiffusionUniforms>.offset(of: \.tintShift))
            ])

        let plasmaUniforms = try await BufferBindingContract(in: harness.reflectComputeBindings(in: metal4Library, functionName: "field_procedural_plasma"), index: 0)
        try MetalOracleHarness.verifyStructLayout(
            PlasmaUniforms.self, against: plasmaUniforms,
            expectedOffsets: [
                "bounds": try #require(MemoryLayout<PlasmaUniforms>.offset(of: \.bounds)), "time": try #require(MemoryLayout<PlasmaUniforms>.offset(of: \.time)),
                "frequency": try #require(MemoryLayout<PlasmaUniforms>.offset(of: \.frequency)), "speed": try #require(MemoryLayout<PlasmaUniforms>.offset(of: \.speed)),
                "intensity": try #require(MemoryLayout<PlasmaUniforms>.offset(of: \.intensity))
            ])

        let particleUniformsBinding = try await BufferBindingContract(in: harness.reflectComputeBindings(in: metal4Library, functionName: "particle_step"), index: 1)
        try MetalOracleHarness.verifyStructLayout(
            ParticleUniforms.self, against: particleUniformsBinding,
            expectedOffsets: [
                "bounds": try #require(MemoryLayout<ParticleUniforms>.offset(of: \.bounds)), "gravity": try #require(MemoryLayout<ParticleUniforms>.offset(of: \.gravity)),
                "delta_time": try #require(MemoryLayout<ParticleUniforms>.offset(of: \.deltaTime)), "damping": try #require(MemoryLayout<ParticleUniforms>.offset(of: \.damping)),
                "particle_count": try #require(MemoryLayout<ParticleUniforms>.offset(of: \.particleCount)), "seed": try #require(MemoryLayout<ParticleUniforms>.offset(of: \.seed))
            ])

        let edt = try await BufferBindingContract(in: harness.reflectComputeBindings(in: metal4Library, functionName: "edt_row_pass"), index: 0)
        try MetalOracleHarness.verifyStructLayout(
            EdtUniforms.self, against: edt,
            expectedOffsets: [
                "width": try #require(MemoryLayout<EdtUniforms>.offset(of: \.width)), "height": try #require(MemoryLayout<EdtUniforms>.offset(of: \.height)),
                "alpha_threshold": try #require(MemoryLayout<EdtUniforms>.offset(of: \.alphaThreshold)), "invert_mask": try #require(MemoryLayout<EdtUniforms>.offset(of: \.invertMask))
            ])

        let styles = try await BufferBindingContract(in: harness.reflectComputeBindings(in: metal4Library, functionName: "layer_effects_composite"), index: 0)
        try MetalOracleHarness.verifyStructLayout(
            LayerEffectUniforms.self, against: styles,
            expectedOffsets: [
                "drop_shadow_color": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.dropShadowColor)),
                "inner_shadow_color": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.innerShadowColor)),
                "outer_glow_color": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.outerGlowColor)),
                "inner_glow_color": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.innerGlowColor)),
                "stroke_color": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.strokeColor)),
                "bevel_highlight_color": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.bevelHighlightColor)),
                "bevel_shadow_color": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.bevelShadowColor)),
                "drop_shadow_offset": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.dropShadowOffset)),
                "inner_shadow_offset": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.innerShadowOffset)),
                "drop_shadow_radius": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.dropShadowRadius)),
                "inner_shadow_radius": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.innerShadowRadius)),
                "outer_glow_radius": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.outerGlowRadius)),
                "inner_glow_radius": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.innerGlowRadius)),
                "stroke_width": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.strokeWidth)), "bevel_depth": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.bevelDepth)),
                "stroke_position": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.strokePosition)), "flags": try #require(MemoryLayout<LayerEffectUniforms>.offset(of: \.flags))
            ])
    }
}
