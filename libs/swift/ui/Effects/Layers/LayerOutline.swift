public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
public import Vector

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayerCorners: Equatable, Sendable {
    case theme
    case even(EffectLength)
    case each(RectangleCornerRadii)
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerDrops: Equatable, Sendable {
    public var count: Int = 3
    public var radius: EffectLength = 18
    public var orbit: EffectLength = 34
    public var center: LayerPosition = .fixed(.center)
    public var turnsPerSecond: SIMD2<Double> = SIMD2(repeating: 0.143)
    public var spreadsPerSecond: Double = 0.024
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerBeads: Equatable, Sendable {
    public var count: Int = 160
    public var radii: ClosedRange<CGFloat> = 1.5...9
    public var gathering: Double = 3
    public var life: Double = 6
    public var seed: UInt32 = 0
}

@DefaultedCodable @MemberwiseInit(.public) public struct TracedOutline: Equatable, Sendable {
    public var frame: CGRect? = nil
    public var part: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    public var form: effect_layer_tracing = .distance
    public var range: EffectLength = 1
    public var growth: EffectLength = 0
}

extension TracedOutline {
    public init(of glyph: Int, in atlas: GlyphAtlas, frame: CGRect, growth: EffectLength = 0) {
        let (tile, sheet) = (atlas.tile, atlas.texture)
        let size = CGSize(width: CGFloat(tile.x) / CGFloat(sheet.width), height: CGFloat(tile.y) / CGFloat(sheet.height))
        let part = CGRect(origin: CGPoint(x: CGFloat(glyph % atlas.columns) * size.width, y: CGFloat(glyph / atlas.columns) * size.height), size: size)
        self.init(frame: frame, part: part, form: .multichannel, range: .points(Double(min(frame.width / CGFloat(tile.x), frame.height / CGFloat(tile.y)))), growth: growth)
    }
}

@TaggedCodable(tag: "kind") public enum LayerFigure: Equatable, Sendable {
    case region(SurfaceRegion)
    case rounded(_ corners: LayerCorners = .theme, inset: EffectLength = 0, smoothness: CGFloat = 1, within: CGRect? = nil)
    case drops(LayerDrops)
    case beads(LayerBeads)
    case window(columns: Int = 2, rows: Int = 2, bar: EffectLength = 4, wall: EffectLength = .share(1), inset: EffectLength = 0)
    case path(PathOutline)
    case traced(TracedOutline)
}

@TaggedCodable(tag: "kind") public enum LayerOutline: Equatable, Sendable {
    case bounds
    case content
    case figures(_ figures: [LayerFigure], flow: EffectLength = 0, picture: FieldPicture? = nil)

    public static let picture = Self.figures([.traced(TracedOutline())])

    public static func region(_ region: SurfaceRegion) -> Self { .figures([.region(region)]) }

    public static func joined(_ regions: [SurfaceRegion], flow: EffectLength) -> Self { .figures(regions.map(LayerFigure.region), flow: flow) }

    public static func rounded(_ corners: LayerCorners = .theme, inset: EffectLength = 0, smoothness: CGFloat = 1) -> Self { .figures([.rounded(corners, inset: inset, smoothness: smoothness)]) }

    public static func path(_ path: Path, drawnIn size: CGSize? = nil, growth: EffectLength = 0, flow: EffectLength = 0) -> Self {
        .figures([.path(PathOutline(path, drawnIn: size, growth: growth))], flow: flow)
    }

    public static func shape(_ picture: FieldPicture, range: CGFloat) -> Self {
        .figures([.traced(TracedOutline(form: range > 0 ? .level : .distance, range: range > 0 ? .points(range) : 1))], picture: picture)
    }
}

internal struct LayerEdge {
    let source: effect_layer_outline_source
    var regions: [effect_layer_region] = []
    var sides: [effect_layer_side] = []
    var flow: Double = 0
    var picture: FieldPicture? = nil
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension LayerCorners: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.singleValueContainer()
        let (name, radii) = (try stated.decodeIfMatching(String.self), try stated.decodeIfMatching([CGFloat].self))
        switch (name, radii) {
        case ("theme"?, _): self = .theme
        case (_, let radii?): self = .each(try RectangleCornerRadii(stated: radii, at: decoder.codingPath))
        case (_, nil): self = .even(try EffectLength(from: decoder))
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.singleValueContainer()
        switch self {
        case .theme: try stated.encode("theme")
        case .even(let radius): try stated.encode(radius)
        case .each(let radii): try stated.encode(radii.stated)
        }
    }
}

extension RectangleCornerRadii {
    internal var stated: [CGFloat] { [topLeading, topTrailing, bottomTrailing, bottomLeading] }

    internal init(stated: [CGFloat], at path: [any CodingKey]) throws(DecodingError) {
        switch stated.count {
        case 4: self.init(topLeading: stated[0], bottomLeading: stated[3], bottomTrailing: stated[2], topTrailing: stated[1])
        case let count: throw .dataCorrupted(.init(codingPath: path, debugDescription: "\(count) radii, and a rectangle takes 4, clockwise from its leading top"))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerOutline {
    private var figures: [LayerFigure] {
        switch self {
        case .bounds, .content: []
        case .figures(let figures, _, _): figures
        }
    }

    internal var drawing: FieldPicture? {
        switch self {
        case .bounds, .content: nil
        case .figures(_, _, let picture): picture
        }
    }

    internal func drawn(by picture: FieldPicture) -> Self {
        switch self {
        case .bounds, .content: self
        case .figures(let figures, let flow, _): .figures(figures, flow: flow, picture: picture)
        }
    }

    internal var drivers: EffectDriver { figures.reduce([]) { held, figure in held.union(figure.drivers) } }

    internal var liesOverPart: Bool {
        figures.contains { figure in
            switch figure {
            case .region, .drops, .beads, .window, .path, .traced: true
            case .rounded(_, _, _, let part): part != nil
            }
        }
    }

    internal func edge(in frame: EffectFrame) -> LayerEdge {
        switch self {
        case .bounds: return LayerEdge(source: .bounds)
        case .content: return LayerEdge(source: .alpha)
        case .figures(let figures, let flow, let picture):
            var edge = figures.flatMap { figure in figure.edges(in: frame) }.prefix(Int(effect_layer_most_regions)).joined(source: .regions)
            (edge.flow, edge.picture) = (frame.points(flow), picture)
            return edge
        }
    }
}

extension Collection<LayerEdge> {
    internal func joined(source: effect_layer_outline_source) -> LayerEdge {
        reduce(LayerEdge(source: source)) { held, edge in
            var joined = held
            joined.regions += edge.regions.map { region in region.counting(sidesFrom: held.sides.count) }
            joined.sides += edge.sides
            return joined
        }
    }
}

extension LayerEdge {
    internal var shape: effect_layer_shape { effect_layer_shape(source: source, flow: Float(flow), regions: UInt32(regions.count)) }

    internal func rows(after head: RecordRows = RecordRows(), followedBy rest: RecordRows = RecordRows()) -> RecordRows {
        let stride = MemoryLayout<effect_layer_side>.stride
        let written = head.bytes.count + regions.count * MemoryLayout<effect_layer_region>.stride + rest.bytes.count
        let place = (written + stride - 1) / stride
        let rows = head + RecordRows(regions.map { region in region.counting(sidesFrom: place) }) + rest
        return sides.isEmpty ? rows : rows + RecordRows(bytes: Data(count: place * stride - written)) + RecordRows(sides)
    }

    internal func widest(in frame: EffectFrame) -> EffectFrame {
        let side = regions.map { region in min(region.rectangle.z, region.rectangle.w) }.max() ?? 0
        return EffectFrame(size: side > 0 ? .square(side) : frame.bounds.size, context: frame.context, budget: frame.budget)
    }

    internal func offset(by distance: CGSize) -> Self {
        let shift = SIMD2(Float(distance.width), Float(distance.height))
        var moved = self
        moved.regions = regions.map { region in
            var region = region
            region.rectangle += SIMD4(lowHalf: shift, highHalf: .zero)
            return region
        }
        moved.sides = sides.map { side in effect_layer_side(corner: side.corner + shift, bulge: side.bulge, opens: side.opens) }
        return moved
    }
}

extension effect_layer_region {
    fileprivate func counting(sidesFrom first: Int) -> Self {
        var region = self
        region.first_side = sides > 0 ? first_side + UInt32(first) : 0
        return region
    }
}

extension LayerFigure {
    fileprivate var drivers: EffectDriver {
        switch self {
        case .region, .rounded, .window, .path, .traced: []
        case .drops(let drops): drops.center.drivers.union(drops.turnsPerSecond != .zero || drops.spreadsPerSecond != 0 ? .clock : [])
        case .beads(let beads): beads.life > 0 ? .clock : []
        }
    }

    fileprivate func edges(in frame: EffectFrame) -> [LayerEdge] {
        let placed = { (regions: [SurfaceRegion]) in regions.filter(\.isDrawable).map { region in LayerEdge(source: .regions, regions: [region.record(isRTL: frame.context.isRTL)]) } }
        let whole = CGRect(origin: .zero, size: frame.bounds.size)
        return switch self {
        case .region(let region): placed([region])
        case .rounded(let corners, let inset, let smoothness, let part):
            placed([SurfaceRegion((part ?? whole).insetBy(points: frame.points(inset)), radii: corners.radii(in: frame), smoothness: smoothness)])
        case .drops(let drops): placed(drops.regions(in: frame))
        case .beads(let beads): placed(beads.regions(in: frame))
        case .window(let columns, let rows, let bar, let wall, let inset):
            whole.insetBy(points: frame.points(inset)).panes(columns: columns, rows: rows, bar: Float(max(frame.points(bar), 0)), wall: Float(max(frame.points(wall), 0))).map { pane in
                LayerEdge(source: .regions, regions: [pane])
            }
        case .path(let path): path.edges(in: frame)
        case .traced(let traced): [LayerEdge(source: .regions, regions: [traced.record(in: frame)])]
        }
    }
}

extension TracedOutline {
    fileprivate func record(in frame: EffectFrame) -> effect_layer_region {
        var region = SurfaceRegion(self.frame ?? CGRect(origin: .zero, size: frame.bounds.size)).record(isRTL: false)
        region.part = SIMD4(Float(part.minX), Float(part.minY), Float(part.width), Float(part.height))
        (region.range, region.growth, region.tracing) = (Float(frame.points(range)), Float(frame.points(growth)), form)
        return region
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

extension LayerBeads {
    fileprivate func regions(in frame: EffectFrame) -> [SurfaceRegion] {
        let size = frame.bounds.size
        let kept = min(max(count, 0), Int(effect_layer_most_regions))
        let part = { (value: Double) in value - value.rounded(.down) }
        return (0..<kept).map { index in
            let lived = life > 0 ? frame.context.time / life + part(Double(index) * 0.618_033_988_7) : 0.5
            let place = Double(index) + Double(kept) * lived.rounded(.down) + Double(seed % 4096) * 97
            let age = part(lived)
            let shown = life > 0 ? min(1, 4 * age, 10 * (1 - age)) : 1
            let share = pow(part(place * 0.414_213_562_4), max(gathering, 0))
            let radius = shown * (Double(radii.lowerBound) + Double(radii.upperBound - radii.lowerBound) * share)
            let center = CGPoint(x: part(0.5 + place * 0.754_877_666_2) * size.width, y: part(0.5 + place * 0.569_840_291) * size.height)
            return SurfaceRegion.ring(center: center, radii: 0...CGFloat(max(radius, 0)))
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
