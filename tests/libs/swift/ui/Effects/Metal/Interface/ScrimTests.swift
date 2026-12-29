internal import Color
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ScrimTests {
    @Test(arguments: [(Contrast.text, ColorSchemeContrast.standard, Float(4.5)), (.text, .increased, 7), (.large, .standard, 3)]) func whiteTextKeepsItsContrastFromSnowToNight(
        contrast: Contrast, preference: ColorSchemeContrast, ratio: Float
    ) async throws {
        let content = Raster<SIMD4<Float>>(width: 96, height: 24) { x, y in
            let level: Float = x < 48 ? ((x + y).isMultiple(of: 3) ? 1 : 0.35) : (x == 60 && y == 12 ? 1 : 0.02)
            return SIMD4(level, level, level, 1)
        }
        let source = try GPU.current.device.texture(.rgba32, content.width, content.height) { x, y in content[x, y] }
        let shown = try await Scrim(text: .white, contrast: contrast).drawn(over: source, as: .rgba32, context: EffectContext(contrast: preference, destination: .extendedLinearSRGB))
        let fallsShort = shown.values.contains { pixel in 1.05 / (pixel.x + 0.05) < ratio - 0.002 }
        #expect(!fallsShort)
        #expect(shown[90, 12] == content[90, 12])
    }
}
