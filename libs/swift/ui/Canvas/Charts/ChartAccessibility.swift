internal import Accessibility
internal import Algorithms
public import Charts
public import Foundation
internal import Interface
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ChartSpeech: AXChartDescriptorRepresentable {
    let title: String
    let valueTitle: String
    let valueRange: ClosedRange<Double>
    let valueText: @Sendable (Double) -> String
    let layoutDirection: LayoutDirection
    var positionAxis: Axis = .horizontal
    var valueScale = ChartScale<Double>()
    let content: @Sendable () -> (positions: any AXDataAxisDescriptor, series: [AXDataSeriesDescriptor], summary: String?)

    func makeChartDescriptor() -> AXChartDescriptor {
        let (positions, series, summary) = content()
        let values = Self.numbers(valueTitle, over: valueRange, scale: valueScale, text: valueText)
        let descriptor = AXChartDescriptor(title: title, summary: summary, xAxis: positions, yAxis: values, additionalAxes: [], series: series)
        descriptor.contentDirection = positionAxis == .vertical ? .topToBottom : layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        return descriptor
    }

    func updateChartDescriptor(_ descriptor: AXChartDescriptor) {
        let next = makeChartDescriptor()
        descriptor.title = next.title
        descriptor.summary = next.summary
        descriptor.xAxis = next.xAxis
        descriptor.yAxis = next.yAxis
        descriptor.series = next.series
        descriptor.contentDirection = next.contentDirection
    }

    static func numbers(
        _ title: String, over range: ClosedRange<Double>, scale: ChartScale<Double> = .init(), relativeTo origin: Double = 0, text: @escaping @Sendable (Double) -> String
    ) -> AXNumericDataAxisDescriptor {
        let domain = scale.domain(range, covering: nil)
        let grid = scale.ticks(in: domain)?.map { $0 - origin } ?? []
        let axis = AXNumericDataAxisDescriptor(title: title, range: (domain.lowerBound - origin)...(domain.upperBound - origin), gridlinePositions: grid) { text(origin + $0) }
        axis.scaleType = scale.projection == .logarithmic ? .log10 : .linear
        return axis
    }

    static func categories(_ names: [String], in locale: Locale) -> [String] {
        Set(names).count == names.count ? names : names.enumerated().map { index, name in numbered(name, at: index, in: locale) }
    }

    static func numbered(_ name: String, at index: Int, in locale: Locale) -> String {
        LocalizedStringResource("\((index + 1).formatted(.number.locale(locale))): \(name)", bundle: .module).resolved(in: locale)
    }
}

struct ChartAudioGraph<Position: Plottable & Sendable>: ViewModifier where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.chartDescription) private var description
    @Environment(\.locale) private var locale
    @Environment(\.displayedCalendar) private var calendar
    @Environment(\.layoutDirection) private var direction

    let data: ChartData<Position>
    let positions: ChartDimension<Position>
    let values: ChartDimension<Double>
    let style: SeriesPlotStyle
    let axes: ChartAxes
    let ranges: (position: ClosedRange<Double>, value: ClosedRange<Double>)

    func body(content: Content) -> some View {
        let text = SeriesText(positions: positions, values: values, domain: data.positions, locale: locale, calendar: calendar, supplied: data.supplied)
        let speech = data.speech(
            as: text, style: style, columns: chartStyle.marks.columns(for: data.series.count, across: nil), range: ranges.value, description: description, direction: direction,
            positionRange: ranges.position, axes: axes.grid(in: chartStyle, along: style.layout.position))
        return content.accessibilityChartDescriptor(speech)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartData {
    func speech(
        as text: SeriesText<Position>, style: SeriesPlotStyle, columns: Int, range: ClosedRange<Double>, description: (title: LocalizedStringResource, summary: LocalizedStringResource?)?,
        direction: LayoutDirection, positionRange: ClosedRange<Double>? = nil, axes: ChartAxes = ChartAxes()
    ) -> ChartSpeech {
        let locale = text.locale
        let positions = isBanded(on: style.layout.position) ? nil : positionRange ?? offsetRange
        let interval: ClosedRange<Double>? = positions.flatMap { range in offsetRange.map { range.contains($0.lowerBound) && range.contains($0.upperBound) } == true ? nil : range }
        let (method, normalized): (LocalizedStringResource?, Bool) =
            switch style {
            case .bars(_, .center?): (LocalizedStringResource("Centered stack", bundle: .module), false)
            case .bars(_, .normalized?): (LocalizedStringResource("Normalized stack", bundle: .module), true)
            default: (nil, false)
            }
        @Sendable func counted(_ title: LocalizedStringResource, _ count: Int) -> String? {
            count > 0 ? LocalizedStringResource("\(title.resolved(in: locale)): \(count.formatted(.number.locale(locale)))", bundle: .module).resolved(in: locale) : nil
        }
        return ChartSpeech(
            title: (description?.title ?? text.values.title).resolved(in: locale), valueTitle: text.values.title.resolved(in: locale), valueRange: range,
            valueText: { normalized ? $0.formatted(.percent.locale(locale)) : text.value($0) }, layoutDirection: direction, positionAxis: style.layout.position, valueScale: axes.value,
            content: {
                let (axis, rows) = spoken(as: text, style: style, columns: columns, positionRange: positions, interval: interval, valueRange: range, scale: axes.position)
                let summary =
                    description?.summary
                    ?? (style.layout.usesNativeStack ? nil : extremes).flatMap { ends -> LocalizedStringResource? in
                        let shown = [ends.min, ends.max].allSatisfy { range.contains($0.value) && positions?.contains($0.offset) != false }
                        let low = (text.value(ends.min.value), text.position(ends.min.position))
                        let high = (text.value(ends.max.value), text.position(ends.max.position))
                        return shown ? LocalizedStringResource("Lowest \(low.0) at \(low.1), highest \(high.0) at \(high.1)", bundle: .module) : nil
                    }
                let missing = rows.lazy.map(\.missing).reduce(0, +)
                let omitted = rows.lazy.map(\.omitted).reduce(0, +)
                let parts: [String?] = [
                    summary?.resolved(in: locale), method?.resolved(in: locale), counted(LocalizedStringResource("Missing observations", bundle: .module), missing),
                    counted(LocalizedStringResource("Omitted observations", bundle: .module), omitted)
                ]
                let stated = parts.compactMap(\.self).reductions { held, part in LocalizedStringResource("\(held); \(part)", bundle: .module).resolved(in: locale) }.last
                return (axis, rows.compactMap(\.descriptor), stated)
            })
    }

    private func spoken(
        as text: SeriesText<Position>, style: SeriesPlotStyle, columns: Int, positionRange: ClosedRange<Double>?, interval: ClosedRange<Double>?, valueRange: ClosedRange<Double>,
        scale: ChartScale<Double>
    ) -> (positions: any AXDataAxisDescriptor, rows: [(descriptor: AXDataSeriesDescriptor?, missing: Int, omitted: Int)]) {
        let start = Self.isDated ? positionRange?.lowerBound ?? 0 : 0
        let names = positionRange == nil ? supplied.map(text.position) : []
        let categories = ChartSpeech.categories(names, in: text.locale)
        let title = text.positions.title.resolved(in: text.locale)
        let numbers = positionRange.map { ends in
            ChartSpeech.numbers(title, over: ends, scale: scale, relativeTo: start) { place in position(at: place).map(text.position) ?? place.formatted(.number.locale(text.locale)) }
        }
        let stacks: [Reading: ClosedRange<Double>]? =
            switch style {
            case .bars(_, let method?) where method != .unstacked:
                Dictionary(uniqueKeysWithValues: bars(inBands: positionRange == nil, stacking: method, filling: 1).lazy.map { ($0.observation.source, $0.along) })
            default: nil
            }
        let clipping = stacks == nil && extremes.map { !valueRange.contains($0.min.value) || !valueRange.contains($0.max.value) } == true ? valueRange : nil
        func point(_ row: Occurrence, at source: Reading) -> AXDataPoint? {
            func placed(_ y: Double?, label: String? = nil) -> AXDataPoint? {
                row.position.flatMap { key in
                    positionRange == nil
                        ? supplied.firstIndex(of: key).map { AXDataPoint(x: categories[$0], y: y, label: label) } : offset(of: key).map { AXDataPoint(x: $0 - start, y: y, label: label) }
                }
            }
            switch (stacks, row.value) {
            case (let stacks?, let value?):
                return stacks[source].flatMap { segment in
                    let shown = segment.clamped(to: valueRange)
                    let amount = Double(signOf: value, magnitudeOf: segment.upperBound - segment.lowerBound)
                    let label =
                        switch style {
                        case .bars(_, .normalized?): amount.formatted(.percent.locale(text.locale))
                        default: text.value(value)
                        }
                    return segment.overlaps(valueRange) ? placed(value < 0 ? shown.lowerBound : shown.upperBound, label: label) : nil
                }
            default: return placed(row.value)
            }
        }
        let rows = series.indices.map { index in
            let item = series[index]
            let (kept, missing) = overview(of: index, columns: columns, projection: scale.transform, in: interval, values: clipping)
            let points = kept.compactMap { point(item.occurrences[$0], at: Reading(series: index, ordinal: $0)) }
            let isContinuous =
                style.layout.line != nil
                && kept.adjacentPairs().allSatisfy { first, last in
                    let (former, next) = (item.occurrences[first], item.occurrences[last])
                    let same = former.run == next.run
                    return (same || former.value == nil || next.value == nil)
                        && (same && interval == nil && clipping == nil
                            || item.occurrences[(first + 1)..<last].allSatisfy { row in
                                row.position.flatMap(offset(of:)).map { interval?.contains($0) != false } == true && row.value.map(valueRange.contains) != false
                            })
                }
            let descriptor = points.isEmpty ? nil : AXDataSeriesDescriptor(name: item.name, isContinuous: isContinuous, dataPoints: points)
            let omitted = item.occurrences.count - missing - points.count { $0.yValue != nil }
            return (descriptor: descriptor, missing: missing, omitted: omitted)
        }
        return (numbers ?? AXCategoricalDataAxisDescriptor(title: title, categoryOrder: categories), rows)
    }
}

extension EnvironmentValues { @Entry var chartDescription: (title: LocalizedStringResource, summary: LocalizedStringResource?)? }

extension View {
    public func chartDescription(_ title: LocalizedStringResource, summary: LocalizedStringResource? = nil) -> some View { environment(\.chartDescription, (title, summary)) }

    @MainActor public func chartAudioGraph<Position: Plottable & Sendable>(
        for data: ChartData<Position>, positions: ChartDimension<Position>, values: ChartDimension<Double>, style: SeriesPlotStyle = .line(),
        positionScale: ChartScale<Position.PrimitivePlottable> = .init(), valueScale: ChartScale<Double> = .init(), positionDomain: ClosedRange<Position.PrimitivePlottable>? = nil,
        valueDomain: ClosedRange<Double>? = nil
    ) -> some View where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
        let (plotted, axes) = data.projected(for: style, positions: positionScale, values: valueScale, within: positionDomain)
        let ranges = plotted.ranges(on: axes, style: style, positions: positions, values: values, positionDomain: positionDomain, valueDomain: valueDomain)
        return modifier(ChartAudioGraph(data: plotted, positions: positions, values: values, style: style, axes: axes, ranges: ranges))
    }
}
