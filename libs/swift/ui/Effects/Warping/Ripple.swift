public import CoreGraphics
internal import EffectsLayout
public import Foundation
internal import ImagingLayout
internal import MemberwiseInit
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Ripple: WarpStep, FiniteSurfaceEffect {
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

    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { waves.compactMap { wave in wave.lifetime(in: frame.bounds.size) } }

    private func records(in frame: EffectFrame) -> [Warp_ripple] {
        waves.lazy.filter { wave in wave.lifetime(in: frame.bounds.size)?.contains(frame.context.time) == true }.suffix(Int(warp_most_rows)).map { wave in
            wave.record(at: frame.context.time, over: frame.bounds.size.extent)
        }
    }

    public func maps(in frame: EffectFrame) -> [WarpMap] {
        let records = records(in: frame)
        return records.isEmpty ? [] : [WarpMap(records)]
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let records = records(in: frame)
        let reach = records.reduce(0) { total, wave in total + abs(wave.amplitude) } * frame.bounds.size.extent.min()
        let record = effect_ripples(count: UInt32(records.count), pinned: movesOutline ? 0 : 1)
        return records.isEmpty ? .unchanged : EffectDraw(WarpFunction.ripples, record, payload: Data(elements: records), reach: SIMD2(repeating: reach))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try draw(in: frame).encode(source: textures.content(), destination: textures.destination, context: frame.context, budget: frame.budget, into: &graph, mask: textures.limit)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Ripple { public static var ripple: Self { Self() } }

extension Ripple.Wave {
    private var speed: Float { min(max(0, Float(style.speed)), .greatestFiniteMagnitude) }
    private var decay: Float { 1 / max(.leastNormalMagnitude, Float(style.trail)) }

    internal func lifetime(in size: CGSize) -> Range<Double>? {
        let far = Double(hypot(max(origin.x, size.width - origin.x), max(origin.y, size.height - origin.y)))
        let levels = log(Double(abs(style.amplitude))) - log(max(Double(Float.ulpOfOne), Double(style.threshold)))
        let passed = (levels + far * Double(decay)) / (style.damping + Double(speed) * Double(decay))
        let end = startTime + min(levels / style.damping, passed)
        return startTime.isFinite && far.isFinite && end.isFinite && end > startTime ? startTime..<end : nil
    }

    internal func record(at time: Double, over extent: SIMD2<Float>) -> Warp_ripple {
        let side = extent.min()
        let elapsed = time - startTime
        let attenuation = Float(exp(-elapsed * style.damping))
        let crest = Float(min(max(style.highlight, 0), 1)) * attenuation
        let turn: CGFloat = 2 * .pi / max(1, style.wavelength)
        return Warp_ripple(
            center: SIMD2(Float(origin.x), Float(origin.y)) / extent, age: Float(elapsed), amplitude: -Float(style.amplitude) * attenuation / side, frequency: Float(turn) * side, speed: speed / side,
            decay: decay * side, light: crest)
    }
}
