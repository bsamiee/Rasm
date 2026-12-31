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
        let weights: [Float] = [false, true].map { isHDRBase in
            let map = GainMap(image: .image(Image(systemName: "sun.max")), minimumLogGain: .zero, maximumLogGain: SIMD3(repeating: 2), headroom: 1...4, isHDRBase: isHDRBase)
            let drawn = map.draw(in: EffectFrame(size: CGSize(width: 100, height: 100), context: EffectContext(headroom: headroom)))
            return unsafe drawn.authored.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: imaging_gain_map.self).weight }
        }
        expectNoDifference(weights, [weight, 1 - weight])
    }
}
