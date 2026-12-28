public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
internal import MemberwiseInit
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LayerFunction: String, EffectFunction {
    case body = "effect_layer_body"
    case styles = "effect_layer_styles"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { rawValue }
    var usage: Shader.UsageType { .layerEffect }
}

public enum LayerOutline: Equatable, Sendable {
    case bounds
    case content
    case region(SurfaceRegion)
    case joined([SurfaceRegion], flow: CGFloat)
    case shape(Image, range: CGFloat)
}

@MemberwiseInit(.public) public struct LayerBody: DrawnEffect {
    internal struct Lowered {
        let record: effect_layer_body
        let rows: Data
        let colors: [SIMD4<Float>]
        let image: Image?
        let reach: Float
    }

    public var outline: LayerOutline = .bounds
    public var surface: LayerSurface? = LayerSurface()
    public var styles: [LayerStyle] = []

    public var drivers: EffectDriver {
        styles.reduce((surface?.lighting?.drivers ?? []).union(surface?.profile.center.drivers ?? [])) { held, style in held.union(style.drivers) }
    }
    public var authoredColors: Set<Color> { styles.reduce(surface?.lighting?.colors ?? LayerLighting().colors) { held, style in held.union(style.authoredColors) } }
    public var degradesOnReduceTransparency: Bool { surface.map { surface in surface.material.surface.transmission.w > 0 } ?? false }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let lowered = lowered(in: frame)
        let (record, reach) = (lowered.record, CGSize.square(max(lowered.reach, Float(frame.context.pixelLength))))
        switch surface {
        case .some: return EffectDraw(LayerFunction.body, record, payload: lowered.rows, colors: lowered.colors, images: [lowered.image], reach: reach)
        case nil:
            let styles = effect_layer_styles(
                source: record.outline.source, flow: record.outline.flow, origin: record.light.origin, regions: record.regions, styles: record.styles, lines: record.lines, lamps: record.light.lamps)
            return EffectDraw(LayerFunction.styles, styles, payload: lowered.rows, colors: lowered.colors, images: [lowered.image], reach: reach)
        }
    }

    internal func lowered(in frame: EffectFrame) -> Lowered {
        let (size, context) = (frame.bounds.size, frame.context)
        let lighting = surface?.lighting ?? context.lighting ?? LayerLighting()
        let origin = surface?.lighting == nil && context.lighting != nil ? frame.bounds.origin : .zero
        let lamps = Array(lighting.lamps.filter { lamp in lamp.intensity > 0 }.prefix(Int(effect_layer_most_lamps)).map { lamp in lamp.record(in: size, context: context) })
        let edge = outline.edge(in: size, isRTL: context.isRTL)
        let laid = styles.lowered(in: context, lamps: lamps)
        let light = effect_layer_light(
            room: lighting.room.record(in: context), surroundings: SIMD2(min(max(lighting.room.surroundings, 0), 1), Float(max(lighting.room.reach, 0))),
            origin: SIMD2(Float(origin.x), Float(origin.y)), white: 100, lamps: UInt32(lamps.count))
        let drawn = surface ?? LayerSurface(backing: LayerBacking(opacity: 0))
        let record = effect_layer_body(
            material: drawn.material.surface, backing: drawn.backing.record, light: light, outline: drawn.profile.record(source: edge.source, flow: edge.flow, in: size, following: context),
            front: drawn.front, back: drawn.back, glints: drawn.material.glints, content: drawn.content, regions: UInt32(edge.regions.count), styles: UInt32(laid.styles.count),
            lines: UInt32(laid.lines.count), reserved: (0, 0))
        return Lowered(
            record: record, rows: Data(elements: edge.regions) + Data(elements: laid.styles) + Data(elements: laid.lines) + Data(elements: lamps) + Data(elements: laid.knots), colors: laid.colors,
            image: edge.image, reach: max(surface == nil ? 0 : record.reach, laid.reach))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerOutline {
    fileprivate func edge(in size: CGSize, isRTL: Bool) -> (source: effect_layer_outline_source, regions: [effect_layer_region], flow: CGFloat, image: Image?) {
        switch self {
        case .bounds: (.bounds, [], 0, nil)
        case .content: (.alpha, [], 0, nil)
        case .region(let region): (.regions, region.isDrawable ? [region.record(isRTL: isRTL)] : [], 0, nil)
        case .joined(let regions, let flow): (.regions, regions.filter(\.isDrawable).prefix(Int(effect_layer_most_regions)).map { region in region.record(isRTL: isRTL) }, flow, nil)
        case .shape(let image, let range): (.shape, [Self.drawn(over: size, range: range, isRTL: isRTL)], 0, image)
        }
    }

    private static func drawn(over size: CGSize, range: CGFloat, isRTL: Bool) -> effect_layer_region {
        var region = SurfaceRegion(CGRect(origin: .zero, size: size)).record(isRTL: isRTL)
        (region.range, region.drawn) = (Float(max(range, 0)), 1)
        return region
    }
}

extension effect_layer_body {
    fileprivate var reach: Float {
        let bend = max(material.ior, 1)
        let depth = backing.thickness + abs(outline.dome) + front.height + back.height
        let isSloped = outline.rise != 0 || outline.dome != 0 || front.height + back.height > 0
        let shift = isSloped ? depth * max(bend * bend - 1, 0).squareRoot() + backing.distance * 4 : 0
        let rough = material.roughness * material.roughness * (depth + backing.distance) * 1.2083 + backing.roughness * backing.roughness * backing.distance * 0.7071
        let softness = max(front.relief.softness, back.relief.softness)
        return material.transmission.w > 0 ? max(shift + 3 * (bend - 1) * rough, softness, light.surroundings.x > 0 ? light.surroundings.y : 0) : softness
    }
}

// --- [SCENES]

private struct SurfaceLighting: ViewModifier {
    let lighting: LayerLighting
    let interaction: SurfaceInteraction

    @State private var space = UUID()
    @State private var size = CGSize.zero

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGSize.self, of: \.size) { next in size = next }.coordinateSpace(.named(space)).environment(
            \.sceneLighting, SceneLighting(lighting: lighting.placed(in: size, following: interaction), space: space))
    }
}

extension View {
    public func surfaceLighting(_ lighting: LayerLighting) -> some View { followingPointer { interaction in SurfaceLighting(lighting: lighting, interaction: interaction) } }
}
