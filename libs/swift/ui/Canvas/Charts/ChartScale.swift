internal import Algorithms
public import Charts
internal import Foundation
public import Interface
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartScale<Value: Hashable & Sendable>: Hashable, Sendable {
    public var projection: NumericScale.Position
    public var ticks: [Value]?

    public init(_ projection: NumericScale.Position = .linear, ticks: [Value]? = nil) { (self.projection, self.ticks) = (projection, ticks) }

    public var type: ScaleType {
        switch Value.self {
        case is Date.Type: .date
        case is String.Type: .category
        default: projection == .logarithmic ? .log : .linear
        }
    }
}

struct ChartAxes: Sendable {
    var position = ChartScale<Double>()
    var value = ChartScale<Double>()

    var isLinear: Bool { position.projection == .linear && value.projection == .linear }

    func grid(in style: ChartStyle, along axis: Axis) -> Self {
        let x = style.xAxis != .hidden && style.grid.axes.contains(.horizontal)
        let y = style.yAxis != .hidden && style.grid.axes.contains(.vertical)
        let (places, values) = axis == .horizontal ? (x, y) : (y, x)
        return Self(position: places ? position : ChartScale(position.projection), value: values ? value : ChartScale(value.projection))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartScale where Value == Double {
    public static func logarithmic(in domain: ClosedRange<Double>, base: Double = 10) -> Self {
        let lower = log(domain.lowerBound) / log(base)
        let upper = log(domain.upperBound) / log(base)
        let values = lower.isFinite && upper.isFinite && base.isFinite && base >= 2 ? stride(from: floor(lower), through: ceil(upper), by: 1).map { pow(base, $0) }.filter(domain.contains) : []
        return Self(.logarithmic, ticks: values.isEmpty ? nil : values)
    }

    public static func wholeTicks(in domain: ClosedRange<Double>, unit: Double, intervals: Int, dense: Int = 0, base: Int = 2) -> [(count: Int, value: Double)] {
        let limit = domain.upperBound / unit
        switch Int(exactly: limit.rounded(.down)) {
        case let end? where end > 0 && unit > 0 && domain.lowerBound > 0 && intervals > 0 && base >= 2:
            let crowded = 1 / expm1(log(domain.upperBound / domain.lowerBound) / Double(intervals))
            let first = max(1, Int(exactly: (domain.lowerBound / unit).rounded(.down)) ?? 1)
            let last = min(end, max(dense, Int(exactly: crowded.rounded(.up)) ?? end))
            let local = first <= last ? Array(first...last) : []
            let powers = sequence(first: 1) { $0 <= end / base ? $0 * base : nil }.drop { $0 <= last }
            return (local + powers).compactMap { count in
                let value = Double(count) * unit
                return domain.contains(value) ? (count, value) : nil
            }
        default: return []
        }
    }

    public func samples(in domain: ClosedRange<Double>, intervals: Int, including knots: [Double] = []) -> [Double] {
        let scale = projection == .linear ? NumericScale(in: domain) : NumericScale.logarithmic(domain)
        let steps = max(1, intervals)
        return Set((0...steps).map { scale.value(at: Double($0) / Double(steps)) }).union(knots.filter(domain.contains)).sorted()
    }

    var transform: (@Sendable (Double) -> Double)? {
        switch projection {
        case .linear: nil
        case .logarithmic: { @Sendable (value: Double) in log10(value) }
        }
    }

    func admits(_ value: Double) -> Bool { value.isFinite && (projection == .linear || value > 0) }

    func ticks(in range: ClosedRange<Double>) -> [Double]? { ticks.map { Set($0.lazy.filter { admits($0) && range.contains($0) }).sorted() } }

    func leading(for place: Double, after leading: Double, length: Double, visible: ClosedRange<Double>?, within range: ClosedRange<Double>) -> Double? {
        let window = visible.flatMap { $0.lowerBound < $0.upperBound ? $0 : nil }
        return NumericScale(in: range, position: projection).flatMap { axis in
            let first = axis.fraction(of: window?.lowerBound ?? leading)
            let last = window.map { axis.fraction(of: $0.upperBound) } ?? (first + axis.fraction(of: range.lowerBound + length))
            let target = axis.fraction(of: place)
            return target < first ? place : target > last ? axis.value(at: first + (target - last)) : nil
        }
    }

    func limits(_ requested: ClosedRange<Double>?) -> ClosedRange<Double>? { requested.flatMap { admits($0.lowerBound) && admits($0.upperBound) ? $0 : nil } }

    func domain(_ requested: ClosedRange<Double>?, covering extent: ClosedRange<Double>?, baseline: Bool = false) -> ClosedRange<Double> {
        let stated = limits(requested)
        let range = stated ?? extent ?? ticks?.filter(admits).extent
        switch (projection, range) {
        case (.linear, _): return (range ?? 0...1).widened
        case (.logarithmic, nil): return 1...10
        case (.logarithmic, let range?):
            let (low, high) = (range.lowerBound, range.upperBound)
            let lower = low == high || baseline && stated == nil ? max(.leastNonzeroMagnitude, low / 2) : low
            let upper = low == high ? min(.greatestFiniteMagnitude, high * 2) : high
            return lower...upper
        }
    }
}

extension ChartData {
    func projected(
        for style: SeriesPlotStyle, positions: ChartScale<Position.PrimitivePlottable>, values: ChartScale<Double>, within domain: ClosedRange<Position.PrimitivePlottable>?
    ) -> (data: Self, axes: ChartAxes) {
        let base = origin == nil ? self : relative(to: domain?.lowerBound ?? origin)
        let axes = base.axes(for: style, positions: positions, values: values)
        let data = base.plotted(on: axes)
        let remapped = positions.ticks != nil && data.isBanded(on: style.layout.position) && data.supplied.count != supplied.count
        return (data, remapped ? data.axes(for: style, positions: positions, values: values) : axes)
    }

    func axes(for style: SeriesPlotStyle, positions: ChartScale<Position.PrimitivePlottable>, values: ChartScale<Double>) -> ChartAxes {
        let axis = style.layout.position
        let projection: NumericScale.Position = Self.isNumeric && axis == .horizontal && origin == nil ? positions.projection : .linear
        let position = ChartScale(projection, ticks: positions.ticks?.compactMap { offset(of: $0, on: axis) })
        return ChartAxes(position: position, value: style.layout.usesNativeStack ? ChartScale(.linear, ticks: values.ticks) : values)
    }

    func offsetRange(of domain: ClosedRange<Position.PrimitivePlottable>?, along axis: Axis, on scale: ChartScale<Double>) -> ClosedRange<Double>? {
        (isBanded(on: axis) ? nil : domain).flatMap { domain in
            switch (offset(of: domain.lowerBound), offset(of: domain.upperBound)) {
            case (let low?, let high?) where low <= high && scale.admits(low) && scale.admits(high): low...high
            default: nil
            }
        }
    }

    @MainActor func ranges(
        on axes: ChartAxes, style: SeriesPlotStyle, positions: ChartDimension<Position>, values: ChartDimension<Double>, positionDomain: ClosedRange<Position.PrimitivePlottable>?,
        valueDomain: ClosedRange<Double>?, guides: [ChartGuide<Position>] = [], bars: ClosedRange<Double>? = nil, limits: ChartDomains.AxisLimits? = nil
    ) -> (position: ClosedRange<Double>, value: ClosedRange<Double>) {
        let banded = isBanded(on: style.layout.position)
        let places = guides.compactMap { guide in place(of: guide.anchor, on: style.layout.position) }
        let (baseline, edges): (Bool, ClosedRange<Double>?) =
            switch style {
            case .bars: (true, barEnds)
            case .line(_, let area, _, _, _): (area, nil)
            case .points: (false, nil)
            }
        let ends = [offsetRange, edges, positions.span].compacted().flatMap { [$0.lowerBound, $0.upperBound] }
        let span: ClosedRange<Double>? =
            switch style {
            case .bars(_, let stacking?) where stacking != .unstacked && bars == nil && valueDomain == nil:
                self.bars(inBands: banded, stacking: stacking, filling: 1).lazy.flatMap { [$0.along.lowerBound, $0.along.upperBound] }.extent
            default: bars
            }
        let levels = [span, values.span].compacted().flatMap { [$0.lowerBound, $0.upperBound] }
        let observed = style.layout.usesNativeStack ? nil : extremes
        let samples = [observed?.min.value, observed?.max.value, baseline ? 0 : nil].compacted()
        let across = (ends + places.filter { !$0.isLevel }.map(\.place)).filter(axes.position.admits).extent
        let up = (levels + samples + places.filter(\.isLevel).map(\.place)).filter(axes.value.admits).extent
        let offsets = self.positions.lazy.compactMap(offset(of:))
        let ordinates = series.lazy.flatMap { $0.occurrences.lazy.compactMap(\.value) }
        let valueAxis: Axis = style.layout.position.dimensions.cross
        let x = banded ? nil : offsetRange(of: positionDomain, along: style.layout.position, on: axes.position) ?? limits?.fitted(offsets, on: style.layout.position, suggesting: across)
        let y = valueDomain ?? (style.layout.usesNativeStack ? limits?.fitted(levels, on: valueAxis, suggesting: up) : limits?.fitted(ordinates, on: valueAxis, suggesting: up))
        let position = banded ? -0.5...(Double(supplied.count) - 0.5) : axes.position.domain(x, covering: across, baseline: edges.map { $0.lowerBound <= 0 } == true)
        return (position, axes.value.domain(y, covering: up, baseline: baseline))
    }

    func scrollLength(in range: ClosedRange<Double>, on scale: ChartScale<Double>, spacing: CGFloat, width: CGFloat, limit: CGFloat) -> Double? {
        func projectedWidth(_ axis: NumericScale) -> CGFloat? {
            let places = positions.lazy.compactMap(offset(of:)).filter(range.contains).map(axis.fraction(of:))
            let steps = places.adjacentPairs().lazy.compactMap { lower, upper -> Double? in upper > lower ? upper - lower : nil }
            let closest = steps.min()
            return closest.map { min(limit, spacing / CGFloat($0)) }
        }
        let fits = width > 0 && width < limit && spacing > 0 && limit.isFinite && spacing.isFinite
        let axis = fits ? NumericScale(in: range, position: scale.projection) : nil
        return axis.flatMap { axis -> Double? in
            let cached = scale.projection == .linear && (Self.isCategorical || offsetRange == range)
            let full = cached ? scrollWidth(spacing: spacing, limit: limit) : projectedWidth(axis)
            return full.flatMap { extent -> Double? in
                let fraction = Double(width / extent)
                let span = range.upperBound - range.lowerBound
                let linear = span.isFinite ? span * fraction : range.halfSpan * fraction * 2
                let length = scale.projection == .linear ? linear : axis.value(at: fraction) - range.lowerBound
                return width < extent && length > 0 && length.isFinite ? length : nil
            }
        }
    }
}
