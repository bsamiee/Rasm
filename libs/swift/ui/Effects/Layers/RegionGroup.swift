public import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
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
    public var picture: (any MTLTexture)? = nil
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

    public init(_ region: SurfaceRegion, style: RegionStyle, picture: (any MTLTexture)? = nil, opacity: Double = 1) {
        let local = region.offset(by: CGSize(width: -region.frame.minX, height: -region.frame.minY))
        self.init(frame: region.frame, outline: .region(local), style: style, picture: picture, opacity: opacity)
    }

    public static func == (left: Self, right: Self) -> Bool {
        left.frame == right.frame && left.outline == right.outline && left.style == right.style && left.opacity == right.opacity && left.picture === right.picture
            && left.distances === right.distances
    }

    internal var isDrawable: Bool { !frame.isNull && !frame.isInfinite && !frame.isEmpty && opacity > 0 }

    internal var body: LayerBody { LayerBody(outline: outline, surface: style.surface, styles: style.styles) }

    private var corner: CGFloat? {
        switch outline {
        case .bounds: 0
        case .figures(let figures, _) where figures.count == 1: figures.first.flatMap { figure in figure.corner(covering: frame.size) }
        case .content, .figures, .shape: nil
        }
    }

    internal var opening: Float {
        let depths = style.styles.compactMap(\.depth)
        return switch (corner, style.surface, picture) {
        case (let corner?, nil, nil) where depths.count == style.styles.count: effect_layer_opening(Float(max(corner, 0)), max(depths.max() ?? 0, 0))
        default: -1
        }
    }
}

extension LayerFigure {
    fileprivate func corner(covering size: CGSize) -> CGFloat? {
        switch self {
        case .region(let region) where region.hole <= 0 && region.arc == nil && region.frame == CGRect(origin: .zero, size: size):
            max(region.radii.topLeading, region.radii.topTrailing, region.radii.bottomLeading, region.radii.bottomTrailing)
        case .region, .rounded, .drops: nil
        }
    }
}

extension SurfaceRegion {
    internal func offset(by distance: CGSize) -> Self {
        Self(frame.offsetBy(dx: distance.width, dy: distance.height), radii: radii, smoothness: smoothness, hole: hole, arc: arc, rounding: rounding)
    }
}

extension LayerStyle {
    fileprivate var depth: Float? {
        switch (line, style.side) {
        case (let line?, _): effect_layer_line_depth(line.line) + max(abs(style.offset.x), abs(style.offset.y)) + max(-style.spread, 0)
        case (nil, effect_layer_style_side_around): 0
        case (nil, _): nil
        }
    }
}
