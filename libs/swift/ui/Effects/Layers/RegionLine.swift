public import Color
public import CoreGraphics
public import EffectsLayout
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct RegionLine: Equatable, Sendable {
    public var line: effect_layer_line
    public var colors: ColorGradient?
    public var cyclesPerSecond: Double

    public init(_ line: effect_layer_line = .solid, thickness: CGFloat = 1, side: Float? = nil, colors: ColorGradient? = nil, cyclesPerSecond: Double = 0) {
        self.line = line
        self.line.width = line.width * Float(thickness)
        self.line.side = side ?? line.side
        self.colors = colors
        self.cyclesPerSecond = cyclesPerSecond
    }

    internal var drivers: EffectDriver { cyclesPerSecond.isFinite && cyclesPerSecond != 0 && (line.wave.drift != 0 || line.wave.bend != 0) ? .clock : [] }

    private var tones: [SIMD4<Float>] {
        let steps = colors.map { gradient in gradient.stops.count > 1 ? 64 : 0 } ?? 0
        return (0...steps).compactMap { step in colors?.color(at: Double(step) / Double(max(steps, 1)))?.linearRGBA(.displayP3) }
    }

    internal func lowered(in context: EffectContext, after first: Int) -> (line: effect_layer_line, colors: [SIMD4<Float>]) {
        let colors = tones
        let turns = Double(line.phase) + (drivers.isEmpty ? 0 : context.time * cyclesPerSecond)
        var drawn = line
        drawn.phase = Float(turns - turns.rounded(.down))
        drawn.first_color = UInt32(first)
        drawn.color_count = UInt32(colors.count)
        return (drawn, colors)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKS]

extension RegionLine {
    public static func wash(toward angle: Angle, opacity: ClosedRange<Float> = 0...1, colors: ColorGradient? = nil) -> Self {
        let heading = angle.direction
        var wave = effect_layer_wave()
        (wave.turns, wave.heading, wave.offset) = (SIMD4(0, 0, 0.5 / (abs(heading.x) + abs(heading.y)), 0), heading, 0.25)
        wave.pulse = periodic_pulse(rise: 0.5, hold: 0, fall: 0.5)
        return Self(covering: wave, opacity: opacity, colors: colors)
    }

    public static func waves(
        _ count: Double, toward angle: Angle, softness: Float = 0.5, opacity: ClosedRange<Float> = 0...1, colors: ColorGradient? = nil, cyclesPerSecond: Double = 0
    ) -> Self {
        let slope = min(max(softness, 0), 0.5)
        var wave = effect_layer_wave()
        (wave.turns, wave.heading, wave.drift) = (SIMD4(0, 0, Float(count), 0), angle.direction, -1)
        wave.pulse = periodic_pulse(rise: slope, hold: 0, fall: slope)
        return Self(covering: wave, opacity: opacity, colors: colors, cyclesPerSecond: cyclesPerSecond)
    }

    public static func beam(_ colors: [PerceptualColor] = [], thickness: CGFloat = 1.5, lapsPerSecond: Double = 0.3125) -> Self {
        Self(.beam, thickness: thickness, side: -1, colors: colors.isEmpty ? nil : ColorGradient(colors: colors + colors.prefix(1)), cyclesPerSecond: lapsPerSecond)
    }

    public static func lit(from angle: Angle, shade: Float = 0, thickness: CGFloat = 1, side: Float = 0) -> Self {
        var line = effect_layer_line.solid
        (line.wave.turns, line.wave.offset) = (SIMD4(1, 0, 0, 0), Float(angle.degrees / 360))
        line.wave.pulse = periodic_pulse(rise: 0.25, hold: 0, fall: 0.25)
        line.opacity = SIMD2(min(max(shade, 0), 1), 1)
        return Self(line, thickness: thickness, side: side)
    }

    private init(covering wave: effect_layer_wave, opacity: ClosedRange<Float>, colors: ColorGradient?, cyclesPerSecond: Double = 0) {
        let widest: CGFloat = 0x1p15
        var line = effect_layer_line.solid
        (line.wave, line.opacity) = (wave, SIMD2(opacity.lowerBound, opacity.upperBound))
        self.init(line, thickness: widest, side: -1, colors: colors, cyclesPerSecond: cyclesPerSecond)
    }
}

extension LayerStyle {
    public var cutOut: Self {
        var style = self
        style.style.side = effect_layer_style_side_around
        return style
    }

    public func colored(_ color: LayerColor) -> Self {
        var style = self
        style.ink = .even(color)
        return style
    }
}

// --- [WAVES]

extension effect_layer_line {
    public static let solid = effect_layer_line_solid
    public static let glow = effect_layer_line_glow
    public static let rotating = effect_layer_line_rotating
    public static let aurora = effect_layer_line_aurora
    public static let sheen = effect_layer_line_sheen
    public static let ring = effect_layer_line_ring
    public static let chromatic = effect_layer_line_chromatic
    public static let dashed = effect_layer_line_dashed
    public static let breathing = effect_layer_line_breathing
    public static let brackets = effect_layer_line_brackets
    public static let snap = effect_layer_line_snap
    public static let neon = effect_layer_line_neon
    public static let shimmer = effect_layer_line_shimmer
    public static let beam = effect_layer_line_beam

    public static func ants(dash: CGFloat) -> Self {
        var line = effect_layer_line_ants
        line.wave.turns.z = Float(1 / (2 * max(dash, .ulpOfOne)))
        return line
    }

    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}

extension [LayerStyle] {
    public static func ants(_ first: Color = .white, _ second: Color = .black, dash: CGFloat = 5, thickness: CGFloat = 1, pointsPerSecond: Double = 18) -> Self {
        [
            .stroke(RegionLine(thickness: thickness), color: first),
            .stroke(RegionLine(.ants(dash: dash), thickness: thickness, cyclesPerSecond: pointsPerSecond / (2 * Double(max(dash, .ulpOfOne)))), color: second)
        ]
    }
}
