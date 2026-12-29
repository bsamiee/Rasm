internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct EffectBudgetTests {
    private static func field<Record: BitwiseCopyable>(_ field: KeyPath<Record, UInt32>, in record: Data) -> UInt32 {
        unsafe record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self)[keyPath: field] }
    }

    private static func field<Record: BitwiseCopyable>(_ field: KeyPath<Record, UInt32>, of effect: some DrawnEffect) -> UInt32 {
        Self.field(field, in: effect.draw(in: EffectFrame(size: CGSize(width: 100, height: 100))).authored.bytes)
    }

    @Test func aCountOfACallerStaysWithinWhatEachPixelHasTimeToRead() {
        let regions = (0..<5_000).map { index in effect_layer_region(CGRect(x: 10 * index, y: 0, width: 8, height: 8), radius: 2) }
        let counts: [UInt32] = unsafe [
            Self.field(\imaging_warp_waves.count, in: AuthoredRecord(Warp.Waves(count: .max, cyclesPerSecond: 1).record(at: 0)).bytes),
            Self.field(\effect_spotlight.shape.regions, of: Spotlight(outline: .joined(regions, flow: 0))),
            Self.field(\effect_layer_body.regions, of: LayerBody(outline: .joined(regions, flow: 10), surface: nil)),
            Self.field(\effect_background_points.points, of: PointGradient(points: regions.map { _ in .init(position: .zero, color: .stated(.red)) }))
        ]
        #expect(counts == [64, 256, 256, 256])
        let reads = [1, 16_384].map { side in EffectFrame(size: CGSize(width: side, height: side)).reads() }
        expectNoDifference(reads, [256, 8])
    }

    @Test func anEffectKeepsItsLengthsOnBattery() {
        func expectKept<Record: BitwiseCopyable>(_ effect: some DrawnEffect, _: Record.Type, _ location: SourceLocation = #Testing::sourceLocation) {
            let records = [1, 0.5].map { share in
                let drawn = effect.draw(in: EffectFrame(size: CGSize(width: 100, height: 100), budget: EffectBudget(sampleScale: share)))
                return String(customDumping: unsafe drawn.authored.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) })
            }
            #expect(records[0] == records[1], sourceLocation: location)
        }
        expectKept(Blur(), imaging_blur.self)
        expectKept(MotionBlur(travel: 24), imaging_path_blur.self)
        expectKept(Kuwahara(), imaging_kuwahara.self)
        expectKept(LayerBody.clearGlass, shading_surface_properties.self)
        expectKept(Debanding(), imaging_deband.self)
        expectKept(BlockGlitch(), imaging_glitch_settings.self)
    }
}
