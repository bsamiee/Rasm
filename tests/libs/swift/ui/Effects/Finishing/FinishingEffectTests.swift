internal import CoreGraphics
internal import CustomDump
internal import ImagingLayout
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct FinishingEffectTests {
    @Test(arguments: [(1, 0), (2, 0.5), (4, 1), (16, 1)] as [(Float, Float)]) func aGainMapFollowsWhatTheDisplayCanShowNow(_ headroom: Float, _ weight: Float) throws {
        let map = FinishingEffect.GainMap(image: Image(systemName: "sun.max"), minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4)
        let drawn = map.draw(in: CGSize(width: 100, height: 100), context: EffectContext(headroom: headroom), budget: .full)
        expectNoDifference(unsafe drawn.record.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Gain_decode.self).weight }, weight)
    }
}
