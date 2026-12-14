import CoreGraphics
import EffectsLayout
import Foundation
import Interface
@unsafe @preconcurrency import Metal
import Rendering
import SwiftUI
import TestSupport
import Testing
import TestingSupport

@testable import Effects

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("ClearGlass & PhysicalLiquidLens Optical Oracle Tests", .metal4) struct RefractionOracleTests {
    @Test("ClearGlass preserves exterior texels and bends/disperses interior") func clearGlassOpticalParity() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device, depth: .double, label: "RefractionOracleTests.ClearGlass")
        let width = 64
        let height = 64
        let source = try makeCheckerboardTexture(harness: harness, width: width, height: height)
        let destination = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)

        let effect = GlassEffect.clearGlass(
            cornerRadii: SIMD4(repeating: 8), tint: .white, tintOpacity: 0.05, rimColor: .white, rimOpacity: 0.3, feather: 1.5, bend: 0.16, dispersion: 3.0, frost: 0.5, rimWidth: 1.5,
            specularStrength: 0.2)
        let glassContext = EffectContext.idle

        let insetEffect = GlassEffect.clearGlass(
            cornerRadii: SIMD4(repeating: 8), tint: .white, tintOpacity: 0.1, rimColor: .white, rimOpacity: 0.4, feather: 1.5, bend: 0.18, dispersion: 4.0, frost: 0.0, rimWidth: 1.5,
            specularStrength: 0.25)

        let uniforms = makeCenteredUniforms(for: insetEffect, canvasSize: CGSize(width: width, height: height), glassSize: CGSize(width: 32, height: 32), context: glassContext)
        let library = try PipelineLibrary.loadEffectsLibrary(device: harness.device, bundle: EffectLibrary.bundle)
        let uniformsBuffer = try harness.makeBuffer(copying: uniforms)
        try await harness.runCompute(
            library: library, functionName: "clear_glass_effect", gridSize: MTLSize(width: width, height: height, depth: 1), threadgroupSize: MTLSize(width: 8, height: 8, depth: 1),
            residentAllocations: [source, destination, uniformsBuffer]
        ) { table in
            table.setTexture(destination.gpuResourceID, index: 0)
            table.setTexture(source.gpuResourceID, index: 1)
            table.setAddress(uniformsBuffer.gpuAddress, index: 0)
        }

        let inputPixels = MetalOracleHarness.readTexels(from: source)
        let outputPixels = MetalOracleHarness.readTexels(from: destination)

        let cornerOffset = (2 * width + 2) * 4
        let cornerMatches = outputPixels[cornerOffset..<(cornerOffset + 4)].elementsEqual(inputPixels[cornerOffset..<(cornerOffset + 4)])
        #expect(cornerMatches)
        #expect(
            (0..<(width * height)).allSatisfy { index in
                let offset = 4 * index
                return outputPixels[offset..<(offset + 3)].allSatisfy { Int($0) <= Int(outputPixels[offset + 3]) + 1 }
            })

        let parity = MetalOracleHarness.compareRGBA8(outputPixels, expected: inputPixels, tolerance: 2)
        let hasInteriorDelta = parity.mismatchedCount > 0
        #expect(hasInteriorDelta)

        let reducedContext = EffectContext(reduceTransparency: true)
        let reducedUniforms = effect.makeClearGlassUniforms(size: CGSize(width: width, height: height), context: reducedContext, budget: .reduced)
        let frostZeroed = reducedUniforms.frost == 0
        #expect(frostZeroed)

        let id = try await ring.submit { graph throws(RenderingError) in try effect.encode(source: source, destination: destination, context: glassContext, budget: .full, into: &graph) }
        let metrics = try await ring.awaitCompletion(id)
        let noError = metrics.error == nil
        #expect(noError)
    }

    @Test("PhysicalLiquidLens computes 3D Snell dispersion and Schlick Fresnel cleanly") func liquidLensOpticalParity() async throws {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device, depth: .double, label: "RefractionOracleTests.LiquidLens")
        let width = 64
        let height = 64
        let source = try makeCheckerboardTexture(harness: harness, width: width, height: height)
        let destination = try harness.makeTexture(width: width, height: height, pixelFormat: .rgba8Unorm)

        let lens = GlassEffect.liquidLens(cornerRadius: 8, thickness: 10, refractiveIndex: 1.52, dispersion: 1.8, fresnelStrength: 0.75)
        let uniforms = LiquidLensUniforms(
            bounds: SIMD4(0, 0, Float(width), Float(height)), tintColor: SIMD4(1, 1, 1, 0.06), rimColor: SIMD4(1, 1, 1, 0.5), center: SIMD2(Float(width) * 0.5, Float(height) * 0.5),
            extent: SIMD2(16, 16), cornerRadius: 8, thickness: 10, refractiveIndex: 1.52, dispersion: 1.8, fresnelStrength: 0.75, bandAngle: 0.6, bandWidth: 0.25, flags: [])
        let library = try PipelineLibrary.loadEffectsLibrary(device: harness.device, bundle: EffectLibrary.bundle)
        let uniformsBuffer = try harness.makeBuffer(copying: uniforms)
        try await harness.runCompute(
            library: library, functionName: "liquid_lens_effect", gridSize: MTLSize(width: width, height: height, depth: 1), threadgroupSize: MTLSize(width: 8, height: 8, depth: 1),
            residentAllocations: [source, destination, uniformsBuffer]
        ) { table in
            table.setTexture(destination.gpuResourceID, index: 0)
            table.setTexture(source.gpuResourceID, index: 1)
            table.setAddress(uniformsBuffer.gpuAddress, index: 0)
        }

        let inputPixels = MetalOracleHarness.readTexels(from: source)
        let outputPixels = MetalOracleHarness.readTexels(from: destination)

        let outsideOffset = (2 * width + 2) * 4
        let outsideMatches = outputPixels[outsideOffset..<(outsideOffset + 4)].elementsEqual(inputPixels[outsideOffset..<(outsideOffset + 4)])
        #expect(outsideMatches)
        #expect(
            (0..<(width * height)).allSatisfy { index in
                let offset = 4 * index
                return outputPixels[offset..<(offset + 3)].allSatisfy { Int($0) <= Int(outputPixels[offset + 3]) + 1 }
            })

        let parity = MetalOracleHarness.compareRGBA8(outputPixels, expected: inputPixels, tolerance: 2)
        let hasLensDelta = parity.mismatchedCount > 0
        #expect(hasLensDelta)

        let id = try await ring.submit { graph throws(RenderingError) in try lens.encode(source: source, destination: destination, context: .idle, budget: .full, into: &graph) }
        let metrics = try await ring.awaitCompletion(id)
        let noError = metrics.error == nil
        #expect(noError)
    }

    private func makeCenteredUniforms(for effect: GlassEffect, canvasSize: CGSize, glassSize: CGSize, context: EffectContext) -> ClearGlassUniforms {
        var base = effect.makeClearGlassUniforms(size: canvasSize, context: context, budget: .full)
        base.bounds = SIMD4(Float(canvasSize.width - glassSize.width) * 0.5, Float(canvasSize.height - glassSize.height) * 0.5, Float(glassSize.width), Float(glassSize.height))
        return base
    }

    private func makeCheckerboardTexture(harness: MetalOracleHarness, width: Int, height: Int) throws -> any MTLTexture {
        try harness.makeTexture(width: width, height: height) { x, y in ((x / 4) + (y / 4)).isMultiple(of: 2) ? SIMD4<UInt8>(110, 30, 20, 128) : SIMD4(40, 140, 220, 255) }
    }
}
