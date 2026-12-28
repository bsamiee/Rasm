internal import Color
internal import CoreGraphics
internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct InterfaceMarkTests {
    private static func drawn(
        _ mark: some DrawnEffect, width: Int, height: Int, contrast: ColorSchemeContrast = .standard, _ content: (_ x: Int, _ y: Int) -> SIMD4<Float>
    ) async throws -> (content: Raster<SIMD4<Float>>, shown: Raster<SIMD4<Float>>) {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let source = try device.texture(.rgba32, width, height, content)
        let output = try device.output(.rgba32, width, height)
        let context = EffectContext(contrast: contrast, destination: .extendedLinearSRGB)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try mark.encode(EffectTextures(source: source, destination: output, session: ComputeEffectSession(device: device)), in: EffectFrame(covering: output, context: context), into: &graph)
        }
        try #require(try await ring.awaitCompletion(ticket).error == nil)
        return try (source.raster(.rgba32), output.raster(.rgba32))
    }

    private static func gray(_ level: Float) -> SIMD4<Float> { SIMD4(level, level, level, 1) }

    // --- [LEGIBILITY]

    @Test(arguments: [(Contrast.text, ColorSchemeContrast.standard, Float(4.5)), (.text, .increased, 7), (.large, .standard, 3)]) func whiteTextKeepsItsContrastFromSnowToNight(
        contrast: Contrast, preference: ColorSchemeContrast, ratio: Float
    ) async throws {
        let (content, shown) = try await Self.drawn(Scrim(text: .white, contrast: contrast), width: 96, height: 24, contrast: preference) { x, y in
            Self.gray(x < 48 ? ((x + y).isMultiple(of: 3) ? 1 : 0.35) : (x == 60 && y == 12 ? 1 : 0.02))
        }
        #expect(shown.values.map { pixel in 1.05 / (pixel.x + 0.05) }.filter { found in found < ratio - 0.002 } == [])
        expectNoDifference(shown[90, 12], content[90, 12])
    }

    // --- [MAGNIFICATION]

    private static func loupe(_ lenses: PixelLoupe.Lens...) -> PixelLoupe { PixelLoupe(lenses: lenses, squares: 1...1, grid: .clear, mark: .clear) }

    @Test func everyPixelUnderALoupeGrowsByTheSameMeasure() async throws {
        let lens = PixelLoupe.Lens(center: .fixed(.center), zoom: 2.5, outline: .bounds)
        let (_, shown) = try await Self.drawn(Self.loupe(lens), width: 40, height: 8) { x, _ in Self.gray(x.isMultiple(of: 2) ? 1 : 0) }
        let pairs = (1..<34).map { first in (first..<(first + 5)).reduce(Float.zero) { light, x in light + shown[x, 4].x } }
        #expect(pairs.filter { light in abs(light - 2.5) > 0.01 } == [])
    }

    @Test func aLoupeBesideAnotherReadsTheContentUnderIt() async throws {
        let near = PixelLoupe.Lens(center: .at(CGPoint(x: 4, y: 8)), zoom: 4, outline: .region(SurfaceRegion(CGRect(x: 0, y: 0, width: 16, height: 16))))
        let far = PixelLoupe.Lens(center: .at(CGPoint(x: 8, y: 8)), zoom: 1, outline: .region(SurfaceRegion(CGRect(x: 16, y: 0, width: 16, height: 16))))
        let (content, shown) = try await Self.drawn(Self.loupe(near, far), width: 32, height: 16) { x, y in SIMD4(Float(x) / 32, Float(y) / 16, Float((x * y) % 5) / 5, 1) }
        let seen = Raster(width: 14, height: 14) { x, y in shown[x + 17, y + 1] }
        let expected = Raster(width: 14, height: 14) { x, y in content[x + 1, y + 1] }
        expectNoDifference(seen.snapped(to: expected, within: 1e-4), expected)
    }

    @Test func aLoupePastTheEdgeOfTheLayerShowsNothingThere() async throws {
        let lens = PixelLoupe.Lens(center: .at(CGPoint(x: 0, y: 8)), zoom: 2, outline: .bounds)
        let (_, shown) = try await Self.drawn(Self.loupe(lens), width: 16, height: 16) { _, _ in Self.gray(1) }
        expectNoDifference((0..<16).map { x in shown[x, 8].w }.map { alpha in (alpha * 100).rounded() / 100 }, [Float](repeating: 0, count: 8) + [Float](repeating: 1, count: 8))
    }

    // --- [HOSTS]

    @MainActor @Test(
        arguments: [
            Scrim(text: .white, spread: 3, softening: 0.5), PixelLoupe(lenses: [.init(center: .at(CGPoint(x: 12, y: 10)), zoom: 3, outline: .region(.ring(center: CGPoint(x: 30, y: 16), radii: 5...14)))]),
            LiquidLevel(level: 0.45, tilt: .degrees(12))
        ] as [any DrawnEffect]) func aViewAndAFrameOfAClipShowTheSameMark(_ mark: any DrawnEffect) async throws
    {
        let size = CGSize(width: 48, height: 32)
        let picture = try CGImage.drawn(width: 48, height: 32, fill: CGColor(srgbRed: 0.9, green: 0.85, blue: 0.7, alpha: 1)) { context in
            context.setFillColor(CGColor(srgbRed: 0.1, green: 0.15, blue: 0.3, alpha: 1))
            stride(from: 0, to: 48, by: 8).forEach { x in context.fill(CGRect(x: x, y: 0, width: 3, height: 32)) }
        }
        let frame = EffectFrame(size: size, context: EffectContext(time: 0.4, destination: .sRGB))
        let pass = mark.inlinePass(in: frame)
        let view = try Offscreen(scale: 1).raster(of: Image(decorative: picture, scale: 1).visualEffect { view, _ in view.applying(pass, isEnabled: true) }, size: size)
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let content = try Raster(picture)
        let source = try device.texture(.rgba8, content.width, content.height) { x, y in content[x, y] }
        let output = try device.output(.rgba8, content.width, content.height)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try mark.encode(EffectTextures(source: source, destination: output, session: ComputeEffectSession(device: device)), in: frame, into: &graph)
        }
        try #require(try await ring.awaitCompletion(ticket).error == nil)
        try view.expect(matches: output.raster(.rgba8), within: 3)
    }
}
