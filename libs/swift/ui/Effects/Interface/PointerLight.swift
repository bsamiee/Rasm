public import CoreGraphics
internal import Rendering
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Limited<LayerBody> {
    public static func pointerLight(
        at place: UnitPoint, reach: CGFloat = 0.6, color: EffectColor = .white, border: CGFloat = 1, fill: Float = 0.12, falloff: CGFloat = 1, presence: Double = 1, outline: LayerOutline = .rounded()
    ) -> Self {
        LayerBody(outline: outline, surface: nil, styles: [.fill(color, opacity: fill), .stroke(RegionLine(thickness: border), color: color)]).limited(
            to: .focal(center: place, extent: 1e-3, feather: reach, power: falloff).inverted, mix: presence)
    }
}

extension VisualEffect {
    public func pointerLight(
        at position: CGPoint, in space: NamedCoordinateSpace, proxy: GeometryProxy, radius: CGFloat = 120, color: EffectColor = .white, border: CGFloat = 1, fill: Float = 0.12, falloff: CGFloat = 1,
        presence: Double = 1, outline: LayerOutline = .rounded(), context: EffectContext = .idle
    ) -> some VisualEffect {
        let (origin, size) = (proxy.frame(in: space).origin, proxy.size)
        let place = UnitPoint(x: (position.x - origin.x) / max(size.width, 1), y: (position.y - origin.y) / max(size.height, 1))
        let light = Limited<LayerBody>.pointerLight(
            at: place, reach: radius / max(min(size.width, size.height), 1), color: color, border: border, fill: fill, falloff: falloff,
            presence: context.reduceHighlightingEffects ? 0 : presence, outline: outline)
        return surfaceEffect(light, in: proxy, context: context)
    }
}
