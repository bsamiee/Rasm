internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

enum CrowdedDrawing: String, CaseIterable, Codable {
    case points, colors, spells, lenses, drives

    var limit: Int {
        switch self {
        case .points: Int(effect_background_most_points)
        case .colors: Int(effect_background_most_colors)
        case .spells: Int(shading_weather_most_spells)
        case .lenses: Int(effect_loupe_most_lenses)
        case .drives: 4
        }
    }

    func refusals(holding count: Int) -> [RenderingError.Refusal] {
        let frame = EffectFrame(size: CGSize(width: 100, height: 100))
        return switch self {
        case .points: PointGradient(points: Array(repeating: .init(position: .zero, color: .stated(.red)), count: count)).refusals(in: frame)
        case .colors: Backdrop(effect_background_studio.sweep, colors: Array(repeating: .stated(.red), count: count)).refusals(in: frame)
        case .spells: Storm(Array(repeating: .shower, count: count)).refusals
        case .lenses: PixelLoupe(lenses: Array(repeating: .init(center: .fixed(.center), zoom: 4), count: count)).refusals(in: frame)
        case .drives: PlayedVideo(drives: Array(repeating: .value(0), count: count)).refusals(in: frame)
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectBudgetTests {
    @Test func aParticleOutlineOwnsItsWholeStepAndRemovingItClearsTheProgram() throws {
        let frame = EffectFrame(size: CGSize(width: 100, height: 100))
        var population = Population.rectangles()
        population.sprite.crowding = 1
        let outlined = try population.draw(in: frame).placed(as: effect_population_layer.self, in: frame)
        let header = MemoryLayout<parameter_step>.stride
        let end = header + MemoryLayout<field_instruction>.size
        try #require(outlined.payload.count >= end)
        let stride = outlined.payload.bytes.load(fromByteOffset: 0, as: UInt32.self)
        #expect(outlined.head.sprite.program.count == 1)
        #expect(outlined.head.sprite.crowding == 1)
        #expect(Int(stride) == outlined.payload.count)
        #expect(outlined.payload.count.isMultiple(of: header))
        #expect(outlined.payload.dropFirst(end).allSatisfy { byte in byte == 0 })

        population.sprite = outlined.head.sprite
        population.outline = nil
        population.elements.density.follows = .linear(start: .leading, end: .trailing)
        let disc = try population.draw(in: frame).placed(as: effect_population_layer.self, in: frame)
        #expect(disc.head.sprite.program.count == 0)
        #expect(disc.head.sprite.program.depth == 0)
        #expect(disc.head.sprite.crowding == 0)
        #expect(disc.payload.isEmpty)
    }

    @Test func aHairlineBleedsAcrossTheWiderPixelAxis() throws {
        var ink = BledInk(spread: 4, stroke: 0)
        (ink.ink.share, ink.ink.age) = (3, 1)
        let frame = EffectFrame(bounds: CGRect(x: 0, y: 0, width: 25, height: 50), context: .idle, raster: SIMD2(50, 50))
        let placed = try ink.draw(in: frame).placed(in: frame, passes: 1)
        #expect(placed.placement.spread.x == 3)
        #expect(placed.placement.spread.y == 3)
    }

    @Test func aCountOfACallerStaysWithinWhatEachPixelHasTimeToRead() throws {
        let frame = EffectFrame(size: CGSize(width: 100, height: 100))
        let waves = AuthoredRecord(Warp.Waves(count: .max, cyclesPerSecond: 1).record(at: 0))
        let gradient = PointGradient(points: Array(repeating: .init(position: .zero, color: .stated(.red)), count: 5_000))
        let points = try gradient.draw(in: frame).placed(as: effect_background_points.self, in: frame)
        try #require(waves.bytes.count == MemoryLayout<imaging_warp_waves>.stride)
        #expect(waves.stated(as: imaging_warp_waves.self).count == 64)
        #expect(points.head.points == 256)
        #expect(points.payload.count == 256 * MemoryLayout<effect_background_point>.stride)
        let reads = [1, 16_384].map { side in EffectFrame(size: CGSize(width: side, height: side)).reads() }
        expectNoDifference(reads, [256, 8])
    }

    @Test func spotlightAndStylesKeepEveryRegionOrRefuseTheOutline() throws {
        let frame = EffectFrame(size: CGSize(width: 100, height: 100))
        let limit = Int(effect_layer_most_regions)
        let regions = (0..<limit).map { index in effect_layer_region(CGRect(x: 10 * index, y: 0, width: 8, height: 8), radius: 2) }
        let light = Spotlight(outline: .joined(regions, flow: 0)).draw(in: frame)
        let layer = LayerBody(outline: .joined(regions, flow: 10), surface: nil).draw(in: frame)
        let spotlight = try light.placed(as: effect_spotlight.self, in: frame)
        let styles = try unsafe layer.placed(as: effect_layer_styles.self, in: frame).head
        #expect(Int(spotlight.head.shape.regions) == limit)
        #expect(spotlight.payload.count == regions.count * MemoryLayout<effect_layer_region>.stride)
        let placed = unsafe Int(styles.body.regions)
        #expect(placed == limit)
        let excess = LayerOutline.joined(regions + [effect_layer_region(.zero)], flow: 0)
        let refused = [Spotlight(outline: excess).draw(in: frame), LayerBody(outline: excess, surface: nil).draw(in: frame)]
        refused.forEach { draw in #expect(draw.refusals.contains { refusal in refusal.place == "outline.figures" }) }
    }

    @Test(arguments: CrowdedDrawing.allCases) func workPastALimitIsRefusedByNameInPlaceOfCutShort(drawing: CrowdedDrawing) {
        let limit = drawing.limit
        expectNoDifference(drawing.refusals(holding: limit).map(\.description), [])
        let refusals = drawing.refusals(holding: limit + 1)
        expectNoDifference(refusals.map(\.reason), [.outside(0...Double(limit))])
        expectNoDifference(refusals.map(\.place), ["\(drawing)"])
        expectNoDifference(refusals.map(\.value), [Double(limit + 1)])
    }

    @Test(arguments: [1.0, 0.5]) func theSamplingBudgetLeavesAuthoredLengthsInTheirOwnUnits(scale: Double) throws {
        let frame = EffectFrame(size: CGSize(width: 200, height: 100), budget: EffectBudget(sampleScale: scale))
        let blur = try Blur(radius: 8, across: 13).draw(in: frame).placed(as: imaging_blur.self, in: frame).head
        let motion = try MotionBlur(travel: 24).draw(in: frame).placed(as: imaging_path_blur.self, in: frame).head
        let brush = try Kuwahara(radius: 2.5).draw(in: frame).placed(as: imaging_kuwahara.self, in: frame).head
        let thickness = try unsafe LayerBody.clearGlass.draw(in: frame).placed(as: effect_layer_body.self, in: frame).head.backing.thickness
        let deband = try Debanding(radius: .share(0.125)).draw(in: frame).placed(as: imaging_deband.self, in: frame).head
        let glitch = try BlockGlitch().draw(in: frame).placed(as: imaging_glitch_settings.self, in: frame).head
        #expect(blur.radius.x == 8)
        #expect(blur.radius.y == 13)
        #expect(motion.travel.x == 24)
        #expect(brush.radius == 0.025)
        #expect(thickness == 6)
        #expect(deband.radius == 12.5)
        #expect(glitch.blocks.spacing == 0.035)
    }
}
