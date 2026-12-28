internal import CoreGraphics
internal import CustomDump
internal import EffectsLayout
internal import Foundation
internal import Imaging
internal import ImagingLayout
internal import SwiftUI
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct LensTests {
    private static let frame = EffectFrame(size: CGSize(width: 240, height: 160))

    private static func rows<Row: BitwiseCopyable>(_: Row.Type = Row.self, count: Int, from start: Int, of draw: EffectDraw) -> [Row] {
        unsafe draw.record.withUnsafeBytes { bytes in unsafe (0..<count).map { index in unsafe bytes.loadUnaligned(fromByteOffset: start + index * MemoryLayout<Row>.stride, as: Row.self) } }
    }

    // --- [FOCUS]

    @Test(arguments: [0, 0.25, 0.6, 1] as [Float]) func keyframesPullAFocusAsTheLensDoes(share: Float) {
        let near = Lens_focus(focal_length: 0.05, f_number: 1.4, sensor_height: 0.024, distance: 0.6, tilt: .zero, curvature: 0)
        let far = Lens_focus(focal_length: 0.085, f_number: 8, sensor_height: 0.036, distance: 40, tilt: SIMD2(0.1, -0.05), curvature: 0.2)
        var way = far.animatableData - near.animatableData
        way.scale(by: Double(share))
        var pulled = near
        pulled.animatableData += way
        let expected = lens_pulled(near, far, share)
        #expect(abs(pulled.distance / expected.distance - 1) < 1e-4)
        #expect(abs(pulled.focal_length / expected.focal_length - 1) < 1e-4)
        #expect(abs(pulled.f_number / expected.f_number - 1) < 1e-4)
        #expect(simd_distance(SIMD4(pulled.sensor_height, pulled.tilt.x, pulled.tilt.y, pulled.curvature), SIMD4(expected.sensor_height, expected.tilt.x, expected.tilt.y, expected.curvature)) < 1e-6)
    }

    // --- [STAR]

    @Test(arguments: [(Lens_pupil(blades: 6, roundness: 0), 6), (Lens_pupil(blades: 7, roundness: 0), 14), (Lens_pupil(blades: 6, roundness: 0, skew: .radians(0.03), play: 0.06, seed: 3), 12)])
    func aStarSpreadsItsWholeShareOverTheSpikesOfItsBlades(pupil: Lens_pupil, spikes: Int) {
        var star = Diffraction(share: 0.4)
        star.look.iris = pupil.iris
        let draw = star.draw(in: Self.frame)
        let record = Self.rows(imaging_diffraction_view.self, count: 1, from: 0, of: draw)[0]
        let rays = Self.rows(SIMD4<Float>.self, count: Int(record.rays), from: 16 + 16 * Int(record.taps), of: draw)
        expectNoDifference(rays.count, spikes)
        #expect(abs(rays.map(\.z).reduce(0, +) - 0.4) < 1e-5)
    }

    // --- [LAMPS]

    @Test func eachLampShowsItsOwnBladesAndElements() {
        var look = ImageFlare()
        (look.flare.lens.pupil, look.elements) = (Lens_pupil(blades: 9), [imaging_flare_element(.streak, size: 1)])
        let draw = LensFlare(lamps: [.init(position: .fixed(.center)), .init(position: .at(.zero), look: look), .init(position: .fixed(.top))]).draw(in: Self.frame)
        let head = Self.rows(effect_flare.self, count: 1, from: 0, of: draw)[0]
        let lamps = Self.rows(effect_flare_lamp.self, count: Int(head.lamps), from: 16 + 16 * Int(head.colors), of: draw)
        let shared = UInt32(ImageFlare.classic.elements.count)
        expectNoDifference(lamps.map(\.first), [0, shared, 0])
        expectNoDifference(lamps.map(\.flare.elements), [shared, 1, shared])
        expectNoDifference(lamps.map(\.flare.lens.pupil.iris.blades), [6, 9, 6])
        #expect(lamps.allSatisfy { lamp in lamp.flare.lens.pupil.iris.circumradius > 1 })
    }
}
