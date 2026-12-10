import CoreGraphics
import Effects
@testable import Effects
import Foundation
@unsafe @preconcurrency import Metal
import MetalPipeline
import Motion
import ShaderABI
import SwiftUI
import TestSupport
import Testing

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("ClearGlass & PhysicalLiquidLens Optical Oracle Tests")
struct RefractionOracleTests {
    @Test("ClearGlassSurface preserves exterior texels and bends/disperses interior")
    func clearGlassOpticalParity() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device, depth: .double, label: "RefractionOracleTests.ClearGlass")
        let width = 128
        let height = 128
        let source = try makeCheckerboardTexture(harness: harness, width: width, height: height)
        let destination = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)

        let effect = ClearGlassSurface(
            cornerRadii: SIMD4(repeating: 14),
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
        let glassContext = EffectContext(
            interaction: .idle,
            time: 0,
            theme: .default,
            colorScheme: .dark,
            contrast: .standard,
            pixelLength: 0.5,
            reduceTransparency: false,
            isRTL: false,
        )

        let insetEffect = ClearGlassSurface(
            cornerRadii: SIMD4(repeating: 12),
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
            glassExtent: CGSize(width: 32, height: 32),
            context: glassContext,
        )
        let library = try #require(EffectLibrary.makeMetal4EffectsLibrary(device: harness.device))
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

        let cornerOffset = (4 * width + 4) * 4
        let exteriorMatches =
            outputPixels[cornerOffset] == inputPixels[cornerOffset]
            && outputPixels[cornerOffset + 1] == inputPixels[cornerOffset + 1]
            && outputPixels[cornerOffset + 2] == inputPixels[cornerOffset + 2]
        #expect(exteriorMatches)

        let parity = MetalOracleHarness.compareRGBA8(outputPixels, expected: inputPixels, tolerance: 2)
        let hasInteriorDelta = parity.mismatchedCount > 0
        #expect(hasInteriorDelta)

        let reducedContext = EffectContext(reduceTransparency: true)
        let reducedUniforms = effect.makeUniforms(size: CGSize(width: width, height: height), context: reducedContext, budget: .reduced)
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
        let width = 128
        let height = 128
        let source = try makeCheckerboardTexture(harness: harness, width: width, height: height)
        let destination = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)

        let lens = PhysicalLiquidLens(
            cornerRadius: 16,
            thickness: 14,
            refractiveIndex: 1.52,
            dispersion: 1.8,
            fresnelStrength: 0.75,
        )
        let uniforms = rasm_liquid_lens_uniforms(
            bounds: SIMD4(0, 0, Float(width), Float(height)),
            tint_color: SIMD4(1, 1, 1, 0.06),
            rim_color: SIMD4(1, 1, 1, 0.5),
            center: SIMD2(Float(width) * 0.5, Float(height) * 0.5),
            extent: SIMD2(32, 32),
            corner_radius: 14,
            thickness: 14,
            refractive_index: 1.52,
            dispersion: 1.8,
            fresnel_strength: 0.75,
            band_angle: 0.6,
            band_width: 0.25,
            flags: 0,
        )
        let library = try #require(EffectLibrary.makeMetal4EffectsLibrary(device: harness.device))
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

        let outsideOffset = (4 * width + 4) * 4
        let outsideMatches =
            outputPixels[outsideOffset] == inputPixels[outsideOffset]
            && outputPixels[outsideOffset + 1] == inputPixels[outsideOffset + 1]
        #expect(outsideMatches)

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
        for effect: ClearGlassSurface,
        canvasSize: CGSize,
        glassExtent: CGSize,
        context: EffectContext,
    ) -> rasm_clear_glass_uniforms {
        var base = effect.makeUniforms(size: canvasSize, context: context, budget: .full)
        base.bounds = SIMD4(Float(canvasSize.width) * 0.5, Float(canvasSize.height) * 0.5, Float(glassExtent.width), Float(glassExtent.height))
        return base
    }

    private func makeCheckerboardTexture(harness: MetalOracleHarness, width: Int, height: Int) throws -> any MTLTexture {
        let texture = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)
        let bytesPerRow = width * 4
        let pixels: [UInt8] = (0..<(width * height)).flatMap { index -> [UInt8] in
            let x = index % width
            let y = index / width
            let tile = ((x / 8) + (y / 8)) & 1
            return tile == 0 ? [220, 60, 40, 255] : [40, 140, 220, 255]
        }
        pixels.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                unsafe texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }
        return texture
    }
}
