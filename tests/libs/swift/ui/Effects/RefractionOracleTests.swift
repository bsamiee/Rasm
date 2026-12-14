import CoreGraphics
@unsafe @preconcurrency import Metal
import Rendering
import SwiftUI
import TestSupport
import Testing
import TestingSupport

@testable import Effects

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Glass Optical Oracle Tests", .metal4) struct RefractionOracleTests {
    @Test(
        "Glass keeps texels outside its corners, bends the interior, and stays premultiplied",
        arguments: [
            GlassEffect.clearGlass(cornerRadii: SIMD4(repeating: 24), tint: .white, tintOpacity: 0.1, rimColor: .white, rimOpacity: 0.4, bend: 0.18, dispersion: 4, frost: 0),
            .liquidLens(cornerRadius: 24, thickness: 10, refractiveIndex: 1.52, dispersion: 1.8, fresnelStrength: 0.75)
        ]) func opticalParity(_ effect: GlassEffect) async throws
    {
        let harness = try MetalOracleHarness()
        let ring = try FrameRing(device: harness.device, depth: .double, label: "RefractionOracleTests")
        let side = 64
        let source = try harness.makeTexture(width: side, height: side) { x, y in ((x / 4) + (y / 4)).isMultiple(of: 2) ? SIMD4<UInt8>(110, 30, 20, 128) : SIMD4(40, 140, 220, 255) }
        let destination = try harness.makeTexture(width: side, height: side, pixelFormat: .rgba8Unorm)

        let ticket = try await ring.submit { graph throws(RenderingError) in
            try effect.encode(source: source, destination: destination, context: .idle, budget: .full, session: ComputeEffectSession(device: harness.device), into: &graph)
        }
        #expect(try await ring.awaitCompletion(ticket).error == nil)

        let input = MetalOracleHarness.readTexels(from: source)
        let output = MetalOracleHarness.readTexels(from: destination)
        #expect(output[0..<4].elementsEqual(input[0..<4]))
        #expect((0..<(side * side)).allSatisfy { index in output[(4 * index)..<(4 * index + 3)].allSatisfy { channel in Int(channel) <= Int(output[4 * index + 3]) + 1 } })
        #expect(MetalOracleHarness.compareRGBA8(output, expected: input, tolerance: 2).mismatchedCount > 0)
    }
}
