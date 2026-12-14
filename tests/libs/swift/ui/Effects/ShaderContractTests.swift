import CoreGraphics
@unsafe @preconcurrency import Metal
import Rendering
import SwiftUI
import TestSupport
import Testing
import TestingSupport

@testable import Effects

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("Effects Shader Contracts", .metal4) struct ShaderContractTests {
    @Test("The effect bundle includes and validates every SwiftUI stitchable shader") func validateAllSwiftUIShaders() async throws {
        let harness = try MetalOracleHarness()
        let library = try harness.device.makeDefaultLibrary(bundle: EffectLibrary.bundle)
        let exportedNames = Set(library.functionNames)

        let image = Image(decorative: try OffscreenCanvas.makeSolidImage(.init(width: 4, height: 4, gamut: .sRGB), red: 0.2, green: 0.4, blue: 0.6), scale: 1)
        let descriptors = EffectLibrary.stitchableDescriptors(image: image)
        let missing = Set(descriptors.map(\.shader.function.name)).subtracting(exportedNames)
        #expect(missing.isEmpty, "Missing stitchable exports: \(missing)")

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
}
