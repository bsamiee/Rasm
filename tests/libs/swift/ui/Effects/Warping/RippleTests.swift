internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import ImagingLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct RippleTests {
    @Test(arguments: [Ripple.Style.water, .shockwave, .init(damping: 0)]) func aRippleEndsWhenItHasLeftTheView(_ style: Ripple.Style) throws {
        let size = CGSize(width: 320, height: 200)
        let wave = Ripple.Wave(style: style, origin: CGPoint(x: size.width / 2, y: size.height / 2), startTime: 2)
        let window = try #require(Ripple(waves: [wave]).animationWindows(in: EffectFrame(size: size))?.first)
        func strongest(after elapsed: Double) -> Double {
            let front = Double(style.speed) * elapsed
            let farthest = hypot(Double(size.width), Double(size.height)) / 2
            let behind = max(0, front - farthest)
            return Double(style.amplitude) * exp(-elapsed * style.damping - behind / Double(style.trail))
        }
        let duration: Double = window.upperBound - window.lowerBound
        expectNoDifference(window.lowerBound, wave.startTime)
        #expect(strongest(after: duration - 0.1) > Double(style.threshold))
        #expect(strongest(after: duration + 0.1) < Double(style.threshold))
    }

    @Test(arguments: [Ripple.Style(wavelength: 0), .init(threshold: 0), .init(wavelength: -4, trail: 0, threshold: -1)]) func aRippleOfNoLengthOrLimitStillEndsAndDraws(_ style: Ripple.Style) throws {
        let wave = Ripple.Wave(style: style, origin: CGPoint(x: 160, y: 100))
        let window = try #require(wave.lifetime(in: CGSize(width: 320, height: 200)))
        let record = wave.record(at: 0.1, over: SIMD2(320, 200))
        #expect(window.upperBound < 60)
        #expect(record.frequency.isFinite)
        #expect(record.amplitude.isFinite)
    }

    @Test func aRippleWithoutATrailDiesAwayAsFastAsItsRecordHolds() { expectNoDifference(Ripple.Wave(style: .init(trail: 0)).record(at: 0.1, over: SIMD2(320, 200)).decay, 100_000) }
}
