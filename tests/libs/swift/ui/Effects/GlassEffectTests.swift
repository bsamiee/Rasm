import CoreGraphics
@unsafe @preconcurrency import Metal
import Rendering
import SwiftUI
import TestSupport
import Testing

@testable import Effects

// --- [SUITE] ---------------------------------------------------------------------------

@Suite(.metal4) struct GlassEffectTests {
    @Test(arguments: [
        GlassEffect.clearGlass(cornerRadii: SIMD4(repeating: 24), tint: .white, tintOpacity: 0.1, rimColor: .white, rimOpacity: 0.4, bend: 0.18, dispersion: 4, frost: 0),
        .liquidLens(cornerRadius: 24, thickness: 10, refractiveIndex: 1.52, dispersion: 1.8, fresnelStrength: 0.75)
    ]) func refractsInteriorWhilePreservingCornersAndPremultipliedAlpha(_ effect: GlassEffect) async throws {
        let device = try MetalDevice.current
        let ring = try FrameRing(device: device, depth: .double)
        let side = 64
        let source = try device.makeTexture(width: side, height: side) { x, y in ((x / 4) + (y / 4)).isMultiple(of: 2) ? SIMD4<UInt8>(110, 30, 20, 128) : SIMD4(40, 140, 220, 255) }
        let destination = try device.makeTexture(width: side, height: side, pixelFormat: .rgba8Unorm)

        let ticket = try await ring.submit { graph throws(RenderingError) in
            try effect.encode(source: source, destination: destination, context: .idle, budget: .full, session: ComputeEffectSession(device: device), into: &graph)
        }
        #expect(try await ring.awaitCompletion(ticket).error == nil)

        let input = try source.texels()
        let output = try destination.texels()
        let corners = [0, side - 1, side * (side - 1), side * side - 1]
        #expect(corners.allSatisfy { output[$0] == input[$0] })
        #expect(output.allSatisfy { Int(max($0.x, $0.y, $0.z)) <= Int($0.w) + 1 })
        #expect(zip(input, output).contains { before, after in before.maximumDifference(from: after) > 2 })
    }
}
