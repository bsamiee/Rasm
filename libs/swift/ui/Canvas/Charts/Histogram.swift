internal import Algorithms
public import Charts
public import Foundation
internal import Interface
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
        let thresholds = Self.thresholds(over: finite, binCount: binCount.map { count in min(max(1, count), limit) }, limit: limit)
        let count = max(0, thresholds.count - 1)
        let counts = finite.reduce(into: [Int](repeating: 0, count: count)) { (counts: inout [Int], sample: Double) in
            let above: Int = thresholds.partitioningIndex { threshold in threshold > sample }
            counts[min(count - 1, max(0, above - 1))] += 1
        }
        bins = zip(thresholds.adjacentPairs(), counts).map { ends, count in Bin(range: ends.0..<ends.1, count: count) }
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
            let padding = low == high ? max(0.5, abs(low) * 0.05) : 0
            let (lower, upper) = (max(-largest, low - padding), min(largest, high + padding))
            let count = Double(samples.count)
            let isWithinReach = (high - low) / count > max(low.ulp, high.ulp, Double.leastNormalMagnitude.squareRoot()) && max(abs(low), abs(high)) < (largest / (4 * count)).squareRoot()
            let round = binCount == nil && isWithinReach ? NumberBins(data: samples, minimumStride: (high - low) / Double(limit)).thresholds : []
            let parts = binCount ?? (low == high ? 1 : min(limit, Int(count.squareRoot().rounded(.up))))
            let even = (0...parts).map { part -> Double in
                let fraction = Double(part) / Double(parts)
                return (lower * (1 - fraction)).addingProduct(upper, fraction)
            }
            return switch (round.first, round.last) {
            case (let first?, let last?): Array(chain(chain([min(lower, first)], round), [max(upper, last)]).uniqued())
            default: Array(even.sorted().uniqued())
            }
        } ?? []
    }
}

public struct HistogramReadings: ChartReadings, Sendable {
    private let data: HistogramData
    private let values: ChartDimension<Double>
    private let counts: ChartDimension<Int>

    public init(_ data: HistogramData, values: ChartDimension<Double>, counts: ChartDimension<Int>) {
        self.data = data
        self.values = values
        self.counts = counts
    }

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
        LocalizedStringResource("\(text(of: bin.range.lowerBound, in: locale))–\(text(of: bin.range.upperBound, in: locale))", bundle: .module).resolved(in: locale)
    }

    private func text(of value: Double, in locale: Locale) -> String { values.text?(value, locale) ?? value.formatted(.number.locale(locale)) }

    func text(of count: Int, in locale: Locale) -> String { counts.text?(count, locale) ?? count.formatted(.number.locale(locale)) }
}

public struct Histogram: View {
    @Environment(\.chartDescription) private var description
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme
    @State private var pinned: Int?

    private let data: HistogramData
    private let values: ChartDimension<Double>
    private let counts: ChartDimension<Int>
    private let selection: Binding<Range<Double>?>?

    public init(_ data: HistogramData, values: ChartDimension<Double>? = nil, counts: ChartDimension<Int>? = nil, selection: Binding<Range<Double>?>? = nil) {
        self.data = data
        self.values = values ?? ChartDimension(LocalizedStringResource("Value", bundle: .module))
        self.counts = counts ?? ChartDimension(LocalizedStringResource("Count", bundle: .module))
        self.selection = selection
    }

    private var selected: Binding<Int?> {
        selection.map { selection in
            Binding(
                get: { [data] in selection.wrappedValue.flatMap { range in data.bins.firstIndex { bin in bin.range == range } } },
                set: { [data] index in selection.wrappedValue = index.map { index in data.bins[index].range } })
        } ?? $pinned
    }

    private var title: LocalizedStringResource { description?.title ?? LocalizedStringResource("Histogram", bundle: .module) }

    public var body: some View {
        switch data.bins {
        case []: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.bar")
        default: chart.chartInspection(HistogramReadings(data, values: values, counts: counts), selection: selected).accessibilityChartDescriptor(speech).chartExport(title, table: table) { chart }
        }
    }

    private var chart: some View {
        let (valueTitle, countTitle) = (Text(values.title), Text(counts.title))
        let label: ((AxisValue) -> String?)? = values.text.map { [locale] text in { tick in tick.as(Double.self).map { value in text(value, locale) } } }
        return Chart {
            BarPlot(data.bins, xStart: .value(valueTitle, \.range.lowerBound), xEnd: .value(valueTitle, \.range.upperBound), y: .value(countTitle, \.count)).foregroundStyle(theme.colors.accent)
        }.modifier(ChartAppearance(series: [Int](), xLabel: label))
    }

    private var table: @Sendable () -> [[String]] {
        let titles = (value: values.title.resolved(in: locale), count: counts.title.resolved(in: locale))
        return { [data] in
            [["\(titles.value) ≥", "\(titles.value) <", titles.count]]
                + data.bins.map { bin in [String(describing: bin.range.lowerBound), String(describing: bin.range.upperBound), String(describing: bin.count)] }
        }
    }

    private var speech: ChartSpeech {
        let readings = HistogramReadings(data, values: values, counts: counts)
        let count = counts.title.resolved(in: locale)
        let highest = data.bins.max { lhs, rhs in lhs.count < rhs.count }
        let summary = highest.map { bin in LocalizedStringResource("Most in \(readings.label(of: bin, in: locale)): \(readings.text(of: bin.count, in: locale))", bundle: .module) }
        return ChartSpeech(
            title: title.resolved(in: locale), summary: (description?.summary ?? summary)?.resolved(in: locale), axisTitles: (values.title.resolved(in: locale), count),
            valueRange: 0...Double(highest?.count ?? 1), valueText: { [locale] value in value.formatted(.number.locale(locale)) }, layoutDirection: layoutDirection,
            content: { [data, locale] in
                let points = data.bins.map { bin -> (x: ChartSpeech.Place, y: Double?) in (.category(readings.label(of: bin, in: locale)), Double(bin.count)) }
                return (.categorical(data.bins.map { bin in readings.label(of: bin, in: locale) }), [ChartSpeech.Series(name: count, isContinuous: false, points: points)])
            })
    }
}
