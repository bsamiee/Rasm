public import CoreGraphics
internal import EffectsLayout
internal import Encoding
public import Foundation
internal import ImagingLayout
internal import MemberwiseInit
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Ripple: WarpStep, FiniteSurfaceEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Style: Hashable, Sendable {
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

    @DefaultedCodable @MemberwiseInit(.public) public struct Wave: Hashable, Sendable {
        public var style: Style = .water
        public var origin: CGPoint = .zero
        public var startTime: TimeInterval = 0
    }

    public var waves: [Wave] = [Wave()]
    public var movesOutline: Bool = false

    public var drivers: EffectDriver { waves.isEmpty ? [] : .clock }

    public func maps(in frame: EffectFrame) -> [WarpMap] {
        let records = records(in: frame)
        return records.isEmpty ? [] : [WarpMap(records)]
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let records = records(in: frame)
        let height: Float = records.reduce(0) { total, wave in total + abs(wave.held.amplitude) }
        let record = effect_ripples(count: UInt32(records.count), pinned: movesOutline ? 0 : 1)
        return records.isEmpty ? .unchanged : EffectDraw(record, payload: RecordRows(records), reach: .square(height * frame.bounds.size.extent.min()))
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { refusals(of: draws(in: frame)) }
    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try reach(of: draws(in: frame), in: frame) }
    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try encode(draws(in: frame), textures, in: frame, into: &graph) }

    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { waves.compactMap { wave in wave.lifetime(in: frame.bounds.size) } }

    private func records(in frame: EffectFrame) -> [imaging_warp_ripple] {
        waves.lazy.filter { wave in wave.lifetime(in: frame.bounds.size)?.contains(frame.context.time) == true }.suffix(Int(imaging_warp_most_rows)).map { wave in
            wave.record(at: frame.context.time, over: frame.bounds.size.extent)
        }
    }
}

extension Ripple.Wave {
    func lifetime(in size: CGSize) -> Range<Double>? {
        let far = Double(hypot(max(origin.x, size.width - origin.x), max(origin.y, size.height - origin.y)))
        let levels = log(Double(abs(style.amplitude))) - log(max(Double(Float.ulpOfOne), Double(style.threshold)))
        let side = Double(min(size.width, size.height))
        let fall = decay(over: side) / side
        let rate = style.damping + max(0, Double(style.speed)) * fall
        let passed = rate > 0 ? (levels + far * fall) / rate : .infinity
        let faded = style.damping > 0 ? levels / style.damping : .infinity
        let end = startTime + min(faded, passed)
        return startTime.isFinite && far.isFinite && side > 0 && levels.isFinite && levels > 0 && style.damping >= 0 && end > startTime ? startTime..<end : nil
    }

    func record(at time: Double, over extent: SIMD2<Float>) -> imaging_warp_ripple {
        let side = extent.min()
        let elapsed = time - startTime
        let attenuation = Float(exp(-elapsed * style.damping))
        let crest = Float(style.highlight) * attenuation
        let turn: CGFloat = 2 * .pi / max(1, style.wavelength)
        return imaging_warp_ripple(
            center: SIMD2(Float(origin.x), Float(origin.y)) / extent, age: Float(elapsed), amplitude: -Float(style.amplitude) * attenuation / side, frequency: Float(turn) * side,
            speed: Float(style.speed) / side, decay: Float(decay(over: Double(side))), light: crest)
    }

    private func decay(over side: Double) -> Double { imaging_warp_ripple.held(style.trail > 0 ? side / Double(style.trail) : .greatestFiniteMagnitude, at: \.decay) }
}
