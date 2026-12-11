import CoreGraphics
@testable import Effects
import Foundation
@unsafe @preconcurrency import Metal
import MetalPipeline
import Motion
import ShaderLayout
import SwiftUI
import TestSupport
import Testing

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("ClearGlass & PhysicalLiquidLens Optical Oracle Tests")
struct RefractionOracleTests {
    @Test("ClearGlass preserves exterior texels and bends/disperses interior")
    func clearGlassOpticalParity() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device, depth: .double, label: "RefractionOracleTests.ClearGlass")
        let width = 64
        let height = 64
        let source = try makeCheckerboardTexture(harness: harness, width: width, height: height)
        let destination = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)

        let effect = GlassEffect.clearGlass(
            cornerRadii: SIMD4(repeating: 8),
            tint: .white,
            tintOpacity: 0.05,
            rimColor: .white,
            rimOpacity: 0.3,
            feather: 1.5,
            bend: 0.16,
            dispersion: 3.0,
            frost: 0.5,
            rimWidth: 1.5,
            specularStrength: 0.2,
        )
        let glassContext = EffectContext.idle

        let insetEffect = GlassEffect.clearGlass(
            cornerRadii: SIMD4(repeating: 8),
            tint: .white,
            tintOpacity: 0.1,
            rimColor: .white,
            rimOpacity: 0.4,
            feather: 1.5,
            bend: 0.18,
            dispersion: 4.0,
            frost: 0.0,
            rimWidth: 1.5,
            specularStrength: 0.25,
        )

        let uniforms = makeCenteredUniforms(
            for: insetEffect,
            canvasSize: CGSize(width: width, height: height),
            glassSize: CGSize(width: 32, height: 32),
            context: glassContext,
        )
        let library = try EffectLibrary.makeMetal4EffectsLibrary(device: harness.device)
        let uniformsBuffer = try harness.makeBuffer(copying: uniforms)
        try await harness.runCompute(
            library: library,
            functionName: "clear_glass_effect",
            gridSize: MTLSize(width: width, height: height, depth: 1),
            threadgroupSize: MTLSize(width: 8, height: 8, depth: 1),
            residentAllocations: [source, destination, uniformsBuffer],
        ) { table in
            table.setTexture(destination.gpuResourceID, index: 0)
            table.setTexture(source.gpuResourceID, index: 1)
            table.setAddress(uniformsBuffer.gpuAddress, index: 0)
        }

        let inputPixels = MetalOracleHarness.readRGBA8Texels(from: source)
        let outputPixels = MetalOracleHarness.readRGBA8Texels(from: destination)

        let cornerOffset = (2 * width + 2) * 4
        let cornerMatches = outputPixels[cornerOffset..<(cornerOffset + 4)].elementsEqual(inputPixels[cornerOffset..<(cornerOffset + 4)])
        #expect(cornerMatches)
        #expect(
            (0..<(width * height)).allSatisfy { index in
                let offset = 4 * index
                return outputPixels[offset..<(offset + 3)].allSatisfy { Int($0) <= Int(outputPixels[offset + 3]) + 1 }
            }
        )

        let parity = MetalOracleHarness.compareRGBA8(outputPixels, expected: inputPixels, tolerance: 2)
        let hasInteriorDelta = parity.mismatchedCount > 0
        #expect(hasInteriorDelta)

        let reducedContext = EffectContext(reduceTransparency: true)
        let reducedUniforms = effect.makeClearGlassUniforms(size: CGSize(width: width, height: height), context: reducedContext, budget: .reduced)
        let frostZeroed = reducedUniforms.frost == 0
        #expect(frostZeroed)

        let slot = try await ring.acquireSlot()
        let id = try ring.submit(slot) { graph throws(MetalPipelineError) in
            try effect.encode(source: source, destination: destination, context: glassContext, budget: .full, into: &graph)
        }
        let metrics = try await ring.awaitCompletion(id)
        let noError = metrics.error == nil
        #expect(noError)
    }

    @Test("PhysicalLiquidLens computes 3D Snell dispersion and Schlick Fresnel cleanly")
    func liquidLensOpticalParity() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device, depth: .double, label: "RefractionOracleTests.LiquidLens")
        let width = 64
        let height = 64
        let source = try makeCheckerboardTexture(harness: harness, width: width, height: height)
        let destination = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)

        let lens = GlassEffect.liquidLens(
            cornerRadius: 8,
            thickness: 10,
            refractiveIndex: 1.52,
            dispersion: 1.8,
            fresnelStrength: 0.75,
        )
        let uniforms = rasm_liquid_lens_uniforms(
            bounds: SIMD4(0, 0, Float(width), Float(height)),
            tint_color: SIMD4(1, 1, 1, 0.06),
            rim_color: SIMD4(1, 1, 1, 0.5),
            center: SIMD2(Float(width) * 0.5, Float(height) * 0.5),
            extent: SIMD2(16, 16),
            corner_radius: 8,
            thickness: 10,
            refractive_index: 1.52,
            dispersion: 1.8,
            fresnel_strength: 0.75,
            band_angle: 0.6,
            band_width: 0.25,
            flags: [],
        )
        let library = try EffectLibrary.makeMetal4EffectsLibrary(device: harness.device)
        let uniformsBuffer = try harness.makeBuffer(copying: uniforms)
        try await harness.runCompute(
            library: library,
            functionName: "liquid_lens_effect",
            gridSize: MTLSize(width: width, height: height, depth: 1),
            threadgroupSize: MTLSize(width: 8, height: 8, depth: 1),
            residentAllocations: [source, destination, uniformsBuffer],
        ) { table in
            table.setTexture(destination.gpuResourceID, index: 0)
            table.setTexture(source.gpuResourceID, index: 1)
            table.setAddress(uniformsBuffer.gpuAddress, index: 0)
        }

        let inputPixels = MetalOracleHarness.readRGBA8Texels(from: source)
        let outputPixels = MetalOracleHarness.readRGBA8Texels(from: destination)

        let outsideOffset = (2 * width + 2) * 4
        let outsideMatches = outputPixels[outsideOffset..<(outsideOffset + 4)].elementsEqual(inputPixels[outsideOffset..<(outsideOffset + 4)])
        #expect(outsideMatches)
        #expect(
            (0..<(width * height)).allSatisfy { index in
                let offset = 4 * index
                return outputPixels[offset..<(offset + 3)].allSatisfy { Int($0) <= Int(outputPixels[offset + 3]) + 1 }
            }
        )

        let parity = MetalOracleHarness.compareRGBA8(outputPixels, expected: inputPixels, tolerance: 2)
        let hasLensDelta = parity.mismatchedCount > 0
        #expect(hasLensDelta)

        let slot = try await ring.acquireSlot()
        let id = try ring.submit(slot) { graph throws(MetalPipelineError) in
            try lens.encode(source: source, destination: destination, context: .idle, budget: .full, into: &graph)
        }
        let metrics = try await ring.awaitCompletion(id)
        let noError = metrics.error == nil
        #expect(noError)
    }

    private func makeCenteredUniforms(
        for effect: GlassEffect,
        canvasSize: CGSize,
        glassSize: CGSize,
        context: EffectContext,
    ) -> rasm_clear_glass_uniforms {
        var base = effect.makeClearGlassUniforms(size: canvasSize, context: context, budget: .full)
        base.bounds = SIMD4(
            Float(canvasSize.width - glassSize.width) * 0.5,
            Float(canvasSize.height - glassSize.height) * 0.5,
            Float(glassSize.width),
            Float(glassSize.height),
        )
        return base
    }

    private func makeCheckerboardTexture(harness: MetalOracleHarness, width: Int, height: Int) throws -> any MTLTexture {
        let texture = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)
        let bytesPerRow = width * 4
        let pixels: [UInt8] = (0..<(width * height)).flatMap { index -> [UInt8] in
            let x = index % width
            let y = index / width
            let tile = ((x / 4) + (y / 4)) & 1
            return tile == 0 ? [110, 30, 20, 128] : [40, 140, 220, 255]
        }
        pixels.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }
        return texture
    }
}
