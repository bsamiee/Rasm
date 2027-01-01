internal import EffectsLayout
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct RegionSheetTests {
    private static let window = CGRect(x: 12, y: 12, width: 40, height: 40)
    private let canvas = CGRect(origin: .zero, size: .square(64))
    private let fill = LayerBody(surface: nil, styles: [.fill(.stated(.red))])

    private func drawn(_ sheet: RegionSheet) async throws -> Raster<SIMD4<Float16>> {
        try await Renderer.shared(for: GPU.current.device).offscreen.drawn(.rgba16, Int(canvas.width), Int(canvas.height)) { output, graph throws(RenderingError) in
            let frame = EffectFrame(covering: output, context: EffectContext(destination: .extendedLinearSRGB))
            try sheet.encode(EffectTextures(destination: output, session: ComputeEffectSession(device: output.device)), in: frame, into: &graph)
        }
    }

    private static func border(_ look: effect_layer_line = .solid, side: Float = 0, thickness: CGFloat = 4, around region: effect_layer_region = .init(Self.window)) -> RegionGroup {
        RegionGroup(region, layer: LayerBody(surface: nil, styles: [.stroke(RegionLine(look, thickness: thickness, side: side), color: .white)]))
    }

    @Test(arguments: [(-1, -4...0), (0, -2...2), (1, 0...4)] as [(Float, ClosedRange<Float>)]) func aLineCoversItsSideOfTheOutlineAndNothingElse(side: Float, outward: ClosedRange<Float>) async throws
    {
        let image = try await drawn(.init(groups: [Self.border(side: side)]))
        let frame = Self.window
        let wrong = (0..<image.width).filter { x in
            let away = abs(Float(x) + 0.5 - Float(frame.midX)) - Float(frame.width) / 2
            let (depth, alpha) = (min(away - outward.lowerBound, outward.upperBound - away), image[x, Int(frame.midY)].w)
            return depth > 1 && alpha < 0.96 || depth < -1 && alpha > 0
        }
        #expect(wrong.isEmpty)
    }

    @Test(arguments: [
        Self.border(), Self.border(side: -1, around: effect_layer_region(Self.window, radius: 16)),
        Self.border(.glowPreset, thickness: 1, around: effect_layer_region(Self.window, radius: 12, smoothness: 0))
    ]) func theMiddleABorderLeavesOutIsEmpty(border: RegionGroup) async throws {
        var whole = border
        whole.layer.styles.append(.fill(.clear))
        #expect(border.opening(in: .idle) > 0)
        #expect(whole.opening(in: .idle) < 0)
        let (framed, full) = try await (drawn(.init(groups: [border])), drawn(.init(groups: [whole])))
        try framed.expect(matches: full, within: 0)
    }

    @Test func eachCornerKeepsItsOwnRadius() async throws {
        let region = effect_layer_region(canvas, radii: .init(bottomLeading: 28))
        let image = try await drawn(.init(groups: [RegionGroup(region, layer: fill)]))
        #expect(image[2, 61].w == 0)
        #expect([image[61, 61], image[2, 2], image[61, 2]].allSatisfy { pixel in pixel.w > 0.99 })
    }

    @Test(arguments: [(CGFloat(0), false), (12, true)]) func onlyRegionsThatRunTogetherFillTheirGap(flow: CGFloat, isFilled: Bool) async throws {
        let regions = [16, 34].map { x in effect_layer_region(CGRect(x: x, y: 24, width: 14, height: 16), radius: 2) }
        let image = try await drawn(.init(groups: [RegionGroup(regions, flow: flow, layer: fill)]))
        #expect((image[32, 32].w > 0) == isFilled)
        #expect(image[22, 32].w > 0.99)
        #expect(image[42, 32].w > 0.99)
    }

    @Test(arguments: [(Angle.zero, SIMD2(60, 32), SIMD2(3, 32)), (.degrees(90), SIMD2(32, 60), SIMD2(32, 3)), (.degrees(225), SIMD2(3, 3), SIMD2(60, 60))]) func aWashGrowsTowardItsSide(
        angle: Angle, near: SIMD2<Int>, far: SIMD2<Int>
    ) async throws {
        let wash = LayerBody(surface: nil, styles: [.stroke(.wash(toward: angle), color: .white)])
        let image = try await drawn(.init(groups: [RegionGroup(effect_layer_region(canvas), layer: wash)]))
        #expect(image[near.x, near.y].w > 0.98)
        #expect(image[far.x, far.y].w < 0.02)
        #expect(abs(image[32, 32].w - 0.5) < 0.05)
    }

    @Test func aFilledRegionIsOpaqueForAPersonWhoAskedForLessTransparency() async throws {
        let groups = [LayerBody(surface: nil, styles: [.fill(.stated(.red), opacity: 0.5)]), LayerBody()].map { layer in RegionGroup(effect_layer_region(Self.window), layer: layer) }
        let image = try await drawn(RegionSheet(groups: groups).withoutTransparency)
        #expect(image[32, 32].w > 0.99)
    }
}
