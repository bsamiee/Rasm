internal import Accessibility
internal import Algorithms
internal import Charts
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
    let content: @Sendable () -> (positions: any AXDataAxisDescriptor, series: [AXDataSeriesDescriptor], summary: String?)

    func makeChartDescriptor() -> AXChartDescriptor {
        let (positions, series, summary) = content()
        let values = Self.numbers(valueTitle, over: valueRange, text: valueText)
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

    static func numbers(_ title: String, over range: ClosedRange<Double>, text: @escaping @Sendable (Double) -> String) -> AXNumericDataAxisDescriptor {
        AXNumericDataAxisDescriptor(title: title, range: range.widened, gridlinePositions: [], valueDescriptionProvider: text)
    }

    static func categories(_ names: [String], in locale: Locale) -> [String] {
        Set(names).count == names.count ? names : names.enumerated().map { index, name in numbered(name, at: index, in: locale) }
    }

    static func numbered(_ name: String, at index: Int, in locale: Locale) -> String {
        LocalizedStringResource("\((index + 1).formatted(.number.locale(locale))): \(name)", bundle: .module).resolved(in: locale)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartData {
    func speech(
        as text: SeriesText<Position>, style: SeriesPlotStyle, columns: Int, range: ClosedRange<Double>, description: (title: LocalizedStringResource, summary: LocalizedStringResource?)?,
        direction: LayoutDirection
    ) -> ChartSpeech {
        let (locale, extremes) = (text.locale, extremes)
        let summary =
            description?.summary
            ?? extremes.map { ends in
                let low = (text.value(ends.min.value), text.position(ends.min.position))
                let high = (text.value(ends.max.value), text.position(ends.max.position))
                return LocalizedStringResource("Lowest \(low.0) at \(low.1), highest \(high.0) at \(high.1)", bundle: .module)
            }
        let method: LocalizedStringResource? =
            switch style {
            case .bars(_, .center?): LocalizedStringResource("Centered stack", bundle: .module)
            case .bars(_, .normalized?): LocalizedStringResource("Normalized stack", bundle: .module)
            default: nil
            }
        @Sendable func counted(_ title: LocalizedStringResource, _ count: Int) -> String? {
            count > 0 ? LocalizedStringResource("\(title.resolved(in: locale)): \(count.formatted(.number.locale(locale)))", bundle: .module).resolved(in: locale) : nil
        }
        return ChartSpeech(
            title: (description?.title ?? text.values.title).resolved(in: locale), valueTitle: text.values.title.resolved(in: locale),
            valueRange: style.usesNativeStack ? extremes.map { ends in ends.min.value...ends.max.value } ?? range : range, valueText: { value in text.value(value) }, layoutDirection: direction,
            positionAxis: style.positionAxis,
            content: {
                let (positions, spoken) = spoken(as: text, style: style, columns: columns)
                let (placed, missing) = series.reduce((0, 0)) { totals, item in (totals.0 + item.positioned, totals.1 + item.positioned - item.drawable.count) }
                let omitted = placed - spoken.reduce(0) { count, item in count + item.dataPoints.count }
                let parts: [String?] = [
                    summary?.resolved(in: locale), method?.resolved(in: locale), counted(LocalizedStringResource("Missing observations", bundle: .module), missing),
                    counted(LocalizedStringResource("Omitted observations", bundle: .module), omitted)
                ]
                let stated = parts.compactMap(\.self).reductions { held, part in LocalizedStringResource("\(held); \(part)", bundle: .module).resolved(in: locale) }.last
                return (positions, spoken, stated)
            })
    }

    private func spoken(as text: SeriesText<Position>, style: SeriesPlotStyle, columns: Int) -> (positions: any AXDataAxisDescriptor, series: [AXDataSeriesDescriptor]) {
        let isBanded = isBanded(on: style.positionAxis)
        let start = Self.isDated ? offsetRange?.lowerBound ?? 0 : 0
        let names = isBanded ? supplied.map(text.position) : []
        let categories = ChartSpeech.categories(names, in: text.locale)
        let title = text.positions.title.resolved(in: text.locale)
        let numbers = (isBanded ? nil : offsetRange).map { ends in
            ChartSpeech.numbers(title, over: ends.lowerBound - start...ends.upperBound - start) { offset in position(at: start + offset).map(text.position) ?? text.value(offset) }
        }
        func point(_ held: Occurrence) -> AXDataPoint? {
            held.position.flatMap { key in
                isBanded
                    ? supplied.firstIndex(of: key).map { index in AXDataPoint(x: categories[index], y: held.value) } : offset(of: key).map { place in AXDataPoint(x: place - start, y: held.value) }
            }
        }
        let spoken = series.indices.compactMap { index -> AXDataSeriesDescriptor? in
            let item = series[index]
            let kept = overview(of: index, columns: columns).lazy.map { ordinal in item.occurrences[ordinal] }
            let isContinuous = style.lineOptions != nil && kept.adjacentPairs().allSatisfy { former, next in former.value == nil || next.value == nil || former.run == next.run }
            let points: [AXDataPoint] = kept.compactMap(point)
            return points.isEmpty ? nil : AXDataSeriesDescriptor(name: item.name, isContinuous: isContinuous, dataPoints: points)
        }
        return (numbers ?? AXCategoricalDataAxisDescriptor(title: title, categoryOrder: categories), spoken)
    }
}

extension EnvironmentValues { @Entry var chartDescription: (title: LocalizedStringResource, summary: LocalizedStringResource?)? }

extension View { public func chartDescription(_ title: LocalizedStringResource, summary: LocalizedStringResource? = nil) -> some View { environment(\.chartDescription, (title, summary)) } }
