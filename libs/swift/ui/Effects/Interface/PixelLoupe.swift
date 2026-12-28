internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PixelLoupe: DrawnEffect {
    @MemberwiseInit(.public) public struct Lens: Equatable, Sendable {
        public var center: LayerPosition
        public var zoom: CGFloat
        public var outline: LayerOutline = .rounded()
        public var offset: CGSize? = nil
        public var bezel: EffectLength = 0
        public var marked: SIMD2<Int32> = .zero
    }

    public var lenses: [Lens]
    public var picture: Image? = nil
    public var squares: ClosedRange<Float> = 5...7
    public var grid: Color? = nil
    public var mark: Color = .white
    public var line: EffectLength? = nil
    public var backing: Color = .clear

    public var drivers: EffectDriver { lenses.reduce([]) { held, lens in held.union(lens.center.drivers).union(lens.outline.drivers) } }
    public var authoredColors: Set<Color> { .stated(grid, mark, backing) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let isIncreased = context.contrast == .increased
        let placed = lenses.prefix(Int(effect_loupe_most_lenses)).map { lens in lens.placed(in: frame) }
        let firsts = placed.reductions(0) { first, lens in first + lens.edge.regions.count }
        let records = zip(placed, firsts).map { lens, first in lens.record(after: first) }
        var record = effect_loupe()
        record.grid = context.resolveLinearSRGB(grid ?? .black.opacity(isIncreased ? 1 : 0.5))
        (record.mark, record.backing) = (context.resolveLinearSRGB(mark), context.resolveLinearSRGB(backing))
        record.onset = SIMD2(squares.lowerBound, squares.upperBound)
        record.line = Float(line.map(frame.points) ?? (isIncreased ? 2 : 1) * Double(context.pixelLength))
        (record.lenses, record.pictured) = (UInt32(records.count), picture == nil ? 0 : 1)
        let (reach, spread) = placed.reduce((CGSize.zero, CGSize.zero)) { held, lens in (held.0.covering(lens.reach), held.1.covering(lens.spread)) }
        return EffectDraw(
            InterfaceMark.loupe, record, payload: Data(elements: records) + Data(elements: placed.flatMap(\.edge.regions)), images: placed.map(\.edge.image) + [picture],
            reach: picture == nil ? reach : .zero, spread: spread)
    }
}

extension PixelLoupe.Lens {
    fileprivate struct Placed {
        let edge: LayerEdge
        let center: CGPoint
        let anchor: CGPoint
        let zoom: CGFloat
        let bezel: Double
        let marked: SIMD2<Int32>
        let reach: CGSize
        let spread: CGSize

        func record(after first: Int) -> effect_loupe_lens {
            effect_loupe_lens(
                center: SIMD2(Float(center.x), Float(center.y)), anchor: SIMD2(Float(anchor.x), Float(anchor.y)), marked: SIMD2<Float>(marked), zoom: Float(zoom), bezel: Float(max(0, bezel)),
                source: edge.source, flow: Float(edge.flow), first_region: UInt32(first), regions: UInt32(edge.regions.count))
        }
    }

    fileprivate func placed(in frame: EffectFrame) -> Placed {
        let size = frame.bounds.size
        let whole = SIMD4(0, 0, Float(size.width), Float(size.height))
        var edge = outline.edge(in: frame)
        let extent = edge.regions.dropFirst().reduce(edge.regions.first?.rectangle ?? whole) { held, region in effect_layer_bounds_joined(held, region.rectangle) }
        let drawn = CGRect(x: CGFloat(extent.x), y: CGFloat(extent.y), width: CGFloat(extent.z), height: CGFloat(extent.w))
        let asked = center.point(in: size, following: frame.context.interaction)
        let looked = CGPoint(x: asked.x.isFinite ? asked.x : drawn.midX, y: asked.y.isFinite ? asked.y : drawn.midY)
        let moved = offset.map { offset in CGSize(width: looked.x + offset.width - drawn.midX, height: looked.y + offset.height - drawn.midY) } ?? .zero
        edge.regions = edge.regions.map { region in
            var shifted = region
            shifted.rectangle += SIMD4(Float(moved.width), Float(moved.height), 0, 0)
            return shifted
        }
        let shown = drawn.offsetBy(dx: moved.width, dy: moved.height)
        let zoom = zoom.isFinite ? max(1, zoom) : 1
        let shrunk = (1 - 1 / zoom) / 2
        let margin = 2.5 * frame.context.pixelLength
        return Placed(
            edge: edge, center: looked, anchor: CGPoint(x: shown.midX, y: shown.midY), zoom: zoom, bezel: frame.points(bezel), marked: marked,
            reach: CGSize(width: abs(looked.x - shown.midX) + shown.width * shrunk + margin, height: abs(looked.y - shown.midY) + shown.height * shrunk + margin),
            spread: CGSize(width: max(0, -shown.minX, shown.maxX - size.width), height: max(0, -shown.minY, shown.maxY - size.height)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize { fileprivate func covering(_ other: Self) -> Self { Self(width: max(width, other.width), height: max(height, other.height)) } }
