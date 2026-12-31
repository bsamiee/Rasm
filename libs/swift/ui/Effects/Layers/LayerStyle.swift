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

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable public struct RegionLine: Equatable, Sendable {
    private static let mostSamples = 1 << 12

    public var line: effect_layer_line = .solid
    public var colors: ColorGradient? = nil
    public var cyclesPerSecond: Double = 0
    public var samplesPerCycle: Int = 64

    public init(_ line: effect_layer_line = .solid, thickness: CGFloat = 1, side: Float? = nil, colors: ColorGradient? = nil, cyclesPerSecond: Double = 0, samplesPerCycle: Int = 64) {
        self.line = line
        (self.line.width, self.line.side) = (line.width * Float(thickness), side ?? line.side)
        (self.colors, self.cyclesPerSecond, self.samplesPerCycle) = (colors, cyclesPerSecond, samplesPerCycle)
    }

    fileprivate var drivers: EffectDriver { cyclesPerSecond.isFinite && cyclesPerSecond != 0 && (line.wave.drift != 0 || line.wave.bend != 0) ? .clock : [] }
    fileprivate var excess: RenderingError.Refusal? { .count(samplesPerCycle, within: 1...Self.mostSamples, at: "line.samplesPerCycle", of: "samples in a cycle") }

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

    fileprivate func lowered(in context: EffectContext, after first: Int) -> (line: effect_layer_line, colors: [EffectContext.ResolvedColor]) {
        let tones: [EffectContext.ResolvedColor] =
            colors.map { gradient in
                let steps = gradient.stops.count > 1 ? min(max(1, samplesPerCycle), Self.mostSamples) : 0
                return (0...steps).compactMap { step in gradient.color(at: Double(step) / Double(max(steps, 1))).map(EffectContext.ResolvedColor.init) }
            } ?? []
        let turns = Double(line.phase) + (drivers.isEmpty ? 0 : context.time * cyclesPerSecond)
        let phase = Float(turns - turns.rounded(.down))
        let lowered = line.with { line in
            line.phase = phase
            line.first_color = UInt32(first)
            line.color_count = UInt32(tones.count)
        }
        return (lowered, tones)
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerStyle: Editable, Equatable, Sendable {
    @TaggedCodable(tag: "kind") public enum Ink: Equatable, Sendable {
        case even(_ color: EffectColor)
        case regions(_ colors: [EffectColor])
        case content(pull: CGFloat)
    }

    public static let fill = Self(style: .fill, ink: .even(.theme(.surface)))
    public static let shadow = Self(.shadow, .theme(.shadow))
    public static let innerShadow = Self(.innerShadow, .theme(.shadow))
    public static let glow = Self(.glow, .theme(.accent))
    public static let innerGlow = Self(.innerGlow, .theme(.primary))
    public static let satin = Self(.satin, .theme(.shadow))

    public var style: effect_layer_style
    public var ink: Ink
    public var opacity: Float = 1
    public var line: RegionLine? = nil
    public var curve: [SIMD2<Float>] = []
    public var mode: shading_blend_mode = .normal
    public var space: BlendingSpace = .sceneLinear()

    private init(_ look: effect_layer_style, _ color: EffectColor) { self.init(style: look, ink: .even(color), opacity: look.color.w) }

    public var cutOut: Self { with { style in style.style.side = effect_layer_style_side.around } }
    var drivers: EffectDriver { line?.drivers ?? [] }
    var colors: ArraySlice<EffectColor> { source.colors.prefix(Int(effect_layer_most_regions)) }

    fileprivate var source: (ink: effect_layer_ink, colors: [EffectColor], pull: CGFloat) {
        switch ink {
        case .even(let color): (effect_layer_ink.even, [color], 0)
        case .regions(let colors): (effect_layer_ink.regions, colors, 0)
        case .content(let pull): (effect_layer_ink.content, [], pull)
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

    public func callAsFunction(_ color: EffectColor? = nil, radius: CGFloat? = nil, offset: CGSize? = nil, spread: CGFloat? = nil, opacity: Float? = nil, mode: shading_blend_mode? = nil) -> Self {
        with { look in
            (look.ink, look.opacity, look.mode) = (color.map(Ink.even) ?? ink, opacity ?? look.opacity, mode ?? look.mode)
            (look.style.radius, look.style.spread) = (radius.map { radius in Float(radius) } ?? style.radius, spread.map { spread in Float(spread) } ?? style.spread)
            look.style.offset = offset.map { offset in SIMD2(Float(offset.width), Float(offset.height)) } ?? style.offset
        }
    }
}

struct StyleRows: Sendable {
    private(set) var styles: [effect_layer_style] = []
    private(set) var lines: [effect_layer_line] = []
    private(set) var knots: [field_knot] = []
    private(set) var colors: [EffectContext.ResolvedColor] = []
    private(set) var refusals: [RenderingError.Refusal] = []

    init(_ stated: [LayerStyle], in context: EffectContext, regions: Int) {
        let crowded = RenderingError.Refusal.count(stated.count, within: 0...Int(effect_layer_most_styles), at: "styles")
        switch crowded {
        case let refusal?: refusals = [.init(.invalid, at: refusal.place, stating: refusal.description)]
        case nil:
            styles.reserveCapacity(stated.count)
            stated.enumerated().forEach { index, style in
                do throws(RenderingError) {
                    try add(style, in: context, regions: regions)
                    style.line?.excess.map { refusal in refusals.append(refusal.within("styles[\(index)]")) }
                } catch { refusals.append(.init(.invalid, at: "styles[\(index)].\(error.refusal?.place ?? "space")", row: index, stating: error.refusal?.description ?? "\(error)")) }
            }
        }
    }

    private mutating func add(_ style: LayerStyle, in context: EffectContext, regions: Int) throws(RenderingError) {
        let own = style.source
        let room = unsafe (Int(UInt32.max) - MemoryLayout<effect_layer_body>.size) / MemoryLayout<field_knot>.stride - knots.count
        try RenderingError.require(own.ink != .regions || own.colors.count >= regions, .invalid, at: "ink", stating: "Each of the \(regions) regions needs a color")
        try RenderingError.require(count: style.curve.count, within: 0...room, at: "curve")
        let blending = try style.space.parameters(style.mode)
        let line = style.line?.lowered(in: context, after: colors.count)
        let isStressed =
            switch (context.contrast, line, style.ink) {
            case (.increased, .some, .even(.theme)): style.opacity > 0
            case (_, _, _): false
            }
        let tint = own.ink == effect_layer_ink.even ? own.colors[0].sRGB(in: context) : .one
        line.map { line in
            lines.append(line.line)
            colors.append(contentsOf: line.colors)
        }
        styles.append(
            style.style.with { row in
                (row.color, row.blending) = (tint * SIMD4(SIMD3(repeating: max(style.opacity, 1)), isStressed ? 1 : style.opacity.unitClamped), blending)
                (row.first_knot, row.knot_count, row.line) = (UInt32(knots.count), UInt32(style.curve.count), line == nil ? 0 : UInt32(lines.count))
                (row.ink, row.first_color, row.pull) = (own.ink, UInt32(colors.count), Float(own.pull))
            })
        knots.append(contentsOf: style.curve.lazy.map { knot in field_knot(at: knot.x, value: SIMD4(repeating: knot.y)) })
        let count = own.ink == .regions ? regions : 0
        colors.append(contentsOf: own.colors.prefix(count).lazy.map { color in color.resolved(in: context) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [LayerStyle] {
    public static func ants(_ first: EffectColor = .white, _ second: EffectColor = .black, dash: CGFloat = 5, thickness: CGFloat = 1, pointsPerSecond: Double = 18) -> Self {
        let waves = 1 / (2 * Double(Swift.max(dash, .ulpOfOne)))
        let ants = effect_layer_line.ants.with { line in line.wave.turns.z = Float(waves) }
        return [.stroke(RegionLine(thickness: thickness), color: first), .stroke(RegionLine(ants, thickness: thickness, cyclesPerSecond: pointsPerSecond * waves), color: second)]
    }

    func lowered(in context: EffectContext, regions: Int = 1) -> StyleRows { StyleRows(self, in: context, regions: regions) }
}
