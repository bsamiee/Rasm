import CoreGraphics
@testable import Effects
import Foundation
@unsafe @preconcurrency import Metal
import MetalPipeline
import ShaderLayout
import SwiftUI
import TestSupport
import Testing

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Effects Shader & ABI Contracts")
struct ShaderContractTests {
    @Test("InterfaceEffects.metallib bundles and validates all SwiftUI stitchable shaders")
    func validateAllSwiftUIShaders() async throws {
        let url = try #require(EffectLibrary.interfaceLibraryURL())
        let harness = try MetalOracleHarness()
        let library = try harness.loadLibrary(url: url)
        let exportedNames = Set(library.functionNames)

        let descriptors = ShaderCatalog.allDescriptors()
        let expectedNames = Set(ShaderCatalog.allEntries.map(\.name))
        let unmatchedNames = exportedNames.symmetricDifference(expectedNames)
        let namesMatch = unmatchedNames.isEmpty
        let countMatches = descriptors.count == ShaderCatalog.allEntries.count
        #expect(namesMatch, "Unmatched exports: \(unmatchedNames)")
        try #require(countMatches)

        let radialIsColor = ShaderCatalog.allEntries.first { entry in entry.name == "transition_radial_sweep" }?.usage == .colorEffect
        let gridIsColor = ShaderCatalog.allEntries.first { entry in entry.name == "transition_geometric_grid" }?.usage == .colorEffect
        let dissolveIsLayer = ShaderCatalog.allEntries.first { entry in entry.name == "transition_wind_dissolve" }?.usage == .layerEffect
        #expect(radialIsColor)
        #expect(gridIsColor)
        #expect(dissolveIsLayer)

        for (index, descriptor) in descriptors.enumerated() {
            let entryName = ShaderCatalog.allEntries[index].name
            do {
                try await harness.verifySwiftUIShader(descriptor.shader, usage: descriptor.usage)
            } catch {
                Issue.record("Shader.compile failed for \(entryName): \(error)")
            }
        }
    }

    @Test("surface_luma_reduce reflection matches the shared result layout")
    func verifyLumaSensorReflection() throws {
        let harness = try MetalOracleHarness()
        let library = try EffectLibrary.makeMetal4EffectsLibrary(device: harness.device)
        let contracts = try harness.reflectComputeBindings(in: library, functionName: "surface_luma_reduce")
        let resultBinding = try #require(contracts.first { contract in contract.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_luma_reduce_result.self,
            against: resultBinding,
            expectedOffsets: [
                "sum_luma": try #require(MemoryLayout<rasm_luma_reduce_result>.offset(of: \.sum_luma)),
                "sum_weight": try #require(MemoryLayout<rasm_luma_reduce_result>.offset(of: \.sum_weight)),
            ],
        )
    }

    @Test("ShaderLayout uniform layouts match Metal4Effects compute reflection")
    func verifyShaderLayoutComputeContracts() throws {
        let harness = try MetalOracleHarness()
        let metal4Library = try EffectLibrary.makeMetal4EffectsLibrary(device: harness.device)

        let clearGlassBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "clear_glass_effect")
        let clearGlassUniforms = try #require(clearGlassBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_clear_glass_uniforms.self,
            against: clearGlassUniforms,
            expectedOffsets: [
                "bounds": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.bounds)),
                "corner_radii": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.corner_radii)),
                "tint_color": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.tint_color)),
                "rim_color": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.rim_color)),
                "feather": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.feather)),
                "bend": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.bend)),
                "dispersion": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.dispersion)),
                "frost": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.frost)),
                "rim_width": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.rim_width)),
                "refractive_index": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.refractive_index)),
                "flags": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.flags)),
                "specular_strength": try #require(MemoryLayout<rasm_clear_glass_uniforms>.offset(of: \.specular_strength)),
            ],
        )

        let liquidLensBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "liquid_lens_effect")
        let liquidLensUniforms = try #require(liquidLensBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_liquid_lens_uniforms.self,
            against: liquidLensUniforms,
            expectedOffsets: [
                "bounds": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.bounds)),
                "tint_color": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.tint_color)),
                "rim_color": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.rim_color)),
                "center": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.center)),
                "extent": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.extent)),
                "corner_radius": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.corner_radius)),
                "thickness": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.thickness)),
                "refractive_index": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.refractive_index)),
                "dispersion": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.dispersion)),
                "fresnel_strength": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.fresnel_strength)),
                "band_angle": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.band_angle)),
                "band_width": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.band_width)),
                "flags": try #require(MemoryLayout<rasm_liquid_lens_uniforms>.offset(of: \.flags)),
            ],
        )

        let blurBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "blur_karis_downsample")
        let blurUniforms = try #require(blurBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_blur_uniforms.self,
            against: blurUniforms,
            expectedOffsets: [
                "direction": try #require(MemoryLayout<rasm_blur_uniforms>.offset(of: \.direction)),
                "radius": try #require(MemoryLayout<rasm_blur_uniforms>.offset(of: \.radius)),
                "sigma": try #require(MemoryLayout<rasm_blur_uniforms>.offset(of: \.sigma)),
                "tap_count": try #require(MemoryLayout<rasm_blur_uniforms>.offset(of: \.tap_count)),
                "flags": try #require(MemoryLayout<rasm_blur_uniforms>.offset(of: \.flags)),
            ],
        )

        let rdBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "field_reaction_diffusion")
        let rdUniforms = try #require(rdBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_reaction_diffusion_uniforms.self,
            against: rdUniforms,
            expectedOffsets: [
                "feed_rate": try #require(MemoryLayout<rasm_reaction_diffusion_uniforms>.offset(of: \.feed_rate)),
                "kill_rate": try #require(MemoryLayout<rasm_reaction_diffusion_uniforms>.offset(of: \.kill_rate)),
                "diffusion_a": try #require(MemoryLayout<rasm_reaction_diffusion_uniforms>.offset(of: \.diffusion_a)),
                "diffusion_b": try #require(MemoryLayout<rasm_reaction_diffusion_uniforms>.offset(of: \.diffusion_b)),
                "delta_time": try #require(MemoryLayout<rasm_reaction_diffusion_uniforms>.offset(of: \.delta_time)),
                "tint_shift": try #require(MemoryLayout<rasm_reaction_diffusion_uniforms>.offset(of: \.tint_shift)),
            ],
        )

        let plasmaBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "field_procedural_plasma")
        let plasmaUniforms = try #require(plasmaBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_plasma_uniforms.self,
            against: plasmaUniforms,
            expectedOffsets: [
                "bounds": try #require(MemoryLayout<rasm_plasma_uniforms>.offset(of: \.bounds)),
                "time": try #require(MemoryLayout<rasm_plasma_uniforms>.offset(of: \.time)),
                "frequency": try #require(MemoryLayout<rasm_plasma_uniforms>.offset(of: \.frequency)),
                "speed": try #require(MemoryLayout<rasm_plasma_uniforms>.offset(of: \.speed)),
                "intensity": try #require(MemoryLayout<rasm_plasma_uniforms>.offset(of: \.intensity)),
            ],
        )

        let particleBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "particle_step")
        let particleUniformsBinding = try #require(particleBindings.first { binding in binding.index == 1 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_particle_uniforms.self,
            against: particleUniformsBinding,
            expectedOffsets: [
                "bounds": try #require(MemoryLayout<rasm_particle_uniforms>.offset(of: \.bounds)),
                "gravity": try #require(MemoryLayout<rasm_particle_uniforms>.offset(of: \.gravity)),
                "delta_time": try #require(MemoryLayout<rasm_particle_uniforms>.offset(of: \.delta_time)),
                "damping": try #require(MemoryLayout<rasm_particle_uniforms>.offset(of: \.damping)),
                "particle_count": try #require(MemoryLayout<rasm_particle_uniforms>.offset(of: \.particle_count)),
                "seed": try #require(MemoryLayout<rasm_particle_uniforms>.offset(of: \.seed)),
            ],
        )

        let seedBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "edt_init_alpha")
        let edt = try #require(seedBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_edt_uniforms.self,
            against: edt,
            expectedOffsets: [
                "width": try #require(MemoryLayout<rasm_edt_uniforms>.offset(of: \.width)),
                "height": try #require(MemoryLayout<rasm_edt_uniforms>.offset(of: \.height)),
                "alpha_threshold": try #require(MemoryLayout<rasm_edt_uniforms>.offset(of: \.alpha_threshold)),
                "invert_mask": try #require(MemoryLayout<rasm_edt_uniforms>.offset(of: \.invert_mask)),
            ],
        )

        let styleBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "layer_effects_composite")
        let styles = try #require(styleBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_layer_effect_uniforms.self,
            against: styles,
            expectedOffsets: [
                "drop_shadow_color": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.drop_shadow_color)),
                "inner_shadow_color": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.inner_shadow_color)),
                "outer_glow_color": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.outer_glow_color)),
                "inner_glow_color": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.inner_glow_color)),
                "stroke_color": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.stroke_color)),
                "bevel_highlight_color": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.bevel_highlight_color)),
                "bevel_shadow_color": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.bevel_shadow_color)),
                "drop_shadow_offset": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.drop_shadow_offset)),
                "inner_shadow_offset": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.inner_shadow_offset)),
                "drop_shadow_radius": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.drop_shadow_radius)),
                "inner_shadow_radius": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.inner_shadow_radius)),
                "outer_glow_radius": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.outer_glow_radius)),
                "inner_glow_radius": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.inner_glow_radius)),
                "stroke_width": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.stroke_width)),
                "bevel_depth": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.bevel_depth)),
                "stroke_position": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.stroke_position)),
                "flags": try #require(MemoryLayout<rasm_layer_effect_uniforms>.offset(of: \.flags)),
            ],
        )
    }
}
