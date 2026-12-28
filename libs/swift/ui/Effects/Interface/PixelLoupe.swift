internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import MemberwiseInit
public import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct PixelLoupe: DrawnEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Lens: Equatable, Sendable {
        public var center: LayerPosition
        public var zoom: CGFloat
        public var outline: LayerOutline = .rounded()
        public var offset: CGSize? = nil
        public var bezel: EffectLength = 0
        public var marked: SIMD2<Int32> = .zero
    }

    public var lenses: [Lens]
    public var picture: FieldPicture? = nil
    public var squares: ClosedRange<Float> = 5...7
    public var grid: EffectColor? = nil
    public var mark: EffectColor = .white
    public var line: EffectLength? = nil
    public var backing: EffectColor = .clear

    public var drivers: EffectDriver { EffectDriver(lenses.flatMap { lens in [lens.center.drivers, lens.outline.drivers] }).union(picture?.drivers ?? []) }
    public var authoredColors: [EffectColor] { [grid, mark, backing].compactMap(\.self) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let isIncreased = context.contrast == .increased
        let placed = lenses.prefix(Int(effect_loupe_most_lenses)).map { lens in lens.placed(in: frame) }
        let firsts = placed.reductions(0) { first, lens in first + lens.edge.regions.count }
        let records = zip(placed, firsts).map { lens, first in lens.record(after: first) }
        var record = effect_loupe()
        record.grid = (grid ?? .black.opacity(isIncreased ? 1 : 0.5)).sRGB(in: context)
        (record.mark, record.backing) = (mark.sRGB(in: context), backing.sRGB(in: context))
        record.onset = SIMD2(squares.lowerBound, squares.upperBound)
        record.line = Float(line.map(frame.points) ?? (isIncreased ? 2 : 1) * Double(context.pixelLength))
        (record.lenses, record.pictured) = (UInt32(records.count), picture == nil ? 0 : 1)
        let (reach, spread) = placed.reduce((CGSize.zero, CGSize.zero)) { held, lens in (held.0.covering(lens.reach), held.1.covering(lens.spread)) }
        let shown = (placed.map(\.edge.picture) + [picture]).shared
        return EffectDraw(
            record, payload: placed.map(\.edge).joined(source: .regions).rows(after: RecordRows(records)), picture: shown.picture, reach: picture == nil ? reach : .zero, spread: spread,
            refusal: shown.refusal)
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
                center: SIMD2(Float(center.x), Float(center.y)), anchor: SIMD2(Float(anchor.x), Float(anchor.y)), marked: SIMD2<Float>(marked), zoom: Float(zoom), bezel: Float(bezel),
                shape: edge.shape, first_region: UInt32(first))
        }
    }

    fileprivate func placed(in frame: EffectFrame) -> Placed {
        let size = frame.bounds.size
        let whole = SIMD4(0, 0, Float(size.width), Float(size.height))
        let edge = outline.edge(in: frame)
        let extent = edge.regions.dropFirst().reduce(edge.regions.first?.rectangle ?? whole) { held, region in effect_layer_bounds_joined(held, region.rectangle) }
        let drawn = CGRect(x: CGFloat(extent.x), y: CGFloat(extent.y), width: CGFloat(extent.z), height: CGFloat(extent.w))
        let asked = center.point(in: size, following: frame.context.interaction)
        let looked = CGPoint(x: asked.x.isFinite ? asked.x : drawn.midX, y: asked.y.isFinite ? asked.y : drawn.midY)
        let moved = offset.map { offset in CGSize(width: looked.x + offset.width - drawn.midX, height: looked.y + offset.height - drawn.midY) } ?? .zero
        let shown = drawn.offsetBy(dx: moved.width, dy: moved.height)
        let shrunk = (1 - 1 / max(1, zoom)) / 2
        let margin = 2.5 * frame.context.pixelLength
        return Placed(
            edge: edge.placed(movedBy: SIMD2(Float(moved.width), Float(moved.height))), center: looked, anchor: CGPoint(x: shown.midX, y: shown.midY), zoom: zoom, bezel: frame.points(bezel),
            marked: marked, reach: CGSize(width: abs(looked.x - shown.midX) + shown.width * shrunk + margin, height: abs(looked.y - shown.midY) + shown.height * shrunk + margin),
            spread: CGSize(width: max(0, -shown.minX, shown.maxX - size.width), height: max(0, -shown.minY, shown.maxY - size.height)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize { fileprivate func covering(_ other: Self) -> Self { Self(width: max(width, other.width), height: max(height, other.height)) } }
