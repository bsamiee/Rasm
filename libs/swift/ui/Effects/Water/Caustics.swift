public import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum WaterFunction: String, EffectFunction {
    case caustics

    var usage: Shader.UsageType { .layerEffect }
}

@MemberwiseInit(.public) public struct Caustics: DrawnEffect {
    public var scale: CGFloat = 6
    public var amplitude: CGFloat = 6
    public var causticGain: CGFloat = 0.35
    public var speed: CGFloat = 0.8
    public var tint: Color? = nil
    public var direction: Angle = .degrees(23)
    public var frequencyRatios: SIMD4<Float> = SIMD4(1, 1.4, 1.96, 2.744)
    public var seed: UInt32 = 1
    public var turbulence: Float = 0.42
    public var dispersion: Float = 0.055
    public var directions: SIMD4<Double> = SIMD4(0, 0.43 * .pi, 0.83 * .pi, 1.48 * .pi)
    public var weights: SIMD4<Float> = SIMD4(repeating: 1)
    public var rates: SIMD4<Double> = SIMD4(1, 1.27, 0.74, 1.52)

    public var drivers: EffectDriver { amplitude != 0 && speed != 0 && weights != .zero && rates != .zero ? .clock : [] }
    public var authoredColors: Set<Color> { .stated(tint) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let side = max(Float(frame.context.pixelLength), Float(min(frame.bounds.size.width, frame.bounds.size.height)))
        let distance = Float(max(amplitude, 0))
        let fundamental = Float(max(scale, 0)) * 2 / side
        let wave = simd_clamp(fundamental * frequencyRatios, .zero, SIMD4(repeating: Float(1 / frame.context.pixelLength)))
        let angles = directions + direction.radians
        let across = SIMD4(Float(cos(angles.x)), Float(cos(angles.y)), Float(cos(angles.z)), Float(cos(angles.w))) * wave
        let down = SIMD4(Float(sin(angles.x)), Float(sin(angles.y)), Float(sin(angles.z)), Float(sin(angles.w))) * wave
        let zero = SIMD4<Float>.zero
        let energy = simd_max(weights, zero).replacing(with: zero, where: wave .<= zero)
        let total = energy.sum()
        let share = total > 0 ? energy / total : .zero
        let reach = distance * share / simd_max(wave, SIMD4(repeating: .leastNormalMagnitude))
        let rate = rates * Double(speed)
        let offset = Double(seed &* 0x9E37_79B9) * 0x1p-32
        let turns = SIMD4(frame.context.phase(rate.x), frame.context.phase(rate.y), frame.context.phase(rate.z), frame.context.phase(rate.w)) / .pi
        let slope = Float.pi * simd_dot(wave * wave, reach)
        let contrast = Float(max(causticGain, 0))
        let focus = slope > 0 ? min(contrast / (1 + contrast) / slope, 1 + contrast) : 0
        let record = effect_caustics(
            across: across, down: down, phase: turns + Float(offset) * SIMD4(1, 1.37, 2.83, 5.51), distance: reach, focusing: focus, turbulence: max(0, turbulence),
            dispersion: dispersion.isFinite ? dispersion : 0, seed: seed)
        return EffectDraw(WaterFunction.caustics, record, colors: [frame.context.resolveRGBA(tint ?? .white)], reach: .square(distance))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Caustics { public static var waterCaustics: Self { Self() } }

extension EffectContext { fileprivate func phase(_ radiansPerSecond: Double) -> Float { Float((time * radiansPerSecond).truncatingRemainder(dividingBy: 2 * .pi)) } }
