public import CoreGraphics
public import EffectsLayout
internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LayerTilt: Equatable, Sendable {
    public var lean: CGVector = .zero
    public var toward: LayerPosition? = nil
    public var reach: CGFloat = 0.3
    public var rocking: CGFloat = 0
    public var cyclesPerSecond: Double = 0.15
}

@MemberwiseInit(.public) public struct LayerFoil: Equatable, Sendable {
    public var relief: effect_foil_relief = .flat
    public var depth: Float = 1
    public var grating: metal_grating = metal_grating(period: 1.5, depth: 0.14, duty: 0.5)
    public var hues: ClosedRange<Float> = 0...1
    public var center: LayerPosition = .fixed(.center)
    public var span: EffectLength = .share(1)
    public var strength: Float = 0.35
    public var roughness: Float = 0.24
    public var crossing: Float = 0
    public var turn: Angle = .zero
    public var turnsPerSecond: Double = 0
    public var seed: UInt32 = 0
}

@MemberwiseInit(.public) public struct LayerFlakes: Equatable, Sendable {
    public var scatter: Scatter = .flakes
    public var color: LayerColor = .stated(.white)
    public var strength: Float = 0.85
    public var glint: Float = 1
    public var tilt: Angle = .degrees(65)
    public var roughness: Float = 0.13
    public var softness: Float = 0.35
    public var spike: Float = 0.55
    public var spikeReach: Float = 2.2
    public var spikeAngle: Angle = .zero
}

@MemberwiseInit(.public) public struct SpecularSweep: DrawnEffect {
    public var angle: Angle = .degrees(35)
    public var progress: CGFloat? = nil
    public var width: CGFloat = 0.18
    public var intensity: CGFloat = 0.6
    public var tint: Color? = nil
    public var sweepsPerSecond: Double = 0.45
    public var pause: Double = 0

    public var drivers: EffectDriver { progress == nil && sweepsPerSecond.isFinite && sweepsPerSecond != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { .stated(tint) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let duty = 1 / (1 + abs(sweepsPerSecond) * max(0, pause))
        let phase = sweepsPerSecond.isFinite && duty > 0 ? min(1, frame.context.cycle(abs(sweepsPerSecond) * duty) / duty) : 0
        let travelled = progress.map { value in min(max(value, 0), 1) } ?? CGFloat(sweepsPerSecond >= 0 ? phase : 1 - phase)
        let light = frame.context.resolveLinearSRGB(tint ?? .white)
        let gain = light.w * Float(max(0, intensity))
        let record = effect_layer_sweep(
            color: packed_float3(x: light.x * gain, y: light.y * gain, z: light.z * gain), progress: Float(travelled), heading: angle.direction, width: Float(max(0.02, width)))
        return EffectDraw(LayerFunction.sweep, record)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_foil_relief {
    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }

    fileprivate func deepened(_ depth: Float) -> Self {
        var relief = self
        (relief.waves, relief.crossed, relief.clouds, relief.facets, relief.tiled) = (waves * depth, crossed * depth, clouds * depth, facets * depth, tiled * depth)
        return relief
    }
}

extension metal_grating { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension Scatter {
    public static let foilStars = Self(spacing: 0.025, size: 0.0012, density: 0.22, brightness: -2, levels: 3, rise: 0.65)
    public static let flakes = Self(spacing: 0.012, size: 0.0012, density: 0.32, brightness: -1, evenness: 0.3, levels: 3, growth: 0.3, rise: 0.55)
}

// --- [RECORDS]

extension LayerTilt {
    internal var drivers: EffectDriver { (toward?.drivers ?? []).union(rocking != 0 && cyclesPerSecond != 0 ? .clock : []) }

    internal func slope(in frame: EffectFrame) -> SIMD2<Float> {
        let size = frame.bounds.size
        let place = toward.map { position in position.point(in: size, following: frame.context.interaction) } ?? CGPoint(x: size.width / 2, y: size.height / 2)
        let share = SIMD2(size.width > 0 ? Double(place.x / size.width) : 0.5, size.height > 0 ? Double(place.y / size.height) : 0.5)
        let swing = Angle(degrees: 360 * frame.context.cycle(cyclesPerSecond)).direction * Float(rocking)
        return SIMD2(Float(lean.dx), Float(lean.dy)) + SIMD2<Float>(Double(reach) * (1 - 2 * share)) + swing
    }
}

extension LayerFoil {
    internal var drivers: EffectDriver { center.drivers.union(turnsPerSecond != 0 && strength > 0 ? .clock : []) }

    internal func record(in frame: EffectFrame) -> effect_layer_foil {
        let middle = center.point(in: frame.bounds.size, following: frame.context.interaction)
        return effect_layer_foil(
            relief: relief.deepened(depth.isFinite ? depth : 0), grating: grating, hues: SIMD2(hues.lowerBound, hues.upperBound), center: SIMD2(Float(middle.x), Float(middle.y)),
            span: Float(max(frame.points(span), Double(frame.context.pixelLength))), strength: max(strength, 0), roughness: min(max(roughness, 0), 1), crossing: min(max(crossing, 0), 1),
            turn: Float(frame.context.cycle(turnsPerSecond, offset: turn.degrees / 360)), seed: seed)
    }
}

extension LayerFlakes {
    internal var drivers: EffectDriver { strength > 0 ? scatter.drivers : [] }

    internal func record(in frame: EffectFrame) -> effect_layer_flake {
        let color = color.linear(in: frame.context)
        return effect_layer_flake(
            color: packed_float3(x: color.x * color.w, y: color.y * color.w, z: color.z * color.w), strength: max(strength, 0),
            glint: min(max(glint, 0), 1), tilt: Float(min(max(tilt.radians, 0), .pi / 2)), roughness: min(max(roughness, 0.02), 1), softness: min(max(softness, 0), 1), spike: max(spike, 0),
            spike_reach: max(spikeReach, 0), spike_angle: Float(spikeAngle.radians))
    }
}

extension SurfaceEffect where Self == SpecularSweep { public static var specularSweep: Self { Self() } }
