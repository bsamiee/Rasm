internal import Accessibility
internal import Algorithms
public import Charts
public import Foundation
internal import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct HistogramData: Equatable, ExpressibleByArrayLiteral, Sendable {
    public struct Bin: Hashable, Sendable {
        public let range: Range<Double>
        public let count: Int

        var midpoint: Double { range.lowerBound / 2 + range.upperBound / 2 }
    }

    public let bins: [Bin]
    public let excludedCount: Int

    public init(_ samples: [Double], binCount: Int? = nil, maximumBinCount: Int = 10_000) {
        let finite = samples.filter(\.isFinite)
        let limit = max(1, maximumBinCount)
        let requested = binCount.map { count in min(max(1, count), limit) }
        let thresholds = Self.thresholds(over: finite, binCount: requested.flatMap { count in count < Int.max / MemoryLayout<Bin>.stride ? count : nil }, limit: limit)
        let last = thresholds.count - 2
        let slots = finite.lazy.map { sample -> (Int, Int) in
            let above = thresholds.partitioningIndex { threshold in threshold > sample }
            return (min(last, max(0, above - 1)), 1)
        }
        let counts = Dictionary(slots, uniquingKeysWith: +)
        bins = thresholds.adjacentPairs().enumerated().map { index, ends in Bin(range: ends.0..<ends.1, count: counts[index, default: 0]) }
        excludedCount = samples.count - finite.count
    }

    public init(arrayLiteral samples: Double...) { self.init(samples) }

    public func index(containing value: Double) -> Int? {
        let index = bins.partitioningIndex { bin in bin.range.upperBound > value }
        return switch (bins.first, bins.last) {
        case (let first?, let last?) where value >= first.range.lowerBound && value <= last.range.upperBound: min(index, bins.count - 1)
        default: nil
        }
    }

    private static func thresholds(over samples: [Double], binCount: Int?, limit: Int) -> [Double] {
        samples.minAndMax().map { low, high in
            let largest = Double.greatestFiniteMagnitude
            let domain = (low...high).widened
            let (lower, upper) = (domain.lowerBound, domain.upperBound)
            let count = Double(samples.count)
            let isWithinReach = (high - low) / count > max(low.ulp, high.ulp, Double.leastNormalMagnitude.squareRoot()) && max(abs(low), abs(high)) < (largest / (4 * count)).squareRoot()
            let round = binCount == nil && isWithinReach ? NumberBins(data: samples, minimumStride: (high - low) / Double(limit)).thresholds : []
            switch (round.first, round.last) {
            case (let first?, let last?) where round.count > 1 && round.count - 1 <= limit: return [min(lower, first)] + round.dropFirst().dropLast() + [max(upper, last)]
            default:
                let parts = binCount ?? (low == high ? 1 : min(limit, Int(count.squareRoot().rounded(.up))))
                let even = (0...parts).map { part -> Double in
                    let fraction = Double(part) / Double(parts)
                    return (lower * (1 - fraction)).addingProduct(upper, fraction)
                }
                return Array(even.sorted().uniqued())
            }
        } ?? []
    }
}

@MemberwiseInit(.public) public struct HistogramReadings: ChartReadings, Sendable {
    @Init(.public, label: "_") private let data: HistogramData
    @Init(.public) private let values: ChartDimension<Double>
    @Init(.public) private let counts: ChartDimension<Int>

    public var positions: Range<Int> { data.bins.indices }

    public func position(at point: CGPoint, in proxy: ChartProxy) -> Int? { proxy.value(atX: point.x, as: Double.self).flatMap(data.index(containing:)) }
    public func coordinate(of position: Int, in proxy: ChartProxy) -> CGFloat? { positions.contains(position) ? proxy.position(forX: data.bins[position].midpoint) : nil }

    public func reading(of position: Int, in locale: Locale) -> ChartReading? {
        positions.contains(position)
            ? ChartReading(
                heading: label(of: data.bins[position], in: locale), entries: [ChartReading.Entry(name: counts.title.resolved(in: locale), text: text(of: data.bins[position].count, in: locale))])
            : nil
    }

    func label(of bin: HistogramData.Bin, in locale: Locale) -> String {
        let interval = LocalizedStringResource("\(text(of: bin.range.lowerBound, in: locale))–\(text(of: bin.range.upperBound, in: locale))", bundle: .module).resolved(in: locale)
        let edge = bin.range == data.bins.last?.range ? LocalizedStringResource("Inclusive upper bound", bundle: .module).resolved(in: locale) : nil
        return edge.map { edge in LocalizedStringResource("\(interval); \(edge)", bundle: .module).resolved(in: locale) } ?? interval
    }

    func text(of count: Int, in locale: Locale) -> String { counts.text?(count, locale) ?? count.formatted(.number.locale(locale)) }

    private func text(of value: Double, in locale: Locale) -> String { values.text?(value, locale) ?? value.formatted(.number.locale(locale)) }
}

@MemberwiseInit(.public) public struct Histogram: View {
    @Init(.ignore) @Environment(\.chartDescription) private var description
    @Init(.ignore) @Environment(\.layoutDirection) private var layoutDirection
    @Init(.ignore) @Environment(\.locale) private var locale
    @Init(.ignore) @Environment(\.theme.colors.accent) private var accent
    @Init(.ignore) @Environment(\.chartStyle) private var style

    @Init(.ignore) @State private var pinned: Range<Double>? = nil

    @Init(.public, label: "_") private let data: HistogramData
    @Init(.public, default: nil, label: "values") private let stated: ChartDimension<Double>?
    @Init(.public, default: nil, label: "counts") private let counted: ChartDimension<Int>?
    @Init(.public, default: nil) private let selection: Binding<Range<Double>?>?

    public var body: some View {
        switch data.bins {
        case []: style.empty(symbol: "chart.bar")
        default: chart.chartInspection(readings, selection: selected).accessibilityChartDescriptor(speech).chartExport(title, table: table) { chart }
        }
    }

    private var values: ChartDimension<Double> { stated ?? ChartDimension(LocalizedStringResource("Value", bundle: .module)) }
    private var counts: ChartDimension<Int> { counted ?? ChartDimension(LocalizedStringResource("Count", bundle: .module)) }
    private var readings: HistogramReadings { HistogramReadings(data, values: values, counts: counts) }
    private var title: LocalizedStringResource { description?.title ?? LocalizedStringResource("Histogram", bundle: .module) }

    private var selected: Binding<Int?> {
        (selection ?? $pinned).chartPosition(
            reading: { [data] range in data.bins.firstIndex { bin in bin.range == range } }, storing: { [data] index in data.bins.indices.contains(index) ? data.bins[index].range : nil })
    }

    private var chart: some View {
        let (valueTitle, countTitle) = (Text(values.title), Text(counts.title))
        let label: ((AxisValue) -> String?)? = values.text.map { [locale] text in { tick in tick.as(Double.self).map { value in text(value, locale) } } }
        let countLabel: ((AxisValue) -> String?)? = counts.text.map { [locale] text in { tick in tick.as(Int.self).map { value in text(value, locale) } } }
        return Chart {
            BarPlot(data.bins, xStart: .value(valueTitle, \.range.lowerBound), xEnd: .value(valueTitle, \.range.upperBound), y: .value(countTitle, \.count)).foregroundStyle(
                style.histogramColor ?? accent)
        }.modifier(ChartAppearance(series: [Int](), xLabel: label, yLabel: countLabel))
    }

    private var table: @Sendable () -> [[String]] {
        let titles = (value: values.title.resolved(in: locale), upper: LocalizedStringResource("Upper bound", bundle: .module).resolved(in: locale), count: counts.title.resolved(in: locale))
        return { [data] in
            [[titles.value, titles.upper, titles.count]] + data.bins.map { bin in [String(describing: bin.range.lowerBound), String(describing: bin.range.upperBound), String(describing: bin.count)] }
        }
    }

    private var speech: ChartSpeech {
        let (readings, count) = (readings, counts.title.resolved(in: locale))
        let highest = data.bins.max { lhs, rhs in lhs.count < rhs.count }
        let summary = highest.map { bin in LocalizedStringResource("Most in \(readings.label(of: bin, in: locale)): \(readings.text(of: bin.count, in: locale))", bundle: .module) }
        return ChartSpeech(
            title: title.resolved(in: locale), valueTitle: count, valueRange: 0...Double(highest?.count ?? 1),
            valueText: { [locale] value in Int(exactly: value).map { readings.text(of: $0, in: locale) } ?? value.formatted(.number.locale(locale)) }, layoutDirection: layoutDirection,
            content: { [data, locale, description, title = values.title] in
                let names = data.bins.map { bin in readings.label(of: bin, in: locale) }
                let labels = Set(names).count == names.count ? names : names.enumerated().map { index, name in ChartSpeech.numbered(name, at: index, in: locale) }
                let points = zip(labels, data.bins).map { label, bin in AXDataPoint(x: label, y: Double(bin.count)) }
                let axis = AXCategoricalDataAxisDescriptor(title: title.resolved(in: locale), categoryOrder: labels)
                return (axis, [AXDataSeriesDescriptor(name: count, isContinuous: false, dataPoints: points)], (description?.summary ?? summary)?.resolved(in: locale))
            })
    }
}
