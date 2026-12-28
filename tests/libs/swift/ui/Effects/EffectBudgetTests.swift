internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
internal import Rendering
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectBudgetTests {
    private static func field<Record: BitwiseCopyable>(_ field: KeyPath<Record, UInt32>, of effect: some DrawnEffect) -> UInt32 {
        let drawn = effect.draw(in: EffectFrame(size: CGSize(width: 100, height: 100)))
        return unsafe drawn.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self)[keyPath: field] }
    }

    @Test func aCountOfACallerStaysWithinWhatEachPixelHasTimeToRead() {
        let regions = (0..<5_000).map { index in SurfaceRegion(CGRect(x: 10 * index, y: 0, width: 8, height: 8), radius: 2) }
        let counts = [
            Int(Warp.Waves(count: .max, cyclesPerSecond: 1).record(at: 0).count), Int(Self.field(\effect_spotlight.regions, of: Spotlight(outline: .joined(regions, flow: 0)))),
            Int(Self.field(\effect_layer_body.regions, of: LayerBody(outline: .joined(regions, flow: 10), surface: nil))),
            Int(Self.field(\effect_background_points.points, of: PointGradient(points: regions.map { _ in .init(position: .zero, color: .stated(.red)) })))
        ]
        #expect(counts.filter { count in !(1...256).contains(count) } == [])
        #expect([1, 16_384].map { side in EffectFrame(size: CGSize(width: side, height: side)).reads() } == [256, 8])
    }

    @Test func aWindowOntoALargeLayerReadsAsALayerOfItsOwnSizeAndAnExportReadsMost() {
        let window = CGRect(x: 0, y: 0, width: 800, height: 500)
        let large = CGRect(x: -2_000, y: -1_000, width: 6_016, height: 4_016)
        #expect(EffectFrame(bounds: large, canvas: window).reads() == EffectFrame(size: window.size).reads())
        #expect(EffectFrame(size: large.size, budget: .export).reads() == EffectBudget.readsPerPixel.upperBound)
    }

    @Test func anEffectKeepsItsLengthsOnBattery() {
        func expectKept<Record: BitwiseCopyable>(_ effect: some DrawnEffect, _: Record.Type, _ location: SourceLocation = #Testing::sourceLocation) {
            let records = [1, 0.5].map { share in
                let drawn = effect.draw(in: EffectFrame(size: CGSize(width: 100, height: 100), budget: EffectBudget(sampleScale: share)))
                return String(customDumping: unsafe drawn.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) })
            }
            #expect(records[0] == records[1], sourceLocation: location)
        }
        expectKept(Blur(), imaging_blur.self)
        expectKept(MotionBlur(travel: 24), imaging_path_blur.self)
        expectKept(Kuwahara(), imaging_kuwahara.self)
        expectKept(LayerBody.clearGlass, metal_surface_properties.self)
        expectKept(Debanding(), Deband.self)
        expectKept(BlockGlitch(), Glitch.self)
    }
}
