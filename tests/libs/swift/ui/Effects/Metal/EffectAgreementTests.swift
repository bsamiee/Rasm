internal import Color
internal import CoreGraphics
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectAgreementTests {
    private static let size = CGSize(width: 24, height: 16)
    private static let scale: CGFloat = 3
    private static let context = EffectContext(pixelLength: 1 / scale, destination: .sRGB)
    private static let twirl = Warp.Radial.twirl.limited(to: .linear(start: .leading, end: .trailing))
    private static let look = Grade([
        .exposure(stops: 0, .varying(\.stops, following: Following(.ramp(from: .zero, to: SIMD3(1, 1, 0)), at: [.init(0, -1), .init(1, 1)]))),
        .curves(master: [SIMD3(0, 0, 0.5), SIMD3(0.5, 0.5, 1.5), SIMD3(1, 1, 0.5)]),
        .selective(turns: 0.1, within: .canvas.keyed(near: PerceptualColor(gamut: .sRGB, linear: SIMD3(0.8, 0.2, 0.01)), hue: 0.2)), .vignette()
    ])
    private static let dim = Grade([.fill(.black)])

    @MainActor private static func viewed(_ effects: [any InlineSurfaceEffect & ComputeEffect]) throws -> Raster<SIMD4<UInt8>> {
        let colors = [Color(.sRGB, red: 0.9, green: 0.5, blue: 0.1), Color(.sRGB, red: 0.1, green: 0.3, blue: 0.8)]
        let card = LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing).overlay { Rectangle().fill(.white).padding(4) }
        let passes = EffectChain.buildArray(effects.map { effect in EffectChain.buildExpression(effect) }).inlinePasses(in: EffectFrame(size: size, context: context))
        let drawn = passes.reduce(AnyView(card)) { view, pass in AnyView(view.visualEffect { content, _ in content.applying(pass, isEnabled: true) }) }
        return try Offscreen(scale: scale).raster(of: drawn, size: size)
    }

    @Test(
        .gpu,
        arguments: [
            [Blur(radius: 5)], [Self.dim.limited(mix: 0.5)], [Grade([.fill(PerceptualColor(gamut: .sRGB, encoded: SIMD3(repeating: 0.5)), mode: .shading_blend_mode_multiply)]).limited(mix: 0.5)],
            [Self.look], [Self.dim.limited(to: .roundedRectangle(center: .center, halfExtent: CGSize(width: 0.25, height: 0.25), radius: 0.2, feather: 0))], [Self.twirl],
            [Self.twirl, Self.dim.limited(to: .light(0.5...1, softness: 0.5))], [PixelSort(low: 0, high: 2, length: 8)],
            [PixelSort(low: 0, high: 2, path: .motion(.grid([SIMD4(0.6, 0.8, 1, 1)], columns: 1), field: shading_motion_field_displacement(1)), length: 8)]
        ] as [[any InlineSurfaceEffect & ComputeEffect]]) func aViewAndATextureShowTheSamePicture(_ effects: [any InlineSurfaceEffect & ComputeEffect]) async throws
    {
        let card = try await Self.viewed([])
        let shown = try await Self.viewed(effects)
        #expect(shown.difference(from: card, within: 6).share > 0.1)
        let source = try GPU.current.device.texture(.rgba8, card.width, card.height) { x, y in card[x, y] }
        try await shown.expect(matches: ImageEffectChain(effects).drawn(over: source, as: .rgba8, context: Self.context), within: 6)
    }
}
