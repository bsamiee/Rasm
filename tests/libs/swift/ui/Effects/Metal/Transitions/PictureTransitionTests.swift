internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

struct Wipe: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let transition: PictureTransition<FlatGeometry>

    init(_ name: String, _ transition: PictureTransition<FlatGeometry>, from center: SIMD2<Float> = SIMD2(repeating: 0.5), winding: Float? = nil) {
        testDescription = name
        self.transition = transition.with { sharp in
            sharp.scene.fronts.0.duration = 0
            (sharp.scene.wipe.center, sharp.scene.wipe.winding) = (center, winding ?? transition.scene.wipe.winding)
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct PictureTransitionTests {

    // --- [WIPES]

    @Test func aWipeAlongADirectionReplacesTheRowsItHasPassedAndMovesNoPixel() async throws {
        let device = try GPU.current.device
        let texel = { (blue: UInt8) in { (x: Int, y: Int) in SIMD4(UInt8(40 * x), UInt8(30 * y), blue, 255) } }
        let (leaving, arriving) = (try device.texture(.rgba8, 5, 8, texel(0)), try device.texture(.rgba8, 5, 8, texel(200)))
        let front = 2
        let downward = Wipe("down", .linearWipe.with { wipe in wipe.scene.wipe.angle = .pi / 2 }).transition
        let drawn = try await downward.drawn(from: leaving, to: arriving, at: (Double(front) + 0.5) / 8, as: .rgba8)
        try drawn.expect(matches: Raster(width: 5, height: 8) { x, y in y == front ? drawn[x, y] : texel(y < front ? 200 : 0)(x, y) }, within: 1)
        #expect((0..<5).allSatisfy { x in 1..<200 ~= drawn[x, front].z })
    }

    @Test(arguments: [(0.25, [255, 0, 0, 0]), (0.5, [255, 255, 0, 0]), (0.75, [255, 255, 255, 0])] as [(Double, [UInt8])]) func aClockTurnsFromTheTopThroughTheRight(
        _ progress: Double, _ quarters: [UInt8]
    ) async throws {
        let device = try GPU.current.device
        let (black, white) = (try device.texture(.rgba8, 16, 16) { _, _ in SIMD4(0, 0, 0, 255) }, try device.texture(.rgba8, 16, 16) { _, _ in SIMD4(255, 255, 255, 255) })
        let drawn = try await PictureTransition<FlatGeometry>.clockWipe.drawn(from: black, to: white, at: progress, as: .rgba8)
        expectNoDifference([(12, 3), (12, 12), (3, 12), (3, 3)].map { x, y in drawn[x, y].x }, quarters)
    }

    @Test(arguments: [
        Wipe("line", .linearWipe), Wipe("circle", .irisWipe), Wipe("clock from a corner", .clockWipe, from: SIMD2(0, 0)), Wipe("clock from an edge", .clockWipe, from: SIMD2(0, 0.5)),
        Wipe("clock turning back from a corner", .clockWipe, from: SIMD2(1, 1), winding: -1)
    ]) func aWipeTakesItsWholeTime(_ wipe: Wipe) async throws {
        let device = try GPU.current.device
        let (black, gray) = (try device.texture(.rgba8, 24, 16) { _, _ in SIMD4(0, 0, 0, 255) }, try device.texture(.rgba8, 24, 16) { _, _ in SIMD4(128, 128, 128, 255) })
        let early = try await wipe.transition.drawn(from: black, to: gray, at: 0.08, as: .rgba8)
        let late = try await wipe.transition.drawn(from: black, to: gray, at: 0.92, as: .rgba8)
        let unfinished = [early, late].map { drawn in drawn.values.count { pixel in pixel.x != 128 } }
        #expect(early.values.contains { pixel in pixel.x > 0 })
        #expect(unfinished[1] > 0)
        #expect(unfinished[1] < unfinished[0])
    }

    @Test func aRefractingWipeLeavesTheClearPartsOfBothPicturesClear() async throws {
        let gap = 16..<20
        let card = try GPU.current.device.texture(.rgba8, 32, 8) { x, _ in gap.contains(x) ? .zero : SIMD4<UInt8>(repeating: 255) }
        let wipe = PictureTransition<FlatGeometry>.meniscus.with { wipe in
            wipe.scene.wipe.roughness = 0
            (wipe.scene.fronts.0.refraction, wipe.scene.fronts.1.refraction) = (0.75, -0.75)
            (wipe.scene.fronts.0.ahead, wipe.scene.fronts.1.ahead, wipe.scene.fronts.1.behind) = (0.2, 0.2, 0.2)
        }
        let drawn = try await wipe.drawn(from: card, to: card, at: 0.5, as: .rgba8)
        #expect(gap.allSatisfy { column in drawn[column, 4] == .zero })
    }

    // --- [BLENDS]

    @Test(arguments: [(0, SIMD4(0.1084, 0, 0, 0.502)), (0.5, SIMD4(0.0542, 0, 0.5, 0.751)), (1, SIMD4(0, 0, 1, 1))] as [(Double, SIMD4<Float>)]) func reducedMotionBlendsTheTwoPicturesInLinearLight(
        _ progress: Double, _ expected: SIMD4<Float>
    ) async throws {
        let device = try GPU.current.device
        let red = try device.texture(.rgba8sRGB, 1, 1) { _, _ in SIMD4<UInt8>(128, 0, 0, 128) }
        let blue = try device.texture(.rgba8sRGB, 1, 1) { _, _ in SIMD4<UInt8>(0, 0, 255, 255) }
        let drawn = try await PictureTransition<FlatGeometry>.burn.drawn(
            from: red, to: blue, at: progress, as: .rgba32, pixels: (.init(space: .sRGB, alpha: .straight), nil, .init(space: .extendedLinearSRGB)), budget: .reduced)
        expectNoDifference(drawn[0, 0].snapped(to: expected, within: 0.002), expected)
    }

    @Test(arguments: [true, false]) func aFoldedPanelReflectsTheColorOfItsLight(_ isRed: Bool) async throws {
        let source = try GPU.current.device.texture(.rgba8, 8, 8) { _, _ in SIMD4<UInt8>(64, 64, 64, 255) }
        let color = Color(.sRGBLinear, red: isRed ? 1 : 0, green: 0, blue: isRed ? 0 : 1)
        let screen = PictureTransition<effect_transition_panels>.foldingScreen.with { screen in
            (screen.geometry.count, screen.scene.camera.perspective, screen.scene.stock.thickness, screen.scene.light.ambient) = (1, 0, 0, 0)
            screen.light = .init(direction: SIMD3(1, 0, 1), intensity: 3, color: color)
        }
        let pixels = metal_pixel_encoding(space: .extendedLinearSRGB)
        let drawn = try await screen.drawn(from: source, at: 0.5, as: .rgba32, pixels: (pixels, nil, pixels))
        #expect(isRed ? drawn[4, 4].x > drawn[4, 4].z : drawn[4, 4].z > drawn[4, 4].x)
        expectNoDifference(SIMD2(drawn[4, 4].w, drawn[0, 4].w).snapped(to: SIMD2(1, 0), within: 1e-5), SIMD2(1, 0))
    }

    @Test func aMorphAsksForTheMotionItFollows() async throws {
        let picture = try GPU.current.device.texture(.rgba8, 8, 8) { _, _ in SIMD4<UInt8>(64, 64, 64, 255) }
        await #expect(throws: RenderingError.unmet(.requiredInput)) { _ = try await PictureTransition<effect_transition_morph>.motionMorph.drawn(from: picture, to: picture, at: 0.5, as: .rgba8) }
    }

    // --- [VIEWS]

    @MainActor @Test(arguments: [Wipe("line", .linearWipe), Wipe("clock", .clockWipe), Wipe("clock turning back", .clockWipe, winding: -1), Wipe("grid", .closingGrid)])
    func swappedViewsFillTheirFrameTogether(_ wipe: Wipe) throws {
        let size = CGSize(width: 40, height: 24)
        let stage = TransitionStage(progress: 0.5, frame: EffectFrame(size: size))
        let drawn = try [TransitionStage.Share.leaving, .arriving].map { share in
            let pass = wipe.transition.layer(in: stage, share: share)
            return try Offscreen().raster(of: Color.white.visualEffect { view, _ in view.applying(pass, isEnabled: true) }, size: size).values
        }
        #expect(zip(drawn[0], drawn[1]).allSatisfy { leaving, arriving in abs(Int(leaving.w) + Int(arriving.w) - 255) <= 2 })
    }
}
