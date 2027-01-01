internal import Containers
public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import SwiftUI
public import Vector
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@TaggedCodable(tag: "kind") public enum LayerCorners: Equatable, Sendable {
    case theme
    case even(_ radius: EffectLength)
    case each(topLeading: CGFloat = 0, topTrailing: CGFloat = 0, bottomLeading: CGFloat = 0, bottomTrailing: CGFloat = 0)

    fileprivate func radii(in frame: EffectFrame) -> RectangleCornerRadii {
        switch self {
        case .theme: .init(even: CGFloat(frame.context.theme.cornerRadius))
        case .even(let radius): .init(even: max(frame.points(radius), 0))
        case .each(let topLeading, let topTrailing, let bottomLeading, let bottomTrailing):
            .init(topLeading: topLeading, bottomLeading: bottomLeading, bottomTrailing: bottomTrailing, topTrailing: topTrailing)
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerDrops: Equatable, Sendable {
    public var count: Int = 3
    public var radius: EffectLength = 18
    public var orbit: EffectLength = 34
    public var center: LayerPosition = .fixed(.center)
    public var turnsPerSecond: SIMD2<Double> = SIMD2(repeating: 0.143)
    public var spreadsPerSecond: Double = 0.024

    fileprivate func regions(in frame: EffectFrame) -> [effect_layer_region] {
        let context = frame.context
        let middle = center.point(in: frame.bounds.size, following: context.decorativeInteraction)
        let reach = frame.points(orbit) * (center.drivers.isEmpty ? 1 : 1 - Double(context.decorativeInteraction.presence))
        let turns = SIMD2(context.cycle(turnsPerSecond.x), context.cycle(turnsPerSecond.y))
        let step = 1 / Double(max(count, 1)) + context.cycle(spreadsPerSecond)
        let radii = 0...CGFloat(frame.points(radius))
        return (0..<count).map { index in
            let place = 2 * Double.pi * (turns + Double(index) * step)
            return .ring(center: CGPoint(x: middle.x + reach * cos(place.x), y: middle.y + reach * sin(place.y)), radii: radii)
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerBeads: Equatable, Sendable {
    public var count: Int = 160
    public var radii: ClosedRange<CGFloat> = 1.5...9
    public var gathering: Double = 3
    public var life: Double = 6
    public var fade: SIMD2<Double> = SIMD2(0.25, 0.1)
    public var seed: UInt32 = 0

    fileprivate func regions(in frame: EffectFrame) -> [effect_layer_region] {
        let size = frame.bounds.size
        return (0..<count).map { index in
            let lived = life > 0 ? frame.context.time / life + simd_fract(Double(index) * 0.618_033_988_7) : 0.5
            let place = Double(index) + Double(count) * lived.rounded(.down) + Double(seed) * 97
            let age = simd_fract(lived)
            let shown = life > 0 ? min(1, fade.x > 0 ? age / fade.x : 1, fade.y > 0 ? (1 - age) / fade.y : 1) : 1
            let share = pow(simd_fract(place * 0.414_213_562_4), max(gathering, 0))
            let radius = shown * (Double(radii.lowerBound) + Double(radii.upperBound - radii.lowerBound) * share)
            let center = CGPoint(x: simd_fract(0.5 + place * 0.754_877_666_2) * size.width, y: simd_fract(0.5 + place * 0.569_840_291) * size.height)
            return .ring(center: center, radii: 0...CGFloat(max(0, radius)))
        }
    }
}

@TaggedCodable(tag: "kind") public enum LayerFigure: Equatable, Sendable {
    case region(_ region: effect_layer_region)
    case rounded(_ corners: LayerCorners = .theme, inset: EffectLength = 0, smoothness: CGFloat = 1, within: CGRect? = nil)
    case traced(_ form: effect_layer_tracing = .distance, range: EffectLength = 1, part: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1), within: CGRect? = nil, growth: EffectLength = 0)
    case drops(LayerDrops)
    case beads(LayerBeads)
    case window(columns: Int = 2, rows: Int = 2, bar: EffectLength = 4, wall: EffectLength = .share(1), inset: EffectLength = 0)
    case path(PathOutline)

    fileprivate var followsLayer: Bool {
        switch self {
        case .rounded(_, _, _, let part): part == nil
        case .region, .drops, .beads, .window, .path, .traced: false
        }
    }

    fileprivate func counts(in frame: EffectFrame) throws(RenderingError) -> (regions: Int, sides: Int) {
        switch self {
        case .region(let region):
            try RenderingError.require(region.sides == 0, .invalid, at: "outline.figures", stating: "A region drawn by sides needs its path")
            return (1, 0)
        case .rounded, .traced: return (1, 0)
        case .path(let path): return path.counts
        case .drops(let drops):
            try RenderingError.require((0..<Double.infinity).contains(frame.points(drops.radius)), .invalid, at: "drops.radius", stating: "Drops need a finite nonnegative radius")
            return (drops.count, 0)
        case .beads(let beads):
            try RenderingError.require(beads.radii.lowerBound >= 0 && beads.radii.upperBound.isFinite, .invalid, at: "beads.radii", stating: "Beads need finite nonnegative radii")
            return (beads.count, 0)
        case .window(let columns, let rows, _, _, _):
            try RenderingError.require(count: columns, within: 0...Int(UInt8.max), at: "outline.columns")
            try RenderingError.require(count: rows, within: 0...Int(UInt8.max), at: "outline.rows")
            return (Int(effect_layer_window_bars(UInt8(columns), UInt8(rows))), 0)
        }
    }

    fileprivate var drivers: EffectDriver {
        switch self {
        case .region, .rounded, .window, .path, .traced: []
        case .drops(let drops): drops.center.drivers.union(drops.turnsPerSecond != .zero || drops.spreadsPerSecond != 0 ? .clock : [])
        case .beads(let beads): beads.life > 0 ? .clock : []
        }
    }

    public static func glyph(_ glyph: Int, in atlas: GlyphAtlas, frame: CGRect, growth: EffectLength = 0) throws(RenderingError) -> Self {
        try RenderingError.require(atlas.frames.indices.contains(glyph), .parameters)
        let (tile, sheet) = (atlas.tile, atlas.texture)
        let size = CGSize(width: CGFloat(tile.x) / CGFloat(sheet.width), height: CGFloat(tile.y) / CGFloat(sheet.height))
        let part = CGRect(origin: CGPoint(x: CGFloat(glyph % atlas.columns) * size.width, y: CGFloat(glyph / atlas.columns) * size.height), size: size)
        return .traced(.multichannel, range: .points(Double(min(frame.width / CGFloat(tile.x), frame.height / CGFloat(tile.y)))), part: part, within: frame, growth: growth)
    }

    fileprivate func edge(in frame: EffectFrame) -> LayerEdge {
        let whole = CGRect(origin: .zero, size: frame.bounds.size)
        let placed = { (regions: [effect_layer_region]) in LayerEdge(source: .regions, regions: regions.filter(\.isDrawable).map { region in region.mirrored(in: frame.context) }) }
        return switch self {
        case .region(let region): placed([region.with { region in region.first_side = 0 }])
        case .rounded(let corners, let inset, let smoothness, let part):
            placed([effect_layer_region((part ?? whole).insetBy(points: frame.points(inset)), radii: corners.radii(in: frame), smoothness: smoothness)])
        case .traced(let form, let range, let part, let place, let growth):
            LayerEdge(
                source: .regions,
                regions: [
                    effect_layer_region(place ?? whole).with { region in
                        region.part = SIMD4(Float(part.minX), Float(part.minY), Float(part.width), Float(part.height))
                        (region.range, region.growth, region.tracing) = (Float(frame.points(range)), Float(frame.points(growth)), form)
                    }
                ])
        case .drops(let drops): placed(drops.regions(in: frame))
        case .beads(let beads): placed(beads.regions(in: frame))
        case .window(let columns, let rows, let bar, let wall, let inset):
            LayerEdge(
                source: .regions,
                regions: whole.insetBy(points: frame.points(inset)).panes(columns: columns, rows: rows, bar: Float(max(frame.points(bar), 0)), wall: Float(max(frame.points(wall), 0))))
        case .path(let path): path.edge(in: frame)
        }
    }
}

@TaggedCodable(tag: "kind") public enum LayerOutline: Equatable, Sendable {
    case bounds
    case content
    case figures(_ figures: [LayerFigure], flow: EffectLength = 0, picture: FieldPicture? = nil)

    public static let picture = Self.figures([.traced()])

    var drawing: FieldPicture? { stated.drawing }
    var authoredColors: [EffectColor] { drawing?.authoredColors ?? [] }
    var drivers: EffectDriver { EffectDriver(stated.figures.map(\.drivers)).union(stated.drawing?.drivers ?? []) }
    var liesOverPart: Bool { stated.figures.contains { figure in !figure.followsLayer } }

    private var stated: (source: effect_layer_outline_source, figures: [LayerFigure], flow: EffectLength, drawing: FieldPicture?) {
        switch self {
        case .bounds: (.bounds, [], 0, nil)
        case .content: (.alpha, [], 0, nil)
        case .figures(let figures, let flow, let picture): (.regions, figures, flow, picture)
        }
    }

    public static func region(_ region: effect_layer_region) -> Self { .figures([.region(region)]) }
    public static func joined(_ regions: [effect_layer_region], flow: EffectLength) -> Self { .figures(regions.map(LayerFigure.region), flow: flow) }
    public static func rounded(_ corners: LayerCorners = .theme, inset: EffectLength = 0, smoothness: CGFloat = 1) -> Self { .figures([.rounded(corners, inset: inset, smoothness: smoothness)]) }

    public static func path(_ path: Path, drawnIn size: CGSize? = nil, growth: EffectLength = 0, flow: EffectLength = 0) -> Self {
        .figures([.path(PathOutline(path, drawnIn: size, growth: growth))], flow: flow)
    }

    public static func glyph(_ glyph: Int, in atlas: GlyphAtlas, frame: CGRect, growth: EffectLength = 0) throws(RenderingError) -> Self {
        .figures([try .glyph(glyph, in: atlas, frame: frame, growth: growth)], picture: .texture(atlas.texture))
    }

    public static func shape(_ picture: FieldPicture, range: CGFloat) -> Self { .figures([range > 0 ? .traced(.level, range: .points(range)) : .traced()], picture: picture) }

    func drawn(by picture: FieldPicture) -> Self { stated.source == .regions ? .figures(stated.figures, flow: stated.flow, picture: picture) : self }

    func edge(in frame: EffectFrame) -> LayerEdge {
        let figures = stated.figures
        do throws(RenderingError) {
            let counts = try figures.folded(from: (regions: 0, sides: 0)) { total, figure throws(RenderingError) in
                let count = try figure.counts(in: frame)
                try RenderingError.require(count: count.regions, within: 0...(Int(effect_layer_most_regions) - total.regions), at: "outline.figures", of: "regions")
                try RenderingError.require(count: count.sides, within: 0...(Int(effect_layer_most_sides) - total.sides), at: "outline.figures", of: "sides")
                return (total.regions + count.regions, total.sides + count.sides)
            }
            var edge = figures.lazy.map { figure in figure.edge(in: frame) }.joined(source: stated.source, reserving: counts)
            (edge.flow, edge.picture) = (frame.points(stated.flow), stated.drawing)
            return edge
        } catch { return LayerEdge(source: stated.source, refusal: error) }
    }
}

struct LayerEdge: Sendable {
    let source: effect_layer_outline_source
    var regions: [effect_layer_region] = []
    var sides: [effect_layer_side] = []
    var flow: Double = 0
    var picture: FieldPicture? = nil
    var refusal: RenderingError? = nil

    var shape: effect_layer_shape { effect_layer_shape(source: source, flow: Float(flow), regions: UInt32(regions.count)) }

    func rows(after head: RecordRows = RecordRows(), followedBy rest: RecordRows = RecordRows()) -> RecordRows {
        let before = UInt32(head.bytes.count + regions.count * MemoryLayout<effect_layer_region>.stride + rest.bytes.count)
        let placed = sides.isEmpty ? regions : regions.map { region in region.with { region in region.first_side = before + region.first_side * UInt32(MemoryLayout<effect_layer_side>.stride) } }
        let rows = head + RecordRows(placed) + rest
        return sides.isEmpty ? rows : rows + RecordRows(sides)
    }

    func widest(in frame: EffectFrame) -> EffectFrame {
        let side = regions.map { region in min(region.rectangle.z, region.rectangle.w) }.max() ?? 0
        return EffectFrame(size: side > 0 ? .square(side) : frame.bounds.size, context: frame.context, budget: frame.budget)
    }

    consuming func placed(scaledBy scale: Float = 1, movedBy shift: SIMD2<Float>, growth: Float? = nil) -> Self {
        regions = regions.map { region in
            region.with { region in
                region.rectangle = scale * region.rectangle + SIMD4(lowHalf: shift, highHalf: .zero)
                region.growth = growth ?? region.growth
            }
        }
        sides = sides.map { side in effect_layer_side(corner: scale * side.corner + shift, bulge: side.bulge, opens: side.opens) }
        return self
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_layer_region {
    public init(_ frame: CGRect, radii: RectangleCornerRadii = .init(), smoothness: CGFloat = 1, hole: CGFloat = 0, arc: (middle: Angle, width: Angle)? = nil, rounding: CGFloat = 0) {
        self.init()
        rectangle = SIMD4(Float(frame.minX), Float(frame.minY), Float(frame.width), Float(frame.height))
        self.radii = SIMD4(Float(radii.topLeading), Float(radii.topTrailing), Float(radii.bottomLeading), Float(radii.bottomTrailing))
        self.arc = arc.map { arc in SIMD2(Float(arc.middle.degrees / 360 + 0.25), Float(arc.width.degrees / 360)) } ?? .zero
        self.hole = arc.map { arc in arc.width.degrees <= 0 } ?? false ? 1 : Float(hole)
        (self.smoothness, self.rounding) = (Float(smoothness), Float(rounding))
    }

    public init(_ frame: CGRect, radius: CGFloat, smoothness: CGFloat = 1) { self.init(frame, radii: .init(even: radius), smoothness: smoothness) }

    public var frame: CGRect { CGRect(x: CGFloat(rectangle.x), y: CGFloat(rectangle.y), width: CGFloat(rectangle.z), height: CGFloat(rectangle.w)) }
    var isDrawable: Bool { rectangle.isFinite && min(rectangle.z, rectangle.w) > 0 && hole < 1 }

    public static func ring(center: CGPoint, radii: ClosedRange<CGFloat>, arc: (middle: Angle, width: Angle)? = nil, rounding: CGFloat = 0) -> Self {
        let outer = radii.upperBound
        let frame = CGRect(x: center.x - outer, y: center.y - outer, width: 2 * outer, height: 2 * outer)
        return Self(frame, radii: .init(even: outer), smoothness: 0, hole: outer > 0 ? radii.lowerBound / outer : 0, arc: arc, rounding: rounding)
    }

    fileprivate func mirrored(in context: EffectContext) -> Self { context.isRTL ? with { region in (region.radii, region.arc.x) = (SIMD4(radii.y, radii.x, radii.w, radii.z), -arc.x) } : self }
}

extension Sequence<LayerEdge> {
    func joined(source: effect_layer_outline_source, reserving counts: (regions: Int, sides: Int) = (0, 0)) -> LayerEdge {
        var joined = LayerEdge(source: source)
        joined.regions.reserveCapacity(counts.regions)
        joined.sides.reserveCapacity(counts.sides)
        forEach { edge in
            let first = UInt32(joined.sides.count)
            joined.regions.append(contentsOf: edge.regions.lazy.map { region in region.with { region in region.first_side += first } })
            joined.sides.append(contentsOf: edge.sides)
            joined.refusal = joined.refusal ?? edge.refusal
        }
        return joined
    }
}

extension RectangleCornerRadii { fileprivate init(even radius: CGFloat) { self.init(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius) } }

extension CGRect {
    fileprivate func insetBy(points: Double) -> Self { points < min(width, height) / 2 ? insetBy(dx: points, dy: points) : .null }

    fileprivate func panes(columns: Int, rows: Int, bar: Float, wall: Float) -> [effect_layer_region] {
        let (across, down) = (UInt8(columns), UInt8(rows))
        let opening = SIMD4(Float(minX), Float(minY), Float(width), Float(height))
        return isNull || isEmpty ? [] : (0..<UInt16(effect_layer_window_bars(across, down))).map { index in effect_layer_window_bar(opening, across, down, bar, wall, index) }
    }
}
