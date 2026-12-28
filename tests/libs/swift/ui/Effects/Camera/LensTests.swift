internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import ImagingLayout
internal import SwiftUI
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct LensTests {
    @Test(arguments: [
        (imaging_lens_pupil(blades: 6, roundness: 0), 6), (imaging_lens_pupil(blades: 7, roundness: 0), 14),
        (imaging_lens_pupil(blades: 6, roundness: 0, skew: .radians(0.03), play: 0.06, seed: 3), 12)
    ]) func aStarSpreadsItsWholeShareOverTheSpikesOfItsBlades(pupil: imaging_lens_pupil, spikes: Int) {
        var star = Diffraction(share: 0.4)
        star.look.iris = pupil.iris
        let record = star.draw(in: EffectFrame(size: CGSize(width: 240, height: 160))).record
        let rays = unsafe record.withUnsafeBytes { bytes in
            let head = unsafe bytes.loadUnaligned(as: imaging_diffraction_view.self)
            return unsafe (0..<Int(head.rays)).map { ray in unsafe bytes.loadUnaligned(fromByteOffset: 16 * (1 + Int(head.profiles * head.taps) + ray), as: SIMD4<Float>.self) }
        }
        expectNoDifference(rays.count, spikes)
        #expect(abs(rays.map(\.z).reduce(0, +) - 0.4) < 1e-5)
    }
}
