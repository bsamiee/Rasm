public import CoreGraphics
public import EffectsLayout
internal import Foundation
public import Imaging
internal import Interface
internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LayerStyle: Equatable, Sendable {
    public enum Ink: Equatable, Sendable {
        case even(LayerColor)
        case regions([LayerColor])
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

internal struct LoweredStyles {
    internal var styles: [effect_layer_style] = []
    internal var lines: [effect_layer_line] = []
    internal var knots: [field_knot] = []
    internal var colors: [SIMD4<Float>] = []
    internal var reach: Float = 0
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHOICES]

extension LayerStyle {
    public static func fill(_ color: Color? = nil, opacity: Float = 1, mode: Blending_mode_code = .blending_mode_code_normal) -> Self {
        Self(style: .over, ink: .even(LayerColor(color, or: \.surface)), opacity: opacity, mode: mode)
    }

    public static func fill(regions colors: [Color], opacity: Float = 1) -> Self { Self(style: .over, ink: .regions(colors.map(LayerColor.stated)), opacity: opacity) }

    public static func fill(carrying pull: CGFloat, opacity: Float = 1) -> Self { Self(style: .over, ink: .content(pull: pull), opacity: opacity) }

    public static func shadow(_ color: Color? = nil, radius: CGFloat = 16, offset: CGSize = CGSize(width: 0, height: 4), spread: CGFloat = 0, opacity: Float = 0.35) -> Self {
        Self(style: effect_layer_style_shadow.placed(radius: radius, offset: offset, spread: spread), ink: .even(LayerColor(color, or: \.shadow)), opacity: opacity)
    }

    public static func lifted(_ height: CGFloat, color: Color? = nil, opacity: Float = 1) -> Self {
        var style = effect_layer_style_lifted
        style.height = Float(max(height, 0))
        return Self(style: style, ink: .even(LayerColor(color, or: \.shadow)), opacity: opacity)
    }

    public static func glow(_ color: Color? = nil, radius: CGFloat = 18, spread: CGFloat = 0, opacity: Float = 0.6) -> Self {
        Self(style: effect_layer_style_glow.placed(radius: radius, spread: spread), ink: .even(LayerColor(color, or: \.accent)), opacity: opacity)
    }

    public static func innerShadow(_ color: Color? = nil, radius: CGFloat = 8, offset: CGSize = CGSize(width: 0, height: 2), spread: CGFloat = 0, opacity: Float = 0.35) -> Self {
        Self(style: effect_layer_style_inner_shadow.placed(radius: radius, offset: offset, spread: spread), ink: .even(LayerColor(color, or: \.shadow)), opacity: opacity)
    }

    public static func innerGlow(_ color: Color? = nil, radius: CGFloat = 12, spread: CGFloat = 0, opacity: Float = 0.5) -> Self {
        Self(style: effect_layer_style_inner_glow.placed(radius: radius, spread: spread), ink: .even(LayerColor(color, or: \.primaryInk)), opacity: opacity)
    }

    public static func satin(_ color: Color? = nil, radius: CGFloat = 14, offset: CGSize = CGSize(width: 6, height: 6), opacity: Float = 0.3) -> Self {
        Self(style: effect_layer_style_satin.placed(radius: radius, offset: offset), ink: .even(LayerColor(color, or: \.shadow)), opacity: opacity)
    }

    public static func rim(_ color: Color? = nil, width: CGFloat = 5, facing angle: Angle = .degrees(-135), opacity: Float = 0.7, mode: Blending_mode_code = .blending_mode_code_normal) -> Self {
        var style = effect_layer_style_rim.placed(radius: width)
        style.facing = angle.direction
        return Self(style: style, ink: .even(LayerColor(color, or: \.primaryInk)), opacity: opacity, mode: mode)
    }

    public static func wall(_ color: Color? = nil, by offset: CGSize, foot: Float = effect_layer_style_wall.foot, radius: CGFloat = 0, opacity: Float = 1) -> Self {
        var style = effect_layer_style_wall.placed(radius: radius, offset: offset)
        style.foot = min(max(foot, 0), 1)
        return Self(style: style, ink: .even(LayerColor(color, or: \.surface)), opacity: opacity)
    }

    public static func stroke(_ line: RegionLine, color: Color? = nil, opacity: Float = 1) -> Self {
        Self(style: .over, ink: .even(LayerColor(color, or: \.border)), opacity: opacity, line: line)
    }

    public func with(_ edit: (inout Self) -> Void) -> Self {
        var style = self
        edit(&style)
        return style
    }

    public static func == (left: Self, right: Self) -> Bool {
        left.ink == right.ink && left.opacity == right.opacity && left.line == right.line && left.curve == right.curve && left.mode == right.mode && left.space == right.space
            && identical(left.style, right.style)
    }
}

extension effect_layer_style {
    fileprivate static let over: Self = {
        var style = Self()
        (style.falloff, style.side) = (1, effect_layer_style_side_over)
        return style
    }()

    fileprivate func placed(radius: CGFloat, offset: CGSize = .zero, spread: CGFloat = 0) -> Self {
        var style = self
        (style.radius, style.offset, style.spread) = (Float(max(radius, 0)), SIMD2(Float(offset.width), Float(offset.height)), Float(spread))
        return style
    }
}

// --- [ROWS]

extension LayerStyle {
    internal var drivers: EffectDriver { line?.drivers ?? [] }

    internal var authoredColors: Set<Color> {
        switch ink {
        case .even(let color): color.authored
        case .content: []
        case .regions(let colors): colors.reduce([]) { held, color in held.union(color.authored) }
        }
    }

    private func isStressed(in context: EffectContext) -> Bool {
        switch (context.contrast, line, ink) {
        case (.increased, .some, .even(.theme)): true
        case (_, _, _): false
        }
    }

    private func color(in context: EffectContext) -> SIMD4<Float> {
        let color =
            switch ink {
            case .even(let color): color.linear(in: context)
            case .regions, .content: SIMD4<Float>.one
            }
        return color * SIMD4(SIMD3(repeating: max(opacity, 1)), isStressed(in: context) && opacity > 0 ? 1 : min(max(opacity, 0), 1))
    }

    fileprivate func laid(over held: LoweredStyles, in context: EffectContext, lean: Float) -> LoweredStyles {
        let drawn = line?.lowered(in: context, after: held.colors.count)
        let tones = held.colors + (drawn?.colors ?? [])
        let (source, regions, pull): (effect_layer_ink, [LayerColor], CGFloat) =
            switch ink {
            case .even: (effect_layer_ink_even, [], 0)
            case .regions(let colors): (effect_layer_ink_regions, colors, 0)
            case .content(let pull): (effect_layer_ink_content, [], pull)
            }
        var row = style
        row.color = color(in: context)
        (row.first_knot, row.knot_count) = (UInt32(held.knots.count), UInt32(curve.count))
        row.line = drawn == nil ? 0 : UInt32(held.lines.count + 1)
        (row.ink, row.first_color, row.pull) = (source, UInt32(tones.count), Float(max(pull, 0)))
        row.blending = space.blending(mode)
        return LoweredStyles(
            styles: held.styles + [row], lines: held.lines + [drawn?.line].compactMap(\.self),
            knots: held.knots + curve.map { knot in field_knot(at: knot.x, value: SIMD4(repeating: knot.y)) }, colors: tones + regions.map { color in color.stored(in: context) },
            reach: max(held.reach, effect_layer_style_reach(row, drawn?.line ?? effect_layer_line(), lean)))
    }
}

extension [LayerStyle] {
    internal func lowered(in context: EffectContext, lean: Float) -> LoweredStyles {
        prefix(Int(effect_layer_most_styles)).reduce(LoweredStyles()) { held, style in style.laid(over: held, in: context, lean: lean) }
    }
}
