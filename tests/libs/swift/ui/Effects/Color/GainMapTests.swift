internal import CoreGraphics
internal import CustomDump
internal import ImagingLayout
internal import Rendering
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct GainMapTests {
    @Test(arguments: [(1, 0), (2, 0.5), (4, 1), (16, 1)] as [(Float, Float)]) func aGainMapFollowsWhatTheDisplayCanShowNow(_ headroom: Float, _ weight: Float) throws {
        let frame = EffectFrame(size: CGSize(width: 100, height: 100), context: EffectContext(headroom: headroom))
        let weights: [Float] = try [false, true].map { isHDRBase in
            let map = GainMap(image: .image(Image(systemName: "sun.max")), minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, isHDRBase: isHDRBase)
            let placed = try map.draw(in: frame).placed(as: imaging_gain_map.self, in: frame)
            #expect(placed.head.applied == 1)
            return placed.head.weight
        }
        expectNoDifference(weights, [weight, 1 - weight])
    }
}
