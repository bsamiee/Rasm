internal import Color
internal import CoreGraphics
internal import CoreImage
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

// --- [FIXTURES] ------------------------------------------------------------------------

enum EffectRecipe: String, CaseIterable, Codable {
    case blur, fillAtHalfInfluence, fillMultiplied, fillWithinABox, fillOfTheLightHalfOfAWarp, grade, warp, sort, sortAlongMotion

    func effects() throws(RenderingError) -> [any InlineSurfaceEffect & ComputeEffect] {
        let black = Grade([try .fill(.black)])
        let twirl = Warp.Radial.twirl.limited(to: .linear(start: .leading, end: .trailing))
        return switch self {
        case .blur: [Blur(radius: 5)]
        case .fillAtHalfInfluence: [black.limited(mix: 0.5)]
        case .fillMultiplied: [Grade([try .fill(PerceptualColor(gamut: .sRGB, encoded: SIMD3(repeating: 0.5)), mode: .multiply)]).limited(mix: 0.5)]
        case .fillWithinABox: [black.limited(to: .roundedRectangle(center: .center, halfExtent: CGSize(width: 0.25, height: 0.25), radius: 0.2, feather: 0))]
        case .fillOfTheLightHalfOfAWarp: [twirl, black.limited(to: .light(0.5...1, softness: 0.5))]
        case .grade:
            [
                Grade([
                    .exposure(stops: 0, .varying(\.stops, following: Following(.ramp(from: .zero, to: SIMD3(1, 1, 0)), at: [.init(0, -1), .init(1, 1)]))),
                    .curves(master: [SIMD3(0, 0, 0.5), SIMD3(0.5, 0.5, 1.5), SIMD3(1, 1, 0.5)]),
                    try .selective(turns: 0.1, within: .canvas.keyed(near: PerceptualColor(gamut: .sRGB, linear: SIMD3(0.8, 0.2, 0.01)), hue: 0.2)), .vignette()
                ])
            ]
        case .warp: [twirl]
        case .sort: [PixelSort(low: 0, high: 2, length: 8)]
        case .sortAlongMotion: [PixelSort(low: 0, high: 2, path: .motion(.grid([SIMD4(0.6, 0.8, 1, 1)], columns: 1), field: shading_motion_field_displacement(1)), length: 8)]
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct EffectAgreementTests {
    private static let size = CGSize(width: 24, height: 16)
    private static let scale: CGFloat = 3
    private static let context = EffectContext(pixelLength: 1 / scale, destination: .sRGB)

    @MainActor private static func viewed(_ effects: [any InlineSurfaceEffect & ComputeEffect]) throws -> Raster<SIMD4<UInt8>> {
        let colors = [Color(.sRGB, red: 0.9, green: 0.5, blue: 0.1), Color(.sRGB, red: 0.1, green: 0.3, blue: 0.8)]
        let card = LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing).overlay { Rectangle().fill(.white).padding(4) }
        let passes = EffectChain.buildArray(effects.map { effect in EffectChain.buildExpression(effect) }).inlinePasses(in: EffectFrame(size: size, context: context))
        let drawn = passes.reduce(AnyView(card)) { view, pass in AnyView(view.visualEffect { content, _ in content.applying(pass, isEnabled: true) }) }
        return try Offscreen(scale: scale).raster(of: drawn, size: size)
    }

    @MainActor @Test(arguments: [false, true]) func aDrawingKeepsItsHighlightsAndStaysInsideItsCell(isPacked: Bool) async throws {
        let bright = FieldPicture.made(
            DrawnPicture.drawing(.init(1)) { context, size in
                let area = CGRect(x: 0, y: 0, width: 3 * size.width, height: size.height)
                context.fill(Path(area), with: .color(Color(.sRGBLinear, red: 1.5, green: 0, blue: 0)))
            })
        let clear = FieldPicture.made(DrawnPicture.drawing(.init(2)) { _, _ in })
        let packed = try PackedPictures(isPacked ? [bright, clear] : [bright], in: EffectFrame(size: CGSize(width: 4, height: 4)))
        let renderer = ImageRenderer(content: try #require(packed.image))
        renderer.colorMode = .extendedLinear
        renderer.allowedDynamicRange = nil
        let image = CIImage(cgImage: try #require(renderer.cgImage))
        let context = CIContext(options: [.workingFormat: CIFormat.RGBAf.rawValue])
        let values = try await context.floatPixels(of: image, in: image.extent, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let actual = Raster(width: Int(image.extent.width), height: Int(image.extent.height), values: values)
        let expected = Raster<SIMD4<Float>>(width: isPacked ? 10 : 4, height: 4) { x, _ in x < 4 ? SIMD4(1.5, 0, 0, 1) : .zero }
        try actual.expect(matches: expected, within: 0.005)
    }

    @Test(arguments: EffectRecipe.allCases) func aViewAndATextureShowTheSamePicture(_ recipe: EffectRecipe) async throws {
        let effects = try recipe.effects()
        let card = try await Self.viewed([])
        let shown = try await Self.viewed(effects)
        #expect(shown.difference(from: card, within: 6).share > 0.1)
        let source = try GPU.current.device.texture(.rgba8, card)
        try await shown.expect(matches: ImageEffectChain(effects).drawn(over: source, as: .rgba8, context: Self.context), within: 6)
    }
}
