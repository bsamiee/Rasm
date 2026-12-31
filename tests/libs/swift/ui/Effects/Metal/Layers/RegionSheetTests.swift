internal import EffectsLayout
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

extension RegionSheet {
    fileprivate func drawn() async throws -> Raster<SIMD4<Float16>> {
        try await GPU.current.device.drawn(.rgba16, 64, 64) { output, graph throws(RenderingError) in
            let frame = EffectFrame(covering: output, context: EffectContext(destination: .extendedLinearSRGB))
            try encode(EffectTextures(destination: output, session: ComputeEffectSession(device: output.device)), in: frame, into: &graph)
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct RegionSheetTests {
    private static let window = effect_layer_region(CGRect(x: 12, y: 12, width: 40, height: 40))

    private static func border(_ look: effect_layer_line = .solid, side: Float = 0, thickness: CGFloat = 4, around region: effect_layer_region = Self.window) -> RegionGroup {
        RegionGroup(region, layer: LayerBody(surface: nil, styles: [.stroke(RegionLine(look, thickness: thickness, side: side), color: .white)]))
    }

    @Test(arguments: [(-1, -4...0), (0, -2...2), (1, 0...4)] as [(Float, ClosedRange<Float>)]) func aLineCoversItsSideOfTheOutlineAndNothingElse(side: Float, outward: ClosedRange<Float>) async throws
    {
        let image = try await RegionSheet(groups: [Self.border(side: side)]).drawn()
        let wrong = (0..<64).filter { x in
            let away = abs(Float(x) + 0.5 - 32) - 20
            let (depth, alpha) = (min(away - outward.lowerBound, outward.upperBound - away), image[x, 32].w)
            return depth > 1 && alpha < 0.96 || depth < -1 && alpha > 0
        }
        #expect(wrong.isEmpty)
    }

    @Test(arguments: [
        Self.border(), Self.border(side: -1, around: effect_layer_region(Self.window.frame, radius: 16)),
        Self.border(.glowPreset, thickness: 1, around: effect_layer_region(Self.window.frame, radius: 12, smoothness: 0))
    ]) func theMiddleABorderLeavesOutIsEmpty(border: RegionGroup) async throws {
        var whole = border
        whole.layer.styles.append(.fill(.clear))
        #expect(border.opening(in: .idle) > 0)
        #expect(whole.opening(in: .idle) < 0)
        let (framed, full) = (try await RegionSheet(groups: [border]).drawn(), try await RegionSheet(groups: [whole]).drawn())
        try framed.expect(matches: full, within: 0)
    }

    @Test func eachCornerKeepsItsOwnRadius() async throws {
        let region = effect_layer_region(CGRect(x: 0, y: 0, width: 64, height: 64), radii: .init(bottomLeading: 28))
        let image = try await RegionSheet(groups: [RegionGroup(region, layer: LayerBody(surface: nil, styles: [.fill(.stated(.red))]))]).drawn()
        #expect(image[2, 61].w == 0)
        #expect([image[61, 61], image[2, 2], image[61, 2]].allSatisfy { pixel in pixel.w > 0.99 })
    }

    @Test(arguments: [(CGFloat(0), false), (12, true)]) func onlyRegionsThatRunTogetherFillTheirGap(flow: CGFloat, isFilled: Bool) async throws {
        let regions = [16, 34].map { x in effect_layer_region(CGRect(x: x, y: 24, width: 14, height: 16), radius: 2) }
        let image = try await RegionSheet(groups: [RegionGroup(regions, flow: flow, layer: LayerBody(surface: nil, styles: [.fill(.stated(.red))]))]).drawn()
        #expect((image[32, 32].w > 0) == isFilled)
        #expect(image[22, 32].w > 0.99)
        #expect(image[42, 32].w > 0.99)
    }

    @Test(arguments: [(Angle.zero, SIMD2(60, 32), SIMD2(3, 32)), (.degrees(90), SIMD2(32, 60), SIMD2(32, 3)), (.degrees(225), SIMD2(3, 3), SIMD2(60, 60))]) func aWashGrowsTowardItsSide(
        angle: Angle, near: SIMD2<Int>, far: SIMD2<Int>
    ) async throws {
        let whole = effect_layer_region(CGRect(x: 0, y: 0, width: 64, height: 64))
        let image = try await RegionSheet(groups: [RegionGroup(whole, layer: LayerBody(surface: nil, styles: [.stroke(.wash(toward: angle), color: .white)]))]).drawn()
        #expect(image[near.x, near.y].w > 0.98)
        #expect(image[far.x, far.y].w < 0.02)
        #expect(abs(image[32, 32].w - 0.5) < 0.05)
    }

    @Test func aFilledRegionIsOpaqueForAPersonWhoAskedForLessTransparency() async throws {
        let groups = [LayerBody(surface: nil, styles: [.fill(.stated(.red), opacity: 0.5)]), LayerBody()].map { layer in RegionGroup(Self.window, layer: layer) }
        let image = try await RegionSheet(groups: groups).withoutTransparency.drawn()
        #expect(image[32, 32].w > 0.99)
    }
}
