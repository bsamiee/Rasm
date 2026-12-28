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

    @MainActor private static func viewed(
        _ effects: [any InlineSurfaceEffect & ComputeEffect], over picture: Raster<SIMD4<UInt8>>? = nil, in size: CGSize = Self.size, layer: CGRect? = nil
    ) throws -> Raster<SIMD4<UInt8>> {
        let colors = [Color(.sRGB, red: 0.9, green: 0.5, blue: 0.1), Color(.sRGB, red: 0.1, green: 0.3, blue: 0.8)]
        let card = LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing).overlay { Rectangle().fill(.white).padding(4) }
        let content = try picture.map { picture in AnyView(Image(decorative: try picture.image(), scale: scale)) } ?? AnyView(card)
        let frame = EffectFrame(size: size, context: context).viewed(in: CGRect(origin: .zero, size: size), showing: layer)
        let drawn = effects.map { effect in effect.inlinePass(in: frame) }.reduce(content) { view, pass in
            AnyView(view.visualEffect { content, _ in content.applying(pass, isEnabled: true) })
        }
        return try Offscreen(scale: scale).raster(of: drawn, size: size)
    }

    private static func textured(
        _ effects: [any InlineSurfaceEffect & ComputeEffect], over card: Raster<SIMD4<UInt8>>, layer: CGRect? = nil
    ) async throws -> Raster<SIMD4<UInt8>> {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let source = try device.texture(.rgba8, card.width, card.height) { x, y in card[x, y] }
        let output = try device.output(.rgba8, card.width, card.height)
        let session = ComputeEffectSession(device: device)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try ImageEffectChain(effects).encode(
                EffectTextures(source: source, destination: output, session: session), in: EffectFrame(covering: output, layer: layer, context: context), into: &graph)
        }
        _ = try await ticket.completion()
        return try output.raster(.rgba8)
    }

    @Test(
        .gpu,
        arguments: [
            [Self.dim.limited(mix: 0.5)], [Grade([.fill(PerceptualColor(gamut: .sRGB, encoded: SIMD3(repeating: 0.5)), mode: .blending_mode_code_multiply)]).limited(mix: 0.5)], [Self.look],
            [Self.dim.limited(to: .roundedRectangle(center: .center, halfExtent: CGSize(width: 0.25, height: 0.25), radius: 0.2, feather: 0))], [Self.twirl],
            [Self.twirl, Self.dim.limited(to: .light(0.5...1, softness: 0.5))], [PixelSort(low: 0, high: 2, length: 8)],
            [PixelSort(low: 0, high: 2, path: .motion(.grid([SIMD4(0.6, 0.8, 1, 1)], columns: 1), field: motion_field_displacement(1)), length: 8)]
        ] as [[any InlineSurfaceEffect & ComputeEffect]]) func aViewAndATextureShowTheSamePicture(_ effects: [any InlineSurfaceEffect & ComputeEffect]) async throws
    {
        try await Self.expectSamePicture(of: effects)
    }

    @Test(.gpu) func twoMasksOfAChainAndOfAnEffectEachHoldAPictureOfTheirOwn() async throws {
        func mask(_ level: @escaping (Int) -> UInt8) throws -> Following { .picture(.image(try Raster(width: 24, height: 1) { x, _ in SIMD4(repeating: level(x)) }.image())) }
        let (ramp, bars) = (try mask { x in UInt8(11 * x) }, try mask { x in x / 6 % 2 == 0 ? 255 : 0 })
        try await Self.expectSamePicture(of: [Self.dim.limited(to: ramp, mix: 0.5), Self.twirl.limited(to: bars, least: 0.2)])
        try await Self.expectSamePicture(of: [Self.dim.limited(to: ramp).limited(to: bars)])
    }

    @Test(.gpu) func aTileAndAWindowShowTheirPartOfTheWholePicture() async throws {
        let effects: [any InlineSurfaceEffect & ComputeEffect] = [Self.look, Self.dim.limited(to: .linear(start: .leading, end: .trailing), mix: 0.5)]
        let (part, layer) = (CGSize(width: 12, height: 8), CGRect(origin: CGPoint(x: -8, y: -4), size: Self.size))
        func cut(_ whole: Raster<SIMD4<UInt8>>) -> Raster<SIMD4<UInt8>> { Raster(width: 36, height: 24) { x, y in whole[x + 24, y + 12] } }
        let card = try await Self.viewed([])
        let shown = cut(try await Self.textured(effects, over: card))
        try await shown.expect(matches: Self.textured(effects, over: cut(card), layer: layer), within: 6)
        try await shown.expect(matches: Self.viewed(effects, over: cut(card), in: part, layer: layer), within: 6)
    }

    private static func expectSamePicture(of effects: [any InlineSurfaceEffect & ComputeEffect]) async throws {
        let card = try await viewed([])
        let shown = try await viewed(effects)
        #expect(shown.difference(from: card, within: 6).share > 0.1)
        try await shown.expect(matches: textured(effects, over: card), within: 6)
    }
}
