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
            Int(Warp.Waves(count: .max, rate: 1).record(at: 0).count),
            Int(Self.field(\shader_spotlight.regions, of: InterfaceEffect.Spotlight(regions: regions))),
            Int(Self.field(\effect_layer_styles.regions, of: LayerBody(outline: .joined(regions, flow: 10), surface: nil))),
            Int(Self.field(\shader_color_field.points, of: PointGradient(points: regions.map { _ in .init(position: .zero, color: .red) })))
        ]
        #expect(counts.filter { count in !(1...256).contains(count) } == [])
        #expect([1, 16_384].map { side in EffectFrame(size: CGSize(width: side, height: side)).reads() } == [256, 8])
        #expect(throws: RenderingError.unmet(.capacity(255, limit: 64))) { try FinishingEffect.Stipple(dotCount: 10, radius: 1...2, rounds: 255, ink: .black, paper: .white).validate() }
    }

    @Test func anEffectKeepsItsLengthsOnBattery() {
        func expectKept<Record: BitwiseCopyable>(_ effect: some DrawnEffect, _: Record.Type, _ location: SourceLocation = #Testing::sourceLocation) {
            let records = [1, 0.5].map { share in
                let drawn = effect.draw(in: EffectFrame(size: CGSize(width: 100, height: 100), budget: EffectBudget(sampleScale: share)))
                return String(customDumping: unsafe drawn.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) })
            }
            #expect(records[0] == records[1], sourceLocation: location)
        }
        expectKept(BlurEffect.Gaussian(), shader_field_blur.self)
        expectKept(BlurEffect.Backdrop(), shader_backdrop_blur.self)
        expectKept(OpticsEffect.VelocityMotionBlur(), shader_directional_blur.self)
        expectKept(LightingEffect.LayerStyles(stroke: .init(width: 4)), shader_layer_styles.self)
        expectKept(FinishingEffect.Deband(), Deband.self)
        expectKept(MediaEffect.BlockGlitch(), Glitch.self)
    }
}
