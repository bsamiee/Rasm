public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Imaging
internal import ImagingLayout
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct NeonTube: DrawnEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Glow: Equatable, Sendable {
        public var color: EffectColor
        public var strength: Float = 1
        public var radius: EffectLength
        public var ending: Float = 6
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Break: Equatable, Sendable {
        public var center: LayerPosition
        public var radius: EffectLength
    }

    public var outline: LayerOutline = .rounded()
    public var gas: EffectColor = .stated(Color(.displayP3, red: 1, green: 0.25, blue: 0.55, opacity: 0.85))
    public var core: EffectColor = .stated(Color(.displayP3, red: 1, green: 0.95, blue: 0.9))
    public var glass: EffectColor = .stated(Color(white: 0.6, opacity: 0.35))
    public var gain: Float = 1.8
    public var bloom: Glow = Glow(color: .stated(Color(.displayP3, red: 0.95, green: 0.15, blue: 0.45)), strength: 0.6, radius: 8)
    public var wall: Glow? = nil
    public var wallDistance: EffectLength = 5.65
    public var wallAngle: Angle = .degrees(45)
    public var place: EffectLength = 0
    public var width: EffectLength = 5
    public var coreShare: Float = 0.65
    public var falloff: Float = 2
    public var power: Float = 1
    public var flicker: Float = 0
    public var flickersPerSecond: Double = 24
    public var breaks: [Break] = []
    public var bloomAtBreak: Float = 0.55
    public var glare: Float = 1.15
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { breaks.reduce(outline.drivers.union(flicker > 0 && flickersPerSecond != 0 ? .clock : [])) { held, gap in held.union(gap.center.drivers) } }
    public var authoredColors: [EffectColor] { [gas, core, glass, bloom.color, wall?.color].compactMap(\.self) }
    public var withoutFlashes: Self { with { tube in tube.flicker = 0 } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let edge = outline.edge(in: frame)
        let gaps = breaks.prefix(Int(effect_layer_most_tube_breaks)).map { gap in
            let center = gap.center.point(in: frame.bounds.size, following: context.interaction)
            return effect_layer_tube_break(center: SIMD2(Float(center.x), Float(center.y)), radius: Float(frame.points(gap.radius)))
        }
        let lit = { (color: EffectColor) in color.sRGB(in: context) * SIMD4(gain, gain, gain, 1) }
        let (shed, returned) = (bloom.record(in: frame), wall?.record(in: frame) ?? (.zero, .zero))
        let flickers = (context.time * flickersPerSecond).truncatingRemainder(dividingBy: Double(UInt16.max) + 1)
        let record = effect_layer_tube(
            gas: lit(gas), core: lit(core), glass: glass.sRGB(in: context), bloom: packed_float3(shed.light), wall: packed_float3(returned.light), bloom_reach: shed.reach, wall_reach: returned.reach,
            wall_offset: Float(frame.points(wallDistance)) * wallAngle.direction, place: Float(frame.points(place)), width: Float(frame.points(width)), core_width: coreShare, falloff: falloff,
            power: power, flicker: flicker, flickers: Float(flickers), left: bloomAtBreak, glare: glare, source: edge.source, flow: Float(edge.flow), regions: UInt32(edge.regions.count),
            breaks: UInt32(gaps.count), seed: seed, reserved: (0, 0))
        return EffectDraw(
            record, payload: edge.rows(followedBy: RecordRows(gaps)), picture: edge.picture, reach: .zero, spread: .square(max(effect_layer_tube_spread(record.held), 0)))
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct BledInk: DrawnEffect {
    public var outline: LayerOutline = .rounded()
    public var color: EffectColor = .stated(Color(.displayP3, red: 0.1, green: 0.1, blue: 0.14))
    public var fibers: Angle = .zero
    public var fiber: EffectLength = 4
    public var stretch: Float = 3
    public var spread: EffectLength = 1.5
    public var stroke: EffectLength = 2
    public var share: Float = 0.45
    public var age: CGFloat = 1
    public var density: Float = 0.85
    public var response: Float = 0.5
    public var settled: Float = 0.65
    public var grain: Float = 0.35
    public var depletion: Float = 0.2
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { outline.drivers }
    public var authoredColors: [EffectColor] { [color] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let edge = outline.edge(in: frame)
        let record = effect_layer_bleed(
            color: color.sRGB(in: frame.context), heading: fibers.direction, fiber: Float(frame.points(fiber)), length: stretch, spread: Float(frame.points(spread)),
            stroke: Float(frame.points(stroke)), share: share, age: Float(age), density: density, response: response, settled: settled, grain: grain, depletion: depletion, source: edge.source,
            flow: Float(edge.flow), regions: UInt32(edge.regions.count), seed: seed, reserved: (0, 0, 0))
        return EffectDraw(record, payload: edge.rows(), picture: edge.picture, reach: .zero, spread: .square(effect_layer_bleed_reach(record.held)))
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct AlphaOutline: ComputeEffect, Equatable {
    public enum Position: String, Codable, Sendable {
        case inside
        case center
        case outside

        fileprivate var alignment: Float {
            switch self {
            case .inside: -1
            case .center: 0
            case .outside: 1
            }
        }
    }

    private struct Drawn: DrawnEffect, UnkeptEffect {
        let outline: AlphaOutline
        let distance: FieldPicture
        let range: Float

        var drivers: EffectDriver { outline.drivers }
        var authoredColors: [EffectColor] { outline.authoredColors }

        func draw(in frame: EffectFrame) -> EffectDraw {
            let record = outline.record(range: range, margin: frame.margin)
            let reach = (range > 0 ? min(record.held.reach, range) : record.held.reach) + Float(frame.context.pixelLength)
            return EffectDraw(record, members: outline.width.members(at: \.width, reach: .element), colors: [outline.color.displayP3(in: frame.context)], picture: distance, reach: .square(reach))
        }
    }

    public var width: Varying = 2
    public var maxDistance: CGFloat = 8
    public var position: Position = .outside
    public var alphaThreshold: Float = 0.5
    public var color: EffectColor = .theme(\.accent)

    public var drivers: EffectDriver { width.drivers }
    public var authoredColors: [EffectColor] { [color] }
    public var appliesLimit: Bool { true }

    private func record(range: Float = 0, margin: SIMD4<Float> = .zero) -> effect_alpha_outline {
        effect_alpha_outline(width: Float(width.value), reach: Float(maxDistance), alignment: position.alignment, range: range, margin: margin)
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { record().refusals + (width.follows?.field.refusals ?? []) }

    public func frame(distance: FieldPicture, range: CGFloat) -> some DrawnEffect { Drawn(outline: self, distance: distance, range: Float(range)) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let field = try graph.effectTexture(like: source, format: .r16Float, label: "Effects.AlphaOutline")
        let level = min(max(alphaThreshold, .leastNormalMagnitude), 1)
        let shape = imaging_outline(over: Relief_domain(texelSize: SIMD2(repeating: Float(frame.context.pixelLength))), channel: source.pixelFormat.hasAlpha ? 3 : 0, level: level)
        try graph.encode(shape.plan(of: source, into: field))
        try Drawn(outline: self, distance: .texture(field), range: 0).encode(textures, in: frame, into: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NeonTube.Glow {
    fileprivate func record(in frame: EffectFrame) -> (light: SIMD3<Float>, reach: SIMD2<Float>) {
        let light = color.sRGB(in: frame.context)
        return (SIMD3(light.x, light.y, light.z) * (light.w * max(strength, 0)), SIMD2(Float(frame.points(radius)), ending))
    }
}
