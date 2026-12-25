@unsafe @preconcurrency import Metal
import Rendering
import ShadingLayout
import TestSupport
import Testing

@testable import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4) struct GlassEffectTests {
    private static let clearTransmission = GlassEffect.Transmission(transmittance: SIMD3(repeating: 1), recessOpacity: 0)

    @Test(arguments: [
        GlassEffect.clearGlass(cornerRadii: SIMD4(repeating: 24), tintOpacity: 0, rimOpacity: 0, bend: 0.18, frost: 0, specularStrength: 0, glass: LensGlass(curve: dielectric_n_bk7.index, index: 0, spread: 4),
            transmission: Self.clearTransmission),
        .liquidLens(cornerRadius: 24, thickness: 10, fresnelStrength: 0, tintOpacity: 0, rimOpacity: 0, glass: LensGlass(curve: dielectric_n_bk7.index, index: 1.52, spread: 1.8),
            transmission: Self.clearTransmission)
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
        let invalidAlpha = output.indices.filter { index in Int(max(output[index].x, output[index].y, output[index].z)) > Int(output[index].w) + 1 }
        #expect(invalidAlpha.isEmpty)
        #expect(zip(input, output).contains { before, after in abs(Int(before.w) - Int(after.w)) > 2 })
    }
}
