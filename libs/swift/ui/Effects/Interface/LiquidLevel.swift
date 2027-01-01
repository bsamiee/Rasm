public import CoreGraphics
internal import EffectsLayout
internal import Encoding
public import Interface
internal import MemberwiseInit
internal import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LiquidLevel: DrawnEffect {
    public enum Depth: String, Codable, Equatable, Sendable {
        case flat
        case round
    }

    public var level: CGFloat
    public var outline: LayerOutline = .rounded()
    public var depth: Depth = .flat
    public var tilt: Angle = .zero
    public var sway: Angle = .zero
    public var colors: [EffectColor] = [.stated(.cyan), .stated(.blue)]
    public var rim: EffectColor = .white.opacity(0.55)
    public var rimWidth: EffectLength = 1
    public var amplitude: EffectLength = EffectLength(points: 1, share: 0.02)
    public var wavelength: EffectLength = .share(0.6)
    public var ripple: EffectLength = .share(0.36)
    public var gravity: Double = 900
    public var wavesPerSecond: SIMD2<Double>? = nil
    public var backWavesPerSecond: SIMD2<Double>? = nil
    public var backWaveRate: Double = -0.72
    public var backWave: SIMD2<Float> = SIMD2(0.85, 0.42)
    public var phase: Double? = nil
    public var meniscus: EffectLength = 2
    public var noise: CGFloat = 0.16
    public var crest: CGFloat = 0.4
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { outline.drivers.union(stirs ? .clock : []) }
    public var authoredColors: [EffectColor] { colors + [rim] + outline.authoredColors }

    private var stirs: Bool {
        let moving = wavesPerSecond.map { $0 != .zero } ?? (gravity > 0)
        return phase == nil && level > 0 && level < 1 && !colors.isEmpty && amplitude != .zero && (moving || (backWavesPerSecond ?? .zero) != .zero)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw { level > 0 && !colors.isEmpty ? filled(in: frame) : .unchanged }

    private func filled(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let (isStill, isIncreased) = (frame.budget.prefersTransitionCrossfade, context.contrast == .increased)
        let capacity = Capacity(outline, in: frame, depth: depth)
        let (pixel, lean) = (Double(frame.pixelSpan), tilt.radians + (isStill ? 0 : sway.radians))
        let lengths = SIMD2(max(frame.points(wavelength), pixel), max(frame.points(ripple), pixel))
        let falling = (max(gravity, 0) / (2 * Double.pi * lengths)).squareRoot()
        let rates = wavesPerSecond ?? SIMD2(falling.x, -falling.y)
        let turned = { (rate: SIMD2<Double>) in SIMD2<Float>(simd_fract(rate * (phase ?? context.time))) }
        let line = rim.sRGB(in: context)
        let palette = colors.map { color in
            let light = color.resolved(in: context)
            return context.reduceTransparency && light.sRGB.w > 0 ? light.opaque : light
        }
        var record = effect_level()
        let unmeasured = RenderingError.failure { () throws(RenderingError) in record.surface = try capacity.surface(holding: Double(level).unitClamped, falling: SIMD2(sin(lean), cos(lean))) }
        record.rim = isIncreased && line.w > 0 ? SIMD4(line.x, line.y, line.z, 1) : line
        record.width = Float(max(frame.points(rimWidth), (isIncreased ? 2 : 1) * pixel))
        (record.lengths, record.phase) = (SIMD2<Float>(lengths), turned(rates))
        (record.back_phase, record.back) = (turned(backWavesPerSecond ?? backWaveRate * rates), backWave)
        (record.amplitude, record.meniscus) = (isStill ? 0 : Float(frame.points(amplitude)), Float(frame.points(meniscus)))
        (record.noise, record.crest, record.seed, record.colors) = (Float(noise), Float(crest), seed, UInt32(palette.count))
        record.shape = capacity.edge.shape
        return EffectDraw(record, payload: capacity.rows, palette: palette, picture: capacity.edge.picture, refusal: capacity.edge.refusal ?? unmeasured)
    }
}

extension LiquidLevel {
    public func lean(under acceleration: CGVector) -> Angle { .radians(atan2(-acceleration.dx, gravity - acceleration.dy)) }

    public func sloshing(in size: CGSize, damping: Double = 0.06) -> SecondOrderDynamics? {
        let wave = Double.pi / Double(size.width)
        return SecondOrderDynamics(frequency: (gravity * wave * tanh(wave * Double(level * size.height))).squareRoot() / (2 * .pi), damping: damping)
    }
}
