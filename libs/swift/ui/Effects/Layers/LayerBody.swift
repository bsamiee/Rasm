public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LayerFunction: String, EffectFunction {
    case body = "effect_layer_body"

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
    public var outline: LayerOutline = .bounds
    public var surface: LayerSurface = LayerSurface()

    public var drivers: EffectDriver { (surface.lighting?.drivers ?? []).union(surface.profile.center.drivers) }
    public var authoredColors: Set<Color> { (surface.lighting ?? LayerLighting()).colors }
    public var degradesOnReduceTransparency: Bool { surface.material.surface.transmission.w > 0 }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (size, context) = (frame.bounds.size, frame.context)
        let lighting = surface.lighting ?? LayerLighting()
        let lamps = lighting.lamps.filter { lamp in lamp.intensity > 0 }.prefix(Int(effect_layer_most_lamps)).map { lamp in lamp.record(in: size, context: context) }
        let edge = outline.edge(in: size, isRTL: context.isRTL)
        let light = effect_layer_light(
            room: lighting.room.record(in: context), surroundings: SIMD2(min(max(lighting.room.surroundings, 0), 1), Float(max(lighting.room.reach, 0))), origin: .zero, white: 100,
            lamps: UInt32(lamps.count))
        let record = effect_layer_body(
            material: surface.material.surface, backing: surface.backing.record, light: light, outline: surface.profile.record(source: edge.source, flow: edge.flow, in: size, following: context),
            front: surface.front, back: surface.back, glints: surface.material.glints, content: surface.content, regions: UInt32(edge.regions.count), reserved: (0, 0, 0))
        return EffectDraw(
            LayerFunction.body, record, payload: Data(elements: edge.regions) + Data(elements: Array(lamps)), images: [edge.image], reach: .square(max(record.reach, Float(context.pixelLength))))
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
