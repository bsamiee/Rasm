public import CoreGraphics
internal import Rendering
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Limited<LayerBody> {
    public static func pointerLight(
        at place: UnitPoint, reach: CGFloat = 0.6, extent: CGFloat = 1e-3, aspect: CGFloat = 1, color: EffectColor = .white, border: CGFloat = 1, fill: Float = 0.12, falloff: CGFloat = 1,
        presence: Double = 1, outline: LayerOutline = .rounded(), segments: Int? = nil
    ) -> Self {
        LayerBody(outline: outline, surface: nil, styles: [.fill(color, opacity: fill), .stroke(RegionLine(thickness: border), color: color)]).limited(
            to: .focal(center: place, extent: extent, aspect: aspect, feather: reach, power: falloff, segments: segments).inverted, mix: presence)
    }
}

extension VisualEffect {
    public func pointerLight<Light: InlineSurfaceEffect>(
        at position: CGPoint, in space: NamedCoordinateSpace, proxy: GeometryProxy, radius: EffectLength = 120, context: EffectContext = .idle, budget: EffectBudget = .full,
        light: (UnitPoint, CGFloat) -> Light = { place, reach in Limited<LayerBody>.pointerLight(at: place, reach: reach) }
    ) -> some VisualEffect {
        let (origin, size) = (proxy.frame(in: space).origin, proxy.size)
        let place = UnitPoint(x: (position.x - origin.x) / max(size.width, 1), y: (position.y - origin.y) / max(size.height, 1))
        let frame = EffectFrame(size: size, context: context, budget: budget)
        let reach = frame.points(radius) / max(Double(min(size.width, size.height)), 1)
        return surfaceEffect(light(place, CGFloat(reach)), in: proxy, context: context, budget: budget, isEnabled: !context.reduceHighlightingEffects)
    }
}
