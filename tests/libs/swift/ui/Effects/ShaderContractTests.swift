import CoreGraphics
import Effects
@testable import Effects
import Foundation
@unsafe @preconcurrency import Metal
import MetalPipeline
import ShaderABI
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

        for entry in ShaderCatalog.allEntries {
            let exists = exportedNames.contains(entry.name)
            #expect(exists, "Missing stitchable function \(entry.name) in InterfaceEffects.metallib")
        }

        for computeName in ShaderCatalog.computeEntries {
            let exists = exportedNames.contains(computeName)
            #expect(exists, "Missing compute function \(computeName) in InterfaceEffects.metallib")
        }

        let descriptors = ShaderCatalog.allDescriptors()
        let countMatches = descriptors.count == ShaderCatalog.allEntries.count
        let expectedNames = Set(ShaderCatalog.allEntries.map(\.name) + ShaderCatalog.computeEntries)
        let exactLibraryParity = exportedNames == expectedNames
        #expect(countMatches)
        #expect(exactLibraryParity)

        for (index, descriptor) in descriptors.enumerated() {
            let entryName = ShaderCatalog.allEntries[index].name
            do {
                try await harness.verifySwiftUIShader(descriptor.shader, usage: descriptor.usage)
            } catch {
                Issue.record("Shader.compile failed for \(entryName): \(error)")
            }
        }
    }

    @Test("surface_luma_reduce reflection matches LumaReduceResult ABI")
    func verifyLumaSensorReflection() throws {
        let url = try #require(EffectLibrary.interfaceLibraryURL())
        let harness = try MetalOracleHarness()
        let library = try harness.loadLibrary(url: url)
        let contracts = try harness.reflectComputeBindings(in: library, functionName: "surface_luma_reduce")
        let resultBinding = try #require(contracts.first { contract in contract.index == 0 })
        let sizeValid = resultBinding.dataSize == 8
        #expect(sizeValid)
    }

    @Test("ShaderABI uniform layouts match Metal4Effects compute reflection")
    func verifyShaderABIComputeContracts() throws {
        let harness = try MetalOracleHarness()
        let metal4Library = try #require(EffectLibrary.makeMetal4EffectsLibrary(device: harness.device))

        let clearGlassBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "clear_glass_effect")
        let clearGlassUniforms = try #require(clearGlassBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_clear_glass_uniforms.self,
            against: clearGlassUniforms,
            expectedOffsets: [
                "bounds": 0,
                "corner_radii": 16,
                "tint_color": 32,
                "rim_color": 48,
                "feather": 64,
                "bend": 68,
                "dispersion": 72,
                "frost": 76,
                "rim_width": 80,
                "refractive_index": 84,
                "flags": 88,
                "specular_strength": 92,
            ],
        )

        let liquidLensBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "liquid_lens_effect")
        let liquidLensUniforms = try #require(liquidLensBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_liquid_lens_uniforms.self,
            against: liquidLensUniforms,
            expectedOffsets: [
                "bounds": 0,
                "tint_color": 16,
                "rim_color": 32,
                "center": 48,
                "extent": 56,
                "corner_radius": 64,
                "thickness": 68,
                "refractive_index": 72,
                "dispersion": 76,
                "fresnel_strength": 80,
                "band_angle": 84,
                "band_width": 88,
                "flags": 92,
            ],
        )

        let blurBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "blur_karis_downsample")
        let blurUniforms = try #require(blurBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_blur_uniforms.self,
            against: blurUniforms,
            expectedOffsets: [
                "direction": 0,
                "radius": 8,
                "sigma": 12,
                "tap_count": 16,
                "flags": 20,
            ],
        )

        let rdBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "field_reaction_diffusion")
        let rdUniforms = try #require(rdBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_reaction_diffusion_uniforms.self,
            against: rdUniforms,
            expectedOffsets: [
                "feed_rate": 0,
                "kill_rate": 4,
                "diffusion_a": 8,
                "diffusion_b": 12,
                "delta_time": 16,
                "tint_shift": 20,
            ],
        )

        let plasmaBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "field_procedural_plasma")
        let plasmaUniforms = try #require(plasmaBindings.first { binding in binding.index == 0 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_plasma_uniforms.self,
            against: plasmaUniforms,
            expectedOffsets: [
                "bounds": 0,
                "time": 16,
                "frequency": 20,
                "speed": 24,
                "intensity": 28,
            ],
        )

        let particleBindings = try harness.reflectComputeBindings(in: metal4Library, functionName: "particle_step")
        let particleStateBinding = try #require(particleBindings.first { binding in binding.index == 0 })
        let particleUniformsBinding = try #require(particleBindings.first { binding in binding.index == 1 })
        try MetalOracleHarness.verifyStructLayout(
            rasm_particle_uniforms.self,
            against: particleUniformsBinding,
            expectedOffsets: [
                "bounds": 0,
                "gravity": 16,
                "delta_time": 32,
                "damping": 36,
                "particle_count": 40,
                "seed": 44,
            ],
        )
        let stateBindingOK = particleStateBinding.index == 0 && MemoryLayout<rasm_particle_state>.stride == 48
        #expect(stateBindingOK)
    }

    @Test("Internal Effects uniform structs match MSL SwiftUI header sizes")
    func verifyInternalUniformSizes() {
        let effectOK = MemoryLayout<EffectUniforms>.stride == 96
        let waveOK = MemoryLayout<RippleWaveUniform>.stride == 32
        let rippleOK = MemoryLayout<RippleUniforms>.stride == 272
        let transitionOK = MemoryLayout<TransitionUniforms>.stride == 48
        let themeOK = MemoryLayout<rasm_theme_uniforms>.stride == 224
        #expect(effectOK)
        #expect(waveOK)
        #expect(rippleOK)
        #expect(transitionOK)
        #expect(themeOK)
    }
}
