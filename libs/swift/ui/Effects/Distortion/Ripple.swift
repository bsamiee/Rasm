public import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension WarpEffect {
    @MemberwiseInit(.public) public struct Ripple: DrawnEffect, FiniteSurfaceEffect {
        @MemberwiseInit(.public) public struct Style: Hashable, Sendable {
            public static let water = Self()
            public static let subtle = Self(amplitude: 4, wavelength: 44, speed: 520, trail: 88, damping: 2.1, highlight: 0.03)
            public static let shockwave = Self(amplitude: 14, wavelength: 110, speed: 800, trail: 220, damping: 2, highlight: 0.18)

            public var amplitude: CGFloat = 8
            public var wavelength: CGFloat = 78
            public var speed: CGFloat = 240
            public var trail: CGFloat = 67
            public var damping: Double = 0.9
            public var highlight: CGFloat = 0.25
            public var threshold: CGFloat = 1 / 256
        }

        @MemberwiseInit(.public) public struct Wave: Hashable, Sendable {
            public var style: Style = .water
            public var origin: CGPoint = .zero
            public var startTime: TimeInterval = 0
        }

        public var waves: [Wave] = [Wave()]
        public var movesOutline: Bool = false

        public var drivers: EffectDriver { waves.isEmpty ? [] : .clock }

        internal func animationWindows(in size: CGSize, budget _: EffectBudget) -> [Range<Double>]? { waves.compactMap { wave in wave.lifetime(in: size) } }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let scale = Float(budget.sampleScale)
            let live = waves.filter { wave in wave.lifetime(in: size)?.contains(context.time) == true }.suffix(RippleRecord.maximumWaveCount)
            let records = live.map { wave in wave.record(at: context.time, scale: scale) }
            let reach: CGFloat = records.reduce(0) { total, wave in total + CGFloat(abs(wave.amplitude)) }
            let record = RippleRecord(count: UInt32(records.count), pinned: movesOutline ? 0 : 1)
            return records.isEmpty ? .unchanged : EffectDraw(WarpFunction.ripple, record, payload: Data(elements: records), reach: CGSize(width: reach, height: reach))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == WarpEffect.Ripple { public static var ripple: Self { Self() } }

extension WarpEffect.Ripple.Wave {
    private var decay: Double { 1 / max(Double(style.trail), .leastNormalMagnitude) }

    internal func offset(by margin: CGFloat) -> Self { Self(style: style, origin: CGPoint(x: origin.x + margin, y: origin.y + margin), startTime: startTime) }

    internal func lifetime(in size: CGSize) -> Range<Double>? {
        let far = Double(hypot(max(origin.x, size.width - origin.x), max(origin.y, size.height - origin.y)))
        let levels = log(Double(abs(style.amplitude) / style.threshold))
        let passed: Double = (levels + far * decay) / (style.damping + Double(style.speed) * decay)
        let end = startTime + min(levels / style.damping, passed)
        return startTime.isFinite && far.isFinite && end.isFinite && end > startTime ? startTime..<end : nil
    }

    internal func record(at time: Double, scale: Float) -> RippleWaveRecord {
        let elapsed = time - startTime
        let attenuation = Float(exp(-elapsed * style.damping))
        let crest = Float(min(max(style.highlight, 0), 1)) * attenuation
        let turn: CGFloat = 2 * .pi / max(style.wavelength, .leastNormalMagnitude)
        return RippleWaveRecord(
            origin: SIMD2(Float(origin.x), Float(origin.y)), elapsed: Float(elapsed), crest: crest, amplitude: Float(style.amplitude) * scale * attenuation, frequency: Float(turn),
            speed: Float(max(style.speed, 0)), decay: Float(decay))
    }
}
