internal import Algorithms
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

    fileprivate var isVisible: Bool { max(line.width.x, line.width.y) > 0 && max(line.opacity.x, line.opacity.y) > 0 }
    fileprivate var drivers: EffectDriver { isVisible && cyclesPerSecond.isFinite && cyclesPerSecond != 0 && (line.wave.drift != 0 || line.wave.bend != 0) ? .clock : [] }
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

    fileprivate func lowered(in context: EffectContext) -> (line: effect_layer_line, colors: [EffectContext.ResolvedColor]) {
        let tones: [EffectContext.ResolvedColor] =
            colors.map { gradient in
                let steps = gradient.stops.count > 1 ? min(max(1, samplesPerCycle), Self.mostSamples) : 0
                return (0...steps).compactMap { step in gradient.color(at: Double(step) / Double(max(steps, 1))).map(EffectContext.ResolvedColor.init) }
            } ?? []
        let phase = Float(context.cycle(drivers.isEmpty ? 0 : cyclesPerSecond, offset: Double(line.phase)))
        let lowered = line.with { line in
            line.phase = phase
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
    var isVisible: Bool { opacity > 0 && line?.isVisible != false }
    var drivers: EffectDriver { opacity > 0 ? line?.drivers ?? [] : [] }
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
    let styles: [effect_layer_style]
    let lines: [effect_layer_line]
    let knots: [field_knot]
    let colors: [EffectContext.ResolvedColor]
    let failures: [RenderingError.Refusal]
    let limits: [RenderingError.Refusal]

    init(_ stated: [LayerStyle], in context: EffectContext, regions: Int) {
        let crowded = RenderingError.Refusal.count(stated.count, within: 0...Int(effect_layer_most_styles), at: "styles")
        let admitted = crowded == nil ? stated : []
        let room = unsafe (Int(UInt32.max) - MemoryLayout<effect_layer_body>.size) / MemoryLayout<field_knot>.stride
        let counts = admitted.lazy.reductions(Int128.zero) { first, style in first + Int128(style.curve.count) }
        let blends = admitted.map { style in Result { () throws(RenderingError) in try style.space.parameters(style.mode) } }
        let faults = zip(admitted.indices, counts).flatMap { index, first -> [RenderingError.Refusal] in
            let style = admitted[index]
            let missing: RenderingError.Refusal? =
                switch style.ink {
                case .regions(let colors) where colors.count < regions: .init(.invalid, at: "ink", row: index, value: Double(colors.count), stating: "Each of the \(regions) regions needs a color")
                default: nil
                }
            let knots = RenderingError.Refusal.count(style.curve.count, within: 0...max(0, room - Int(clamping: first)), at: "curve")
            let space = blends[index].failure.map { error in error.refusal ?? RenderingError.Refusal(.invalid, at: "space", row: index, stating: "\(error)") }
            return [missing, knots, space].compactMap { refusal in refusal?.within("styles[\(index)]") }
        }
        failures = [crowded].compactMap(\.self) + faults
        let drawable = faults.isEmpty ? admitted : []
        let strokes = drawable.map { style in style.line?.lowered(in: context) }
        let offsets = drawable.indices.lazy.reductions((line: UInt32.zero, color: UInt32.zero, knot: UInt32.zero)) { position, index in
            let count = drawable[index].source.ink == .regions ? UInt32(regions) : 0
            let stroke = strokes[index]
            return (position.line + (stroke == nil ? 0 : 1), position.color + (stroke?.line.color_count ?? 0) + count, position.knot + UInt32(drawable[index].curve.count))
        }
        let placed = zip(drawable.indices, offsets).map { index, position in
            let style = drawable[index]
            let own = style.source
            let stroke = strokes[index]
            let line = stroke?.line.with { line in line.first_color = position.color }
            let opacity: Float =
                switch (context.contrast, style.line, style.ink) {
                case _ where !style.isVisible: 0
                case (.increased, .some, .even(.theme)): 1
                default: style.opacity.unitClamped
                }
            let tint = own.ink == .even ? own.colors[0].sRGB(in: context) : .one
            let row = blends[index].success.map { blending in
                style.style.with { row in
                    (row.color, row.blending) = (tint * SIMD4(SIMD3(repeating: max(style.opacity, 1)), opacity), blending)
                    (row.first_knot, row.knot_count, row.line) = (position.knot, UInt32(style.curve.count), line == nil ? 0 : position.line + 1)
                    (row.ink, row.first_color, row.pull) = (own.ink, position.color + (line?.color_count ?? 0), Float(own.pull))
                }
            }
            let fills = own.colors.prefix(own.ink == .regions ? regions : 0).map { color in color.resolved(in: context) }
            return (style: row, line: line, colors: (stroke?.colors ?? []) + fills)
        }
        var styles = placed.compactMap(\.style)
        var lines = placed.compactMap(\.line)
        let sampling = admitted.enumerated().compactMap { index, style in style.line?.excess?.within("styles[\(index)]") }
        let styleLimits = styles.isEmpty ? [] : RecordLayout(of: effect_layer_style.self).hold(&styles)
        let lineLimits = lines.isEmpty ? [] : RecordLayout(of: effect_layer_line.self).hold(&lines)
        (self.styles, self.lines, limits) = (styles, lines, sampling + styleLimits + lineLimits)
        colors = placed.flatMap(\.colors)
        knots = drawable.lazy.flatMap(\.curve).map { knot in field_knot(at: knot.x, value: SIMD4(repeating: knot.y)) }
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
