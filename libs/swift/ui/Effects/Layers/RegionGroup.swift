public import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RegionStyle: Equatable, Sendable {
    public var surface: LayerSurface? = nil
    public var styles: [LayerStyle] = []
}

@MemberwiseInit(.public) public struct RegionGroup: Equatable, Sendable {
    public var frame: CGRect
    public var outline: LayerOutline = .bounds
    public var style: RegionStyle = RegionStyle()
    public var picture: RegionPicture? = nil
    public var distances: (any MTLTexture)? = nil
    public var opacity: Double = 1
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RegionGroup {
    public init(_ regions: [SurfaceRegion], flow: CGFloat = 0, style: RegionStyle, opacity: Double = 1) {
        let drawn = regions.filter(\.isDrawable)
        let frame = drawn.reduce(CGRect.null) { bounds, region in bounds.union(region.frame) }
        let local = drawn.map { region in region.offset(by: CGSize(width: -frame.minX, height: -frame.minY)) }
        self.init(frame: frame, outline: .joined(local, flow: .points(flow)), style: style, opacity: opacity)
    }

    public init(_ region: SurfaceRegion, style: RegionStyle, picture: RegionPicture? = nil, opacity: Double = 1) {
        let local = region.offset(by: CGSize(width: -region.frame.minX, height: -region.frame.minY))
        self.init(frame: region.frame, outline: .region(local), style: style, picture: picture, opacity: opacity)
    }

    public static func == (left: Self, right: Self) -> Bool {
        left.frame == right.frame && left.outline == right.outline && left.style == right.style && left.opacity == right.opacity && left.picture == right.picture
            && left.distances === right.distances
    }

    public func holding(_ groups: [RegionGroup]) -> Self {
        var holder = self
        holder.picture = .sheet(
            groups.map { group in
                var held = group
                held.frame = group.frame.offsetBy(dx: -frame.minX, dy: -frame.minY)
                return held
            })
        return holder
    }

    public func spread(in context: EffectContext = .idle) -> CGFloat { isDrawable ? unsafe CGFloat(body.lowered(in: EffectFrame(bounds: frame, context: context)).spread) : 0 }

    internal func covers(_ other: Self) -> Bool { frame == other.frame && outline == other.outline && style.styles.contains(where: \.fillsRegion) }

    internal func solid(over covered: Bool) -> Self {
        var group = self
        group.style.surface = (covered || picture != nil) && body.degradesOnReduceTransparency ? nil : body.withoutTransparency.surface
        group.style.styles = (style.styles.contains(where: \.fillsRegion) ? [.fill()] : []) + style.styles.map(\.solid)
        group.picture = picture?.withoutTransparency
        return group
    }

    internal var textures: [any MTLTexture] { [picture?.texture, distances].compactMap(\.self) }

    internal var drivers: EffectDriver { body.drivers.union(picture?.drivers ?? []) }

    internal var authoredColors: [EffectColor] { body.authoredColors + (picture?.authoredColors ?? []) }

    internal func hole(in context: EffectContext) -> CGRect {
        let inset = unsafe CGFloat(opening(around: body.lowered(in: EffectFrame(bounds: frame, context: context)).edge.regions))
        return inset < 0 ? .null : frame.insetBy(dx: inset, dy: inset)
    }

    internal var isDrawable: Bool { !frame.isNull && !frame.isInfinite && !frame.isEmpty && opacity > 0 }

    internal var body: LayerBody { LayerBody(outline: outline, surface: style.surface, styles: style.styles) }

    internal func opening(around regions: [effect_layer_region]) -> Float {
        let depths = style.styles.compactMap(\.depth)
        let depth = max(depths.max() ?? 0, 0)
        return switch (outline, regions.first, style.surface, picture) {
        case _ where depths.count != style.styles.count: -1
        case (.bounds, _, nil, nil): effect_layer_opening(0, depth)
        case (.figures, let region?, nil, nil) where regions.count == 1 && region.isPlain && region.hole <= 0 && (region.arc.y <= 0 || region.arc.y >= 1):
            region.inset(within: SIMD2(Float(frame.width), Float(frame.height))) + effect_layer_opening(region.radii.max(), depth)
        default: -1
        }
    }
}

extension effect_layer_region {
    fileprivate var isPlain: Bool { sides == 0 && tracing == .none && growth == 0 }

    fileprivate func inset(within size: SIMD2<Float>) -> Float { max(rectangle.x, rectangle.y, size.x - rectangle.x - rectangle.z, size.y - rectangle.y - rectangle.w) }
}

extension SurfaceRegion {
    internal func offset(by distance: CGSize) -> Self {
        Self(frame.offsetBy(dx: distance.width, dy: distance.height), radii: radii, smoothness: smoothness, hole: hole, arc: arc, rounding: rounding)
    }
}

extension LayerStyle {
    fileprivate var solid: Self {
        with { style in
            style.line = line.map { line in
                var line = line
                line.line.opacity.replace(with: 1, where: line.line.opacity .> 0)
                return line
            }
        }
    }

    fileprivate var fillsRegion: Bool { line == nil && style.side == effect_layer_style_side_over }

    fileprivate var depth: Float? {
        switch (line, style.side) {
        case (let line?, _): effect_layer_line_depth(line.line) + max(abs(style.offset.x), abs(style.offset.y)) + max(-style.spread, 0)
        case (nil, effect_layer_style_side_around): 0
        case (nil, _): nil
        }
    }
}
