internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageTransitionTests {

    // --- [WIPES]

    @Test func aWipeAlongADirectionReplacesTheRowsItHasPassedAndMovesNoPixel() async throws {
        let device = try GPU.current.device
        let texel = { (blue: UInt8) in { (x: Int, y: Int) in SIMD4(UInt8(40 * x), UInt8(30 * y), blue, 255) } }
        let (leaving, arriving) = (try device.texture(.rgba8, 5, 8, texel(0)), try device.texture(.rgba8, 5, 8, texel(200)))
        let drawn = try await ImageTransition.MapWipe(map: .direction(.degrees(90)), softness: 0).drawn(from: leaving, to: arriving, at: 0.25, as: .rgba8)
        try drawn.expect(matches: Raster(width: 5, height: 8) { x, y in texel(y < 2 ? 200 : 0)(x, y) }, within: 1)
    }

    @Test(arguments: [(0.25, [255, 0, 0, 0]), (0.5, [255, 255, 0, 0]), (0.75, [255, 255, 255, 0])] as [(CGFloat, [UInt8])]) func aClockTurnsFromTheTopThroughTheRight(
        _ progress: CGFloat, _ quarters: [UInt8]
    ) async throws {
        let device = try GPU.current.device
        let (black, white) = (try device.texture(.rgba8, 16, 16) { _, _ in SIMD4(0, 0, 0, 255) }, try device.texture(.rgba8, 16, 16) { _, _ in SIMD4(255, 255, 255, 255) })
        let drawn = try await ImageTransition.MapWipe(map: .clock(), softness: 0).drawn(from: black, to: white, at: progress, as: .rgba8)
        expectNoDifference([(12, 3), (12, 12), (3, 12), (3, 3)].map { x, y in drawn[x, y].x }, quarters)
    }

    @Test(
        arguments: [
            ImageTransition.LiquidWipe(feather: .fraction(0)), ImageTransition.LiquidWipe(amplitude: 2, feather: .fraction(0)), ImageTransition.MapWipe(map: .clock(center: .topLeading), softness: 0),
            ImageTransition.MapWipe(map: .clock(center: .leading), softness: 0), ImageTransition.RadialSweep(feather: 0, center: .bottomTrailing)
        ] as [any PairedTransition]) func aWipeTakesItsWholeTime(_ wipe: any PairedTransition) async throws
    {
        let device = try GPU.current.device
        let (black, gray) = (try device.texture(.rgba8, 24, 16) { _, _ in SIMD4(0, 0, 0, 255) }, try device.texture(.rgba8, 24, 16) { _, _ in SIMD4(128, 128, 128, 255) })
        let (early, late) = (try await wipe.drawn(from: black, to: gray, at: 0.08, as: .rgba8), try await wipe.drawn(from: black, to: gray, at: 0.92, as: .rgba8))
        let unfinished = [early, late].map { drawn in drawn.values.count { pixel in pixel.x != 128 } }
        #expect(early.values.contains { pixel in pixel.x > 0 })
        #expect(unfinished[1] > 0)
        #expect(unfinished[1] < unfinished[0])
    }

    @Test func aRefractingWipeLeavesTheClearPartsOfBothPicturesClear() async throws {
        let gap = 16..<20
        let card = try GPU.current.device.texture(.rgba8, 32, 8) { x, _ in gap.contains(x) ? .zero : SIMD4<UInt8>(repeating: 255) }
        let wipe = ImageTransition.LiquidWipe(amplitude: 0, refraction: 6, feather: .fraction(0), meniscus: .fraction(0.25))
        let drawn = try await wipe.drawn(from: card, to: card, at: 0.5, as: .rgba8)
        #expect(gap.allSatisfy { column in drawn[column, 4] == .zero })
    }

    // --- [BLENDS]

    @Test(arguments: [(CGFloat.zero, SIMD4<Float>(0.1084, 0, 0, 0.502)), (0.5, SIMD4(0.0542, 0, 0.5, 0.751)), (1, SIMD4(0, 0, 1, 1))]) func reducedMotionBlendsTheTwoPicturesInLinearLight(
        _ progress: CGFloat, _ expected: SIMD4<Float>
    ) async throws {
        let device = try GPU.current.device
        let red = try device.texture(.rgba8sRGB, 1, 1) { _, _ in SIMD4<UInt8>(128, 0, 0, 128) }
        let blue = try device.texture(.rgba8sRGB, 1, 1) { _, _ in SIMD4<UInt8>(0, 0, 255, 255) }
        let drawn = try await ImageTransition.MapWipe(map: .noise()).drawn(
            from: red, to: blue, at: progress, as: .rgba32, pixels: (.init(space: .sRGB, alpha: .straight), nil, .init(space: .extendedLinearSRGB)), budget: .reduced)
        expectNoDifference(drawn[0, 0].snapped(to: expected, within: 0.002), expected)
    }

    @Test(arguments: [true, false]) func aFoldedPanelReflectsTheColorOfItsLight(_ isRed: Bool) async throws {
        let source = try GPU.current.device.texture(.rgba8, 8, 8) { _, _ in SIMD4<UInt8>(64, 64, 64, 255) }
        let light = Color(.sRGBLinear, red: isRed ? 1 : 0, green: 0, blue: isRed ? 0 : 1)
        let material = ImageTransition.Material(light: .init(direction: SIMD3(1, 0, 1), intensity: 3, color: light))
        let pixels = metal_pixel_encoding(space: .extendedLinearSRGB)
        let drawn = try await ImageTransition.PanelFold(folds: 1, depth: 0, shade: 1, material: material).drawn(from: source, at: 0.5, as: .rgba32, pixels: (pixels, nil, pixels))
        #expect(isRed ? drawn[4, 4].x > drawn[4, 4].z : drawn[4, 4].z > drawn[4, 4].x)
        expectNoDifference([drawn[4, 4].w, drawn[0, 4].w], [1, 0])
    }

    // --- [VIEWS]

    @MainActor
    @Test(
        arguments: [
            ImageTransition.MapWipe(map: .direction(.zero), softness: 0), ImageTransition.MapWipe(map: .clock()), ImageTransition.GeometricGrid(feather: 0), ImageTransition.RadialSweep(feather: 0)
        ] as [any PairedTransition]) func swappedViewsFillTheirFrameTogether(_ transition: any PairedTransition) throws
    {
        let size = CGSize(width: 40, height: 24)
        let drawn = try [TransitionStage.Share.leaving, .arriving].map { share in
            let pass = transition.layer(at: 0.5, in: size, share: share, context: .idle, budget: .full)
            return try Offscreen().raster(of: Color.white.visualEffect { view, _ in view.applying(pass, isEnabled: true) }, size: size).values
        }
        #expect(zip(drawn[0], drawn[1]).allSatisfy { leaving, arriving in abs(Int(leaving.w) + Int(arriving.w) - 255) <= 2 })
    }
}
