public import Color
public import CoreGraphics
public import EffectsLayout
internal import Encoding
public import Imaging
public import Interface
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable public struct RegionLine: Equatable, Sendable {
    public var line: effect_layer_line = .solid
    public var colors: ColorGradient? = nil
    public var cyclesPerSecond: Double = 0

    public init(_ line: effect_layer_line = .solid, thickness: CGFloat = 1, side: Float? = nil, colors: ColorGradient? = nil, cyclesPerSecond: Double = 0) {
        self.line = line
        (self.line.width, self.line.side) = (line.width * Float(thickness), side ?? line.side)
        (self.colors, self.cyclesPerSecond) = (colors, cyclesPerSecond)
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerStyle: Editable, Equatable, Sendable {
    @TaggedCodable(tag: "kind") public enum Ink: Equatable, Sendable {
        case even(_ color: EffectColor)
        case regions(_ colors: [EffectColor])
        case content(pull: CGFloat)
    }

    public var style: effect_layer_style
    public var ink: Ink
    public var opacity: Float = 1
    public var line: RegionLine? = nil
    public var curve: [SIMD2<Float>] = []
    public var mode: Blending_mode_code = .blending_mode_code_normal
    public var space: BlendingSpace = .sceneLinear()
}

internal struct StyleRows: Sendable {
    var styles: [effect_layer_style] = []
    var lines: [effect_layer_line] = []
    var knots: [field_knot] = []
    var colors: [SIMD4<Float>] = []
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LINES]

extension RegionLine {
    public static func wash(toward angle: Angle, opacity: ClosedRange<Float> = 0...1, colors: ColorGradient? = nil) -> Self {
        let heading = angle.direction
        return Self(.wash.with { line in (line.wave.turns.z, line.wave.heading, line.opacity) = (0.5 / (abs(heading.x) + abs(heading.y)), heading, opacity.ends) }, colors: colors)
    }

    public static func waves(_ count: Double, toward angle: Angle, softness: Float = 0.5, opacity: ClosedRange<Float> = 0...1, colors: ColorGradient? = nil, cyclesPerSecond: Double = 0) -> Self {
        let waved = effect_layer_line.waves.with { line in
            (line.wave.turns.z, line.wave.heading, line.opacity) = (Float(count), angle.direction, opacity.ends)
            line.wave.pulse = periodic_pulse(rise: min(softness, 0.5), hold: 0, fall: min(softness, 0.5))
        }
        return Self(waved, colors: colors, cyclesPerSecond: cyclesPerSecond)
    }

    public static func beam(_ colors: [PerceptualColor] = [], thickness: CGFloat = 1.5, lapsPerSecond: Double = 0.3125) -> Self {
        Self(.beam, thickness: thickness, side: -1, colors: colors.isEmpty ? nil : ColorGradient(colors: colors + colors.prefix(1)), cyclesPerSecond: lapsPerSecond)
    }

    public static func lit(from angle: Angle, shade: Float = 0, thickness: CGFloat = 1, side: Float = 0) -> Self {
        Self(.lit.with { line in (line.wave.offset, line.opacity.x) = (Float(angle.degrees / 360), shade) }, thickness: thickness, side: side)
    }

    fileprivate var drivers: EffectDriver { cyclesPerSecond.isFinite && cyclesPerSecond != 0 && (line.wave.drift != 0 || line.wave.bend != 0) ? .clock : [] }

    fileprivate func lowered(in context: EffectContext, after first: Int) -> (line: effect_layer_line, colors: [SIMD4<Float>]) {
        let steps = colors.map { gradient in gradient.stops.count > 1 ? 64 : 0 } ?? 0
        let tones = (0...steps).compactMap { step in colors?.color(at: Double(step) / Double(max(steps, 1)))?.linearRGBA(.displayP3) }
        let turns = Double(line.phase) + (drivers.isEmpty ? 0 : context.time * cyclesPerSecond)
        return (line.with { line in (line.phase, line.first_color, line.color_count) = (Float(turns - turns.rounded(.down)), UInt32(first), UInt32(tones.count)) }, tones)
    }
}

extension [LayerStyle] {
    public static func ants(_ first: EffectColor = .white, _ second: EffectColor = .black, dash: CGFloat = 5, thickness: CGFloat = 1, pointsPerSecond: Double = 18) -> Self {
        let waves = 1 / (2 * Double(max(dash, .ulpOfOne)))
        let ants = effect_layer_line.ants.with { line in line.wave.turns.z = Float(waves) }
        return [.stroke(RegionLine(thickness: thickness), color: first), .stroke(RegionLine(ants, thickness: thickness, cyclesPerSecond: pointsPerSecond * waves), color: second)]
    }
}

// --- [STYLES]

extension LayerStyle {
    private init(
        _ look: effect_layer_style, _ color: EffectColor, radius: CGFloat? = nil, offset: CGSize? = nil, spread: CGFloat = 0, opacity: Float?, mode: Blending_mode_code = .blending_mode_code_normal
    ) {
        let placed = look.with { style in
            (style.radius, style.spread) = (radius.map { radius in Float(radius) } ?? style.radius, Float(spread))
            style.offset = offset.map { offset in SIMD2(Float(offset.width), Float(offset.height)) } ?? style.offset
        }
        self.init(style: placed, ink: .even(color), opacity: opacity ?? look.color.w, mode: mode)
    }

    public static func fill(_ color: EffectColor = .theme(\.surface), opacity: Float = 1, mode: Blending_mode_code = .blending_mode_code_normal) -> Self { Self(.fill, color, opacity: opacity, mode: mode) }

    public static func fill(regions colors: [EffectColor], opacity: Float = 1) -> Self { Self(style: .fill, ink: .regions(colors), opacity: opacity) }

    public static func fill(carrying pull: CGFloat, opacity: Float = 1) -> Self { Self(style: .fill, ink: .content(pull: pull), opacity: opacity) }

    public static func shadow(_ color: EffectColor = .theme(\.shadow), radius: CGFloat? = nil, offset: CGSize? = nil, spread: CGFloat = 0, opacity: Float? = nil) -> Self {
        Self(.shadow, color, radius: radius, offset: offset, spread: spread, opacity: opacity)
    }

    public static func innerShadow(_ color: EffectColor = .theme(\.shadow), radius: CGFloat? = nil, offset: CGSize? = nil, spread: CGFloat = 0, opacity: Float? = nil) -> Self {
        Self(.innerShadow, color, radius: radius, offset: offset, spread: spread, opacity: opacity)
    }

    public static func glow(_ color: EffectColor = .theme(\.accent), radius: CGFloat? = nil, spread: CGFloat = 0, opacity: Float? = nil) -> Self {
        Self(.glow, color, radius: radius, spread: spread, opacity: opacity)
    }

    public static func innerGlow(_ color: EffectColor = .theme(\.primaryInk), radius: CGFloat? = nil, spread: CGFloat = 0, opacity: Float? = nil) -> Self {
        Self(.innerGlow, color, radius: radius, spread: spread, opacity: opacity)
    }

    public static func satin(_ color: EffectColor = .theme(\.shadow), radius: CGFloat? = nil, offset: CGSize? = nil, opacity: Float? = nil) -> Self {
        Self(.satin, color, radius: radius, offset: offset, opacity: opacity)
    }

    public static func lifted(_ height: CGFloat, color: EffectColor = .theme(\.shadow), opacity: Float? = nil) -> Self {
        Self(.lifted.with { style in style.height = Float(height) }, color, opacity: opacity)
    }

    public static func rim(
        _ color: EffectColor = .theme(\.primaryInk), width: CGFloat? = nil, facing angle: Angle = .degrees(-135), opacity: Float? = nil, mode: Blending_mode_code = .blending_mode_code_normal
    ) -> Self { Self(.rim.with { style in style.facing = angle.direction }, color, radius: width, opacity: opacity, mode: mode) }

    public static func wall(_ color: EffectColor = .theme(\.surface), by offset: CGSize, foot: Float = effect_layer_style.wall.foot, radius: CGFloat? = nil, opacity: Float? = nil) -> Self {
        Self(.wall.with { style in style.foot = foot }, color, radius: radius, offset: offset, opacity: opacity)
    }

    public static func stroke(_ line: RegionLine, color: EffectColor = .theme(\.border), opacity: Float = 1) -> Self { Self(style: .fill, ink: .even(color), opacity: opacity, line: line) }

    public var cutOut: Self { with { style in style.style.side = effect_layer_style_side_around } }
}

// --- [ROWS]

extension LayerStyle {
    internal var drivers: EffectDriver { line?.drivers ?? [] }

    internal var colors: [EffectColor] {
        switch ink {
        case .even(let color): [color]
        case .content: []
        case .regions(let colors): colors
        }
    }

    private func color(in context: EffectContext) -> SIMD4<Float> {
        let isStressed =
            switch (context.contrast, line, ink) {
            case (.increased, .some, .even(.token)): opacity > 0
            case (_, _, _): false
            }
        let color =
            switch ink {
            case .even(let color): color.sRGB(in: context)
            case .regions, .content: SIMD4<Float>.one
            }
        return color * SIMD4(SIMD3(repeating: max(opacity, 1)), isStressed ? 1 : opacity.unit)
    }

    fileprivate func laid(over held: StyleRows, in context: EffectContext) -> StyleRows {
        let drawn = line?.lowered(in: context, after: held.colors.count)
        let tones = held.colors + (drawn?.colors ?? [])
        let (source, regions, pull): (effect_layer_ink, [EffectColor], CGFloat) =
            switch ink {
            case .even: (effect_layer_ink_even, [], 0)
            case .regions(let colors): (effect_layer_ink_regions, colors, 0)
            case .content(let pull): (effect_layer_ink_content, [], pull)
            }
        let row = style.with { row in
            (row.color, row.blending) = (color(in: context), space.blending(mode))
            (row.first_knot, row.knot_count, row.line) = (UInt32(held.knots.count), UInt32(curve.count), drawn == nil ? 0 : UInt32(held.lines.count + 1))
            (row.ink, row.first_color, row.pull) = (source, UInt32(tones.count), Float(pull))
        }
        return StyleRows(
            styles: held.styles + [row], lines: held.lines + [drawn?.line].compactMap(\.self), knots: held.knots + curve.map { knot in field_knot(at: knot.x, value: SIMD4(repeating: knot.y)) },
            colors: tones + regions.map { color in color.displayP3(in: context) })
    }
}

extension [LayerStyle] {
    internal func lowered(in context: EffectContext) -> StyleRows { prefix(Int(effect_layer_most_styles)).reduce(StyleRows()) { held, style in style.laid(over: held, in: context) } }
}
