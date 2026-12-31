public import Color
public import Containers
public import CoreGraphics
public import EffectsLayout
internal import Encoding
public import Imaging
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable public struct RegionLine: Equatable, Sendable {
    public var line: effect_layer_line = .solid
    public var colors: ColorGradient? = nil
    public var cyclesPerSecond: Double = 0
    public var samplesPerCycle: Int = 64

    private static let mostSamples = 1 << 12

    public init(_ line: effect_layer_line = .solid, thickness: CGFloat = 1, side: Float? = nil, colors: ColorGradient? = nil, cyclesPerSecond: Double = 0, samplesPerCycle: Int = 64) {
        self.line = line
        (self.line.width, self.line.side) = (line.width * Float(thickness), side ?? line.side)
        (self.colors, self.cyclesPerSecond, self.samplesPerCycle) = (colors, cyclesPerSecond, samplesPerCycle)
    }

    public static func wash(toward angle: Angle, opacity: ClosedRange<Float> = 0...1, colors: ColorGradient? = nil) -> Self {
        let heading = angle.direction
        return Self(.wash.with { line in (line.wave.turns.z, line.wave.heading, line.opacity) = (0.5 / (abs(heading.x) + abs(heading.y)), heading, opacity.ends) }, colors: colors)
    }

    public static func waves(_ count: Double, toward angle: Angle, softness: Float = 0.5, opacity: ClosedRange<Float> = 0...1, colors: ColorGradient? = nil, cyclesPerSecond: Double = 0) -> Self {
        let waved = effect_layer_line.waves.with { line in
            (line.wave.turns.z, line.wave.heading, line.opacity) = (Float(count), angle.direction, opacity.ends)
            line.wave.pulse = effect_periodic_pulse(rise: min(softness, 0.5), hold: 0, fall: min(softness, 0.5))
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

    fileprivate var excess: RenderingError.Refusal? { .count(samplesPerCycle, within: 1...Self.mostSamples, at: "line.samplesPerCycle", of: "samples in a cycle") }

    fileprivate func lowered(in context: EffectContext, after first: Int) -> (line: effect_layer_line, colors: [EffectContext.ResolvedColor]) {
        let steps = colors.map { gradient in gradient.stops.count > 1 ? min(max(1, samplesPerCycle), Self.mostSamples) : 0 } ?? 0
        let tones = (0...steps).compactMap { step in colors?.color(at: Double(step) / Double(max(steps, 1))).map(EffectContext.ResolvedColor.init) }
        let turns = Double(line.phase) + (drivers.isEmpty ? 0 : context.time * cyclesPerSecond)
        return (line.with { line in (line.phase, line.first_color, line.color_count) = (Float(simd_fract(turns)), UInt32(first), UInt32(tones.count)) }, tones)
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
    public var mode: shading_blend_mode = .normal
    public var space: BlendingSpace = .sceneLinear()

    public static let fill = Self(style: .fill, ink: .even(.theme(.surface)))
    public static let shadow = Self(.shadow, .theme(.shadow))
    public static let innerShadow = Self(.innerShadow, .theme(.shadow))
    public static let glow = Self(.glow, .theme(.accent))
    public static let innerGlow = Self(.innerGlow, .theme(.primary))
    public static let satin = Self(.satin, .theme(.shadow))

    private init(_ look: effect_layer_style, _ color: EffectColor) { self.init(style: look, ink: .even(color), opacity: look.color.w) }

    public func callAsFunction(_ color: EffectColor? = nil, radius: CGFloat? = nil, offset: CGSize? = nil, spread: CGFloat = 0, opacity: Float? = nil, mode: shading_blend_mode = .normal) -> Self {
        with { look in
            (look.ink, look.opacity, look.mode) = (color.map(Ink.even) ?? ink, opacity ?? self.opacity, mode)
            (look.style.radius, look.style.spread) = (radius.map { radius in Float(radius) } ?? style.radius, Float(spread))
            look.style.offset = offset.map { offset in SIMD2(Float(offset.width), Float(offset.height)) } ?? style.offset
        }
    }

    public static func fill(regions colors: [EffectColor], opacity: Float = 1) -> Self { Self(style: .fill, ink: .regions(colors), opacity: opacity) }

    public static func fill(carrying pull: CGFloat, opacity: Float = 1) -> Self { Self(style: .fill, ink: .content(pull: pull), opacity: opacity) }

    public static func lifted(_ height: CGFloat, color: EffectColor = .theme(.shadow), opacity: Float? = nil) -> Self {
        Self(.lifted.with { style in style.height = Float(height) }, color)(opacity: opacity)
    }

    public static func rim(_ color: EffectColor = .theme(.primary), width: CGFloat? = nil, facing angle: Angle = .degrees(-135), opacity: Float? = nil, mode: shading_blend_mode = .normal) -> Self {
        Self(.rim.with { style in style.facing = angle.direction }, color)(radius: width, opacity: opacity, mode: mode)
    }

    public static func wall(_ color: EffectColor = .theme(.surface), by offset: CGSize, foot: Float = effect_layer_style.wall.foot, radius: CGFloat? = nil, opacity: Float? = nil) -> Self {
        Self(.wall.with { style in style.foot = foot }, color)(radius: radius, offset: offset, opacity: opacity)
    }

    public static func stroke(_ line: RegionLine, color: EffectColor = .theme(.border), opacity: Float = 1) -> Self { Self(style: .fill, ink: .even(color), opacity: opacity, line: line) }

    public var cutOut: Self { with { style in style.style.side = effect_layer_style_side.around } }

    var drivers: EffectDriver { line?.drivers ?? [] }

    var colors: [EffectColor] { source.colors }

    fileprivate var source: (ink: effect_layer_ink, colors: [EffectColor], pull: CGFloat) {
        switch ink {
        case .even(let color): (effect_layer_ink.even, [color], 0)
        case .regions(let colors): (effect_layer_ink.regions, colors, 0)
        case .content(let pull): (effect_layer_ink.content, [], pull)
        }
    }
}

struct StyleRows: Sendable {
    private(set) var styles: [effect_layer_style] = []
    private(set) var lines: [effect_layer_line] = []
    private(set) var knots: [field_knot] = []
    private(set) var colors: [EffectContext.ResolvedColor] = []
    private(set) var refusals: [RenderingError.Refusal] = []

    fileprivate mutating func add(_ style: LayerStyle, in context: EffectContext) {
        let (own, line) = (style.source, style.line?.lowered(in: context, after: colors.count))
        let isStressed =
            switch (context.contrast, line, style.ink) {
            case (.increased, .some, .even(.theme)): style.opacity > 0
            case (_, _, _): false
            }
        let tint = own.ink == effect_layer_ink.even ? own.colors[0].sRGB(in: context) : .one
        var blending = style.style.blending
        let fault = RenderingError.failure { () throws(RenderingError) in blending = try style.space.parameters(style.mode) }
        colors += line?.colors ?? []
        lines += [line?.line].compactMap(\.self)
        styles.append(
            style.style.with { row in
                (row.color, row.blending) = (tint * SIMD4(SIMD3(repeating: max(style.opacity, 1)), isStressed ? 1 : style.opacity.unitClamped), blending)
                (row.first_knot, row.knot_count, row.line) = (UInt32(knots.count), UInt32(style.curve.count), line == nil ? 0 : UInt32(lines.count))
                (row.ink, row.first_color, row.pull) = (own.ink, UInt32(colors.count), Float(own.pull))
            })
        refusals += [style.line?.excess?.within("styles[\(styles.count - 1)]")].compactMap(\.self)
        refusals += fault.map { error in [.init(.invalid, at: "styles[\(styles.count - 1)].space", row: styles.count - 1, stating: "\(error)")] } ?? []
        knots += style.curve.map { knot in field_knot(at: knot.x, value: SIMD4(repeating: knot.y)) }
        colors += own.ink == effect_layer_ink.regions ? own.colors.map { color in color.resolved(in: context) } : []
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [LayerStyle] {
    public static func ants(_ first: EffectColor = .white, _ second: EffectColor = .black, dash: CGFloat = 5, thickness: CGFloat = 1, pointsPerSecond: Double = 18) -> Self {
        let waves = 1 / (2 * Double(Swift.max(dash, .ulpOfOne)))
        let ants = effect_layer_line.ants.with { line in line.wave.turns.z = Float(waves) }
        return [.stroke(RegionLine(thickness: thickness), color: first), .stroke(RegionLine(ants, thickness: thickness, cyclesPerSecond: pointsPerSecond * waves), color: second)]
    }

    func lowered(in context: EffectContext) -> StyleRows { reduce(into: StyleRows()) { rows, style in rows.add(style, in: context) } }
}
