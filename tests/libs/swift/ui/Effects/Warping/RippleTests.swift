internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct RippleTests {
    @Test(arguments: [WarpEffect.Ripple.Style.water, .shockwave, .init(damping: 0)]) func aRippleEndsWhenItHasLeftTheView(_ style: WarpEffect.Ripple.Style) throws {
        let size = CGSize(width: 320, height: 200)
        let wave = WarpEffect.Ripple.Wave(style: style, origin: CGPoint(x: size.width / 2, y: size.height / 2), startTime: 2)
        let window = try #require(WarpEffect.Ripple(waves: [wave]).animationWindows(in: size, budget: .full)?.first)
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

    @Test(arguments: [WarpEffect.Ripple.Style(wavelength: 0), .init(threshold: 0), .init(wavelength: -4, trail: 0, threshold: -1)]) func aRippleOfNoLengthOrLimitStillEndsAndDraws(
        _ style: WarpEffect.Ripple.Style
    ) throws {
        let wave = WarpEffect.Ripple.Wave(style: style, origin: CGPoint(x: 160, y: 100))
        let window = try #require(wave.lifetime(in: CGSize(width: 320, height: 200)))
        let record = wave.record(at: 0.1)
        #expect(window.upperBound < 60)
        #expect(record.frequency.isFinite && record.amplitude.isFinite)
    }
}
