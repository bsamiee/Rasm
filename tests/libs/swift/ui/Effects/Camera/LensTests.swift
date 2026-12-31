internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import ImagingLayout
internal import Rendering
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct LensTests {
    @Test(arguments: [
        (imaging_lens_pupil(blades: 6, roundness: 0), 6), (imaging_lens_pupil(blades: 7, roundness: 0), 14),
        (imaging_lens_pupil(blades: 6, roundness: 0, skew: .radians(0.03), play: 0.06, seed: 3), 12)
    ]) func aStarSpreadsItsWholeShareOverTheSpikesOfItsBlades(pupil: imaging_lens_pupil, spikes: Int) throws {
        var star = Diffraction(share: 0.4)
        star.look.iris = pupil.iris
        let frame = EffectFrame(size: CGSize(width: 240, height: 160))
        let (head, payload) = try star.draw(in: frame).placed(as: imaging_diffraction_view.self, in: frame)
        let stride = MemoryLayout<SIMD4<Float>>.stride
        try #require(Int(head.rays) == spikes)
        try #require(payload.count.isMultiple(of: stride))
        let profiles = UInt64(head.profiles) * UInt64(head.taps)
        try #require(UInt64(payload.count / stride) == profiles + UInt64(head.rays))
        let rays = (0..<spikes).map { ray in payload.bytes.load(fromByteOffset: (Int(profiles) + ray) * stride, as: SIMD4<Float>.self) }
        let share: Float = rays.reduce(0) { sum, ray in sum + ray.z }
        #expect(abs(share - 0.4) < 1e-5)
    }
}
