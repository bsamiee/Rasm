public import CoreGraphics
internal import EffectsLayout
internal import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayerCorners: Equatable, Sendable {
    case theme
    case even(EffectLength)
    case each(RectangleCornerRadii)
}

@MemberwiseInit(.public) public struct LayerDrops: Equatable, Sendable {
    public var count: Int = 3
    public var radius: EffectLength = 18
    public var orbit: EffectLength = 34
    public var center: LayerPosition = .fixed(.center)
    public var turnsPerSecond: SIMD2<Double> = SIMD2(repeating: 0.143)
    public var spreadsPerSecond: Double = 0.024
}

public enum LayerFigure: Equatable, Sendable {
    case region(SurfaceRegion)
    case rounded(LayerCorners = .theme, inset: EffectLength = 0, smoothness: CGFloat = 1)
    case drops(LayerDrops)
    case window(columns: Int = 2, rows: Int = 2, bar: EffectLength = 4, wall: EffectLength = .share(1), inset: EffectLength = 0)
}

public enum LayerOutline: Equatable, Sendable {
    case bounds
    case content
    case figures([LayerFigure], flow: EffectLength = 0)
    case shape(Image, range: CGFloat)
    case picture

    public static func region(_ region: SurfaceRegion) -> Self { .figures([.region(region)]) }

    public static func joined(_ regions: [SurfaceRegion], flow: EffectLength) -> Self { .figures(regions.map(LayerFigure.region), flow: flow) }

    public static func rounded(_ corners: LayerCorners = .theme, inset: EffectLength = 0, smoothness: CGFloat = 1) -> Self {
        .figures([.rounded(corners, inset: inset, smoothness: smoothness)])
    }
}

internal struct LayerEdge {
    let source: effect_layer_outline_source
    var regions: [effect_layer_region] = []
    var flow: Double = 0
    var image: Image? = nil
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerOutline {
    internal var drivers: EffectDriver {
        switch self {
        case .bounds, .content, .shape, .picture: []
        case .figures(let figures, _): figures.reduce([]) { held, figure in held.union(figure.drivers) }
        }
    }

    internal var liesOverPart: Bool {
        switch self {
        case .bounds, .content, .shape, .picture: false
        case .figures(let figures, _):
            figures.contains { figure in
                switch figure {
                case .region, .drops, .window: true
                case .rounded: false
                }
            }
        }
    }

    internal func edge(in frame: EffectFrame) -> LayerEdge {
        let isRTL = frame.context.isRTL
        return switch self {
        case .bounds: LayerEdge(source: .bounds)
        case .content: LayerEdge(source: .alpha)
        case .figures(let figures, let flow):
            LayerEdge(
                source: .regions,
                regions: Array(figures.lazy.flatMap { figure in figure.records(in: frame) }.prefix(Int(effect_layer_most_regions))),
                flow: frame.points(flow))
        case .shape(let image, let range): LayerEdge(source: .shape, regions: [Self.drawn(over: frame.bounds.size, range: range, isRTL: isRTL)], image: image)
        case .picture: LayerEdge(source: .shape, regions: [Self.drawn(over: frame.bounds.size, range: 0, isRTL: isRTL)])
        }
    }

    private static func drawn(over size: CGSize, range: CGFloat, isRTL: Bool) -> effect_layer_region {
        var region = SurfaceRegion(CGRect(origin: .zero, size: size)).record(isRTL: isRTL)
        (region.range, region.drawn) = (Float(max(range, 0)), 1)
        return region
    }
}

extension LayerFigure {
    fileprivate var drivers: EffectDriver {
        switch self {
        case .region, .rounded, .window: []
        case .drops(let drops): drops.center.drivers.union(drops.turnsPerSecond != .zero || drops.spreadsPerSecond != 0 ? .clock : [])
        }
    }

    fileprivate func records(in frame: EffectFrame) -> [effect_layer_region] {
        let placed = { (regions: [SurfaceRegion]) in regions.filter(\.isDrawable).map { region in region.record(isRTL: frame.context.isRTL) } }
        let whole = CGRect(origin: .zero, size: frame.bounds.size)
        return switch self {
        case .region(let region): placed([region])
        case .rounded(let corners, let inset, let smoothness): placed([SurfaceRegion(whole.insetBy(points: frame.points(inset)), radii: corners.radii(in: frame), smoothness: smoothness)])
        case .drops(let drops): placed(drops.regions(in: frame))
        case .window(let columns, let rows, let bar, let wall, let inset):
            whole.insetBy(points: frame.points(inset)).panes(columns: columns, rows: rows, bar: Float(max(frame.points(bar), 0)), wall: Float(max(frame.points(wall), 0)))
        }
    }
}

extension LayerCorners {
    fileprivate func radii(in frame: EffectFrame) -> RectangleCornerRadii {
        let even = { (radius: Double) in RectangleCornerRadii(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius) }
        return switch self {
        case .theme: even(Double(frame.context.theme.cornerRadius))
        case .even(let radius): even(max(frame.points(radius), 0))
        case .each(let radii): radii
        }
    }
}

extension LayerDrops {
    fileprivate func regions(in frame: EffectFrame) -> [SurfaceRegion] {
        let context = frame.context
        let middle = center.point(in: frame.bounds.size, following: context.interaction)
        let reach = frame.points(orbit) * (center.drivers.isEmpty ? 1 : 1 - Double(context.interaction.presence))
        let size = max(frame.points(radius), 0)
        let turns = SIMD2(context.cycle(turnsPerSecond.x), context.cycle(turnsPerSecond.y))
        let step = 1 / Double(max(count, 1)) + context.cycle(spreadsPerSecond)
        return (0..<max(count, 0)).map { index in
            let place = 2 * Double.pi * (turns + Double(index) * step)
            return SurfaceRegion.ring(center: CGPoint(x: middle.x + reach * cos(place.x), y: middle.y + reach * sin(place.y)), radii: 0...size)
        }
    }
}

extension CGRect {
    fileprivate func insetBy(points: Double) -> Self { points < min(width, height) / 2 ? insetBy(dx: points, dy: points) : .null }

    fileprivate func panes(columns: Int, rows: Int, bar: Float, wall: Float) -> [effect_layer_region] {
        let (across, down) = (UInt8(clamping: columns), UInt8(clamping: rows))
        let opening = SIMD4(Float(minX), Float(minY), Float(width), Float(height))
        return isNull || isEmpty ? [] : (0..<UInt16(effect_layer_window_bars(across, down))).map { index in effect_layer_window_bar(opening, across, down, bar, wall, index) }
    }
}
