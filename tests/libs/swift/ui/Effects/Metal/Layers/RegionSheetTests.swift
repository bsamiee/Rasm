import Color
import EffectsLayout
import Fixtures
@unsafe @preconcurrency import Metal
import Rendering
import SwiftUI
import TestSupport
import Testing
import simd

@testable import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct RegionSheetTests {
    private static let window = SurfaceRegion(CGRect(x: 12, y: 12, width: 40, height: 40))

    private static func border(_ look: effect_layer_line = .solid, side: Float = 0, thickness: CGFloat = 4, colors: ColorGradient? = nil, around region: SurfaceRegion = Self.window) -> RegionGroup {
        var line = look
        line.side = side
        return RegionGroup(region, style: RegionStyle(styles: [.stroke(RegionLine(line, thickness: thickness, colors: colors), color: .white)]))
    }

    @Test(arguments: [(-1, -4...0), (0, -2...2), (1, 0...4)] as [(Float, ClosedRange<Float>)]) func aLineCoversItsSideOfTheOutlineAndNothingElse(side: Float, outward: ClosedRange<Float>) async throws {
        let image = try await RegionSheet(groups: [Self.border(side: side)]).drawn()
        let covered = (0..<32).filter { x in image[x, 32].w > 0.5 }
        #expect(covered == (0..<32).filter { x in outward.contains(12 - Float(x) - 0.5) })
    }

    @Test(
        arguments: [
            Self.border(), Self.border(side: -1, around: SurfaceRegion(Self.window.frame, radius: 16)), Self.border(.glow, thickness: 1, around: SurfaceRegion(Self.window.frame, radius: 12, smoothness: 0))
        ]) func theMiddleABorderLeavesOutIsEmpty(border: RegionGroup) async throws
    {
        var whole = border
        whole.style.styles.append(.fill(.clear))
        let regions = unsafe border.body.lowered(in: EffectFrame(size: border.frame.size)).edge.regions
        #expect(border.opening(around: regions) > 0)
        #expect(whole.opening(around: regions) < 0)
        let (framed, full) = (try await RegionSheet(groups: [border]).drawn(), try await RegionSheet(groups: [whole]).drawn())
        #expect(zip(framed.values, full.values).allSatisfy { left, right in left == right })
    }

    @Test func aGradientColorsALineThatStandsStill() async throws {
        let colors = ColorGradient(colors: [SIMD3(1, 0, 0), SIMD3(0, 1, 0)].map { color in PerceptualColor(gamut: .sRGB, linear: color) })
        let image = try await RegionSheet(groups: [Self.border(.ring, thickness: 8, colors: colors)]).drawn()
        let (edge, middle) = (image[8, 32], image[12, 32])
        #expect(edge.x > 4 * abs(edge.y))
        #expect(middle.y > middle.x)
    }

    @Test func joinedRegionsLookTheSameInAnyOrder() async throws {
        let regions = [CGRect(x: 6, y: 20, width: 16, height: 20), CGRect(x: 26, y: 12, width: 14, height: 24), CGRect(x: 44, y: 26, width: 14, height: 16)].map { frame in SurfaceRegion(frame, radius: 5) }
        let colors: [EffectColor] = [.stated(.red), .stated(.green), .stated(.blue)]
        let orders = [[0, 1, 2], [2, 0, 1], [1, 2, 0]]
        let groups = orders.map { order in RegionGroup(order.map { place in regions[place] }, flow: 16, style: RegionStyle(styles: [.fill(regions: order.map { place in colors[place] })])) }
        let images = [try await RegionSheet(groups: [groups[0]]).drawn(), try await RegionSheet(groups: [groups[1]]).drawn(), try await RegionSheet(groups: [groups[2]]).drawn()]
        #expect(images[0][24, 26].w > 0)
        images.dropFirst().forEach { image in #expect(image.farthest(from: images[0]) < 0.004) }
    }

    @Test func everyGroupOfASheetReadsItsOwnRows() async throws {
        let colors = ColorGradient(colors: [SIMD3(1, 1, 0), SIMD3(0, 0, 1)].map { color in PerceptualColor(gamut: .sRGB, linear: color) })
        let groups = [
            RegionGroup(SurfaceRegion(CGRect(x: 4, y: 4, width: 20, height: 20), radius: 6), style: RegionStyle(styles: [.fill(.stated(.red))])),
            Self.border(.ring, side: -1, colors: colors, around: SurfaceRegion(CGRect(x: 36, y: 4, width: 24, height: 24), radius: 8)),
            RegionGroup(
                [CGRect(x: 4, y: 40, width: 12, height: 16), CGRect(x: 20, y: 40, width: 12, height: 16)].map { frame in SurfaceRegion(frame) }, flow: 12,
                style: RegionStyle(styles: [.fill(regions: [.stated(.green), .white])])),
            RegionGroup(.ring(center: CGPoint(x: 48, y: 48), radii: 6...12, arc: .init(middle: .zero, width: .degrees(120))), style: RegionStyle(styles: [.fill(.stated(.blue))]))
        ]
        let together = try await RegionSheet(groups: groups).drawn()
        let apart = [
            try await RegionSheet(groups: [groups[0]]).drawn(), try await RegionSheet(groups: [groups[1]]).drawn(), try await RegionSheet(groups: [groups[2]]).drawn(),
            try await RegionSheet(groups: [groups[3]]).drawn()
        ]
        let summed = together.values.indices.map { index in apart.reduce(SIMD4<Float16>.zero) { held, image in held + image.values[index] } }
        #expect(apart.allSatisfy { image in image.values.contains { pixel in pixel.w > 0.9 } })
        #expect(Raster(width: together.width, height: together.height, values: summed).farthest(from: together) < 0.004)
    }

    @Test func aPictureFillsItsOutlineAlone() async throws {
        let picture = try GPU.current.device.texture(.rgba16, 40, 40) { x, _ in x < 20 ? SIMD4<Float16>(1, 0, 0, 1) : SIMD4(0, 0, 1, 1) }
        let image = try await RegionSheet(groups: [RegionGroup(SurfaceRegion(Self.window.frame, radius: 14), style: RegionStyle(), picture: .texture(picture))]).drawn()
        #expect(image[20, 32] == SIMD4(1, 0, 0, 1))
        #expect(image[44, 32] == SIMD4(0, 0, 1, 1))
        #expect([image[12, 12], image[51, 12], image[12, 51], image[51, 51], image[4, 32]].allSatisfy { pixel in pixel == .zero })
    }

    @Test func everyGroupShowsItsOwnPictureHoweverManyThereAre() async throws {
        let device = try GPU.current.device
        let places = (0..<100).map { index in (shade: Float16(index + 1) / 128, corner: SIMD2(6 * (index % 10), 6 * (index / 10))) }
        let groups = try places.map { shade, corner in
            let picture = try device.texture(.rgba16, 2, 2) { _, _ in SIMD4<Float16>(shade, 0, 0, 1) }
            return RegionGroup(SurfaceRegion(CGRect(x: corner.x, y: corner.y, width: 4, height: 4)), style: RegionStyle(), picture: .texture(picture))
        }
        let image = try await RegionSheet(groups: groups).drawn()
        #expect(places.allSatisfy { shade, corner in abs(image[corner.x + 2, corner.y + 2].x - shade) < 0.001 })
    }

    @Test(arguments: [(0, SIMD4(1, 0, 0, 1)), (1, SIMD4(0, 0, 1, 1))] as [(Double, SIMD4<Float16>)]) func aChangingPictureStartsAsItsFirstAndEndsAsItsSecondWithinItsPart(
        progress: Double, color: SIMD4<Float16>
    ) async throws {
        let device = try GPU.current.device
        let first = try device.texture(.rgba16, 8, 8) { _, _ in SIMD4<Float16>(1, 0, 0, 1) }
        let second = try device.texture(.rgba16, 8, 8) { _, _ in SIMD4<Float16>(0, 0, 1, 1) }
        let change = RegionPicture.change(
            PictureTransition<FlatGeometry>.burn, from: .texture(first), to: .texture(second), progress: progress, within: CGRect(x: 16, y: 16, width: 32, height: 32))
        let image = try await RegionSheet(groups: [RegionGroup(SurfaceRegion(CGRect(x: 0, y: 0, width: 64, height: 64)), style: RegionStyle(), picture: change)]).drawn()
        #expect(simd_distance(SIMD4<Float>(image[32, 32]), SIMD4<Float>(color)) < 0.01)
        #expect([image[8, 32], image[56, 32], image[32, 8], image[32, 56]].allSatisfy { pixel in pixel == .zero })
    }

    @Test func glassOverADrawnSheetShowsTheGroupsBeneathIt() async throws {
        let half = RegionGroup(SurfaceRegion(CGRect(x: 0, y: 0, width: 20, height: 40)), style: RegionStyle(styles: [.fill(.stated(.red))]))
        let glass = LayerSurface(material: .glass(dispersion: 0), backing: LayerBacking(thickness: 0), lighting: LayerLighting(lamps: [], room: LayerRoom(intensity: 0)))
        let image = try await RegionSheet(groups: [RegionGroup(Self.window, style: RegionStyle(surface: glass), picture: .sheet([half]))]).drawn()
        #expect(image[20, 32].x > 0.8)
        #expect(image[44, 32].x < 0.05)
    }

    @Test func aPartOfASheetIsThatPartOfTheWhole() async throws {
        let sheet = RegionSheet(groups: [Self.border(.glow, thickness: 2), RegionGroup(Self.window, style: RegionStyle(styles: [.fill(.stated(.red))]))])
        let part = CGRect(x: 8, y: 4, width: 20, height: 40)
        let (whole, cut) = (try await sheet.drawn(), try await sheet.drawn(showing: part))
        #expect((0..<40).allSatisfy { y in (0..<20).allSatisfy { x in simd_distance(SIMD4<Float>(cut[x, y]), SIMD4<Float>(whole[x + 8, y + 4])) < 0.001 } })
    }

    @Test func aSheetWithoutGroupsIsClear() async throws {
        let image = try await RegionSheet(groups: []).drawn()
        #expect(image.values.allSatisfy { pixel in pixel == .zero })
    }

    @Test func aSheetWithASourceIsDrawnOverIt() async throws {
        let source = try GPU.current.device.texture(.rgba16, 64, 64) { _, _ in SIMD4<Float16>(0, 1, 0, 1) }
        let image = try await RegionSheet(groups: [Self.border()]).drawn(over: source)
        #expect(image[32, 32] == SIMD4(0, 1, 0, 1))
        #expect(simd_distance(SIMD4<Float>(image[12, 32]), .one) < 0.01)
    }

    // --- [LOOKS]

    @Test func eachCornerKeepsItsOwnRadius() async throws {
        let region = SurfaceRegion(CGRect(x: 0, y: 0, width: 64, height: 64), radii: .init(bottomLeading: 28))
        let image = try await RegionSheet(groups: [RegionGroup(region, style: RegionStyle(styles: [.fill(.stated(.red))]))]).drawn()
        #expect(image[2, 61].w == 0)
        #expect([image[61, 61], image[2, 2], image[61, 2]].allSatisfy { pixel in pixel.w > 0.99 })
    }

    @Test(arguments: [(CGFloat(0), false), (12, true)]) func onlyRegionsThatRunTogetherFillTheirGap(flow: CGFloat, isFilled: Bool) async throws {
        let regions = [16, 34].map { x in SurfaceRegion(CGRect(x: x, y: 24, width: 14, height: 16), radius: 2) }
        let image = try await RegionSheet(groups: [RegionGroup(regions, flow: flow, style: RegionStyle(styles: [.fill(.stated(.red))]))]).drawn()
        #expect((image[32, 32].w > 0) == isFilled)
        #expect(image[22, 32].w > 0.99 && image[42, 32].w > 0.99)
    }

    @Test(arguments: [(Angle.zero, SIMD2(60, 32), SIMD2(3, 32)), (.degrees(90), SIMD2(32, 60), SIMD2(32, 3)), (.degrees(225), SIMD2(3, 3), SIMD2(60, 60))]) func aWashGrowsTowardItsSide(
        angle: Angle, near: SIMD2<Int>, far: SIMD2<Int>
    ) async throws {
        let whole = SurfaceRegion(CGRect(x: 0, y: 0, width: 64, height: 64))
        let image = try await RegionSheet(groups: [RegionGroup(whole, style: RegionStyle(styles: [.stroke(.wash(toward: angle), color: .white)]))]).drawn()
        #expect(image[near.x, near.y].w > 0.98)
        #expect(image[far.x, far.y].w < 0.02)
        #expect(abs(image[32, 32].w - 0.5) < 0.05)
    }

    @Test func wavesRepeatAcrossTheirRegion() async throws {
        let whole = SurfaceRegion(CGRect(x: 0, y: 0, width: 64, height: 64))
        let image = try await RegionSheet(groups: [RegionGroup(whole, style: RegionStyle(styles: [.stroke(.waves(4, toward: .zero), color: .white)]))]).drawn()
        let row = (0..<64).map { x in Float(image[x, 32].w) }
        #expect((0..<48).allSatisfy { x in abs(row[x] - row[x + 16]) < 0.01 })
        #expect((row.max() ?? 0) - (row.min() ?? 1) > 0.9)
    }

    @Test func anEdgeLitFromOneSideIsBrightestThere() async throws {
        let line = RegionLine.lit(from: .zero, shade: 0.25, thickness: 4, side: -1)
        let image = try await RegionSheet(groups: [RegionGroup(Self.window, style: RegionStyle(styles: [.stroke(line, color: .white)]))]).drawn()
        #expect(image[50, 32].w > 0.98)
        #expect(abs(image[13, 32].w - 0.25) < 0.02)
    }

    @Test func withoutTransparencyAFilledRegionCoversWhatLiesUnderItAndLosesItsGlass() async throws {
        let source = try GPU.current.device.texture(.rgba16, 64, 64) { _, _ in SIMD4<Float16>(0, 1, 0, 1) }
        let groups = [RegionStyle(styles: [.fill(.stated(.red), opacity: 0.5)]), RegionStyle(surface: LayerSurface())].map { style in RegionGroup(Self.window, style: style) }
        let solid = RegionSheet(groups: groups).withoutTransparency
        #expect(solid.groups.map { group in group.style.surface == nil } == [true, true])
        let image = try await solid.drawn(over: source)
        let bare = try await solid.drawn()
        #expect(bare[32, 32].w > 0.99)
        #expect(simd_distance(SIMD4<Float>(image[32, 32]), SIMD4<Float>(bare[32, 32])) < 0.01)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RegionSheet {
    fileprivate func drawn(over source: (any MTLTexture)? = nil, showing part: CGRect? = nil) async throws -> Raster<SIMD4<Float16>> {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device, depth: .double)
        let target = try device.output(.rgba16, source?.width ?? part.map { part in Int(part.width) } ?? 64, source?.height ?? part.map { part in Int(part.height) } ?? 64)
        let context = EffectContext(destination: .extendedLinearSRGB)
        let frame = part.map { part in EffectFrame(bounds: CGRect(x: 0, y: 0, width: 64, height: 64), context: context, canvas: part) } ?? EffectFrame(covering: target, context: context)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            try encode(EffectTextures(source: source, destination: target, session: ComputeEffectSession(device: device)), in: frame, into: &graph)
        }
        try #require(try await ring.awaitCompletion(ticket).error == nil)
        return try target.raster(.rgba16)
    }
}

extension Raster<SIMD4<Float16>> {
    fileprivate func farthest(from other: Self) -> Float { zip(values, other.values).reduce(0) { held, pair in max(held, simd_reduce_max(abs(SIMD4<Float>(pair.0) - SIMD4<Float>(pair.1)))) } }
}
