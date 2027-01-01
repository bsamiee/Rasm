internal import Accessibility
internal import Algorithms
public import Charts
public import Foundation
internal import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct HistogramData: Equatable, ExpressibleByArrayLiteral, Sendable {
    @MemberwiseInit(.public) public struct Bin: Hashable, Sendable {
        public let range: Range<Double>
        public let count: Int
    }

    public let bins: [Bin]
    public let excludedCount: Int
    public let inclusiveUpperBound: Double?
    fileprivate let peak: Int?

    private init(_ bins: [Bin], excludedCount: Int, inclusiveUpperBound: Double?) {
        (self.bins, self.excludedCount, self.inclusiveUpperBound) = (bins, excludedCount, inclusiveUpperBound)
        peak = bins.indices.max { lhs, rhs in bins[lhs].count < bins[rhs].count }
    }

    public init?(bins: [Bin], excludedCount: Int = 0) {
        func admits(_ index: Int) -> Bool {
            let bin = bins[index]
            return bin.count >= 0 && bin.range.lowerBound.isFinite && bin.range.upperBound.isFinite && bin.range.lowerBound < bin.range.upperBound
                && (index == bins.startIndex || bins[index - 1].range.upperBound <= bin.range.lowerBound)
        }
        switch excludedCount {
        case 0... where bins.indices.allSatisfy(admits): self.init(bins, excludedCount: excludedCount, inclusiveUpperBound: nil)
        default: return nil
        }
    }

    public init(_ samples: [Double], binCount: Int? = nil, maximumBinCount: Int = 10_000) {
        let limit = max(1, maximumBinCount)
        let finite = samples.filter(\.isFinite)
        let requested = binCount.map { $0[within: 1...limit] }
        let parts = requested.flatMap { $0 < Int.max / MemoryLayout<Bin>.stride ? $0 : nil }
        let ranges = Self.ranges(over: finite, binCount: parts, limit: limit)
        let slots = finite.lazy.map { sample -> (Int, Int) in (Self.slot(for: sample, in: ranges), 1) }
        let counts = [Int: Int](slots, uniquingKeysWith: +)
        let bins = ranges.enumerated().map { index, range in Bin(range: range, count: counts[index, default: 0]) }
        self.init(bins, excludedCount: samples.count - finite.count, inclusiveUpperBound: ranges.last?.upperBound)
    }

    public init(arrayLiteral samples: Double...) { self.init(samples) }

    public func index(containing value: Double) -> Int? {
        let index = Self.slot(for: value, in: bins.lazy.map(\.range))
        return bins.indices.contains(index) && (bins[index].range.contains(value) || value == inclusiveUpperBound) ? index : nil
    }

    private static func slot<Ranges: RandomAccessCollection<Range<Double>>>(for value: Double, in ranges: Ranges) -> Int where Ranges.Index == Int {
        ranges.partitioningIndex { $0.lowerBound > value } - 1
    }

    private static func ranges(over samples: [Double], binCount: Int?, limit: Int) -> [Range<Double>] {
        samples.minAndMax().map { low, high in
            let count = Double(samples.count)
            let width = high - low
            let resolution = max(low.ulp, high.ulp)
            let canBin = width / count > max(resolution, Double.leastNormalMagnitude.squareRoot()) && max(abs(low), abs(high)) < (Double.greatestFiniteMagnitude / (4 * count)).squareRoot()
            let native: [Double] =
                switch binCount {
                case let parts? where (width * Double(parts)).isFinite && width / Double(parts) > max(resolution, .leastNormalMagnitude): NumberBins(range: low...high, count: parts).thresholds
                case nil where canBin: NumberBins(data: samples, minimumStride: max(resolution, width / Double(limit))).thresholds
                default: []
                }
            let edges: [Double]
            switch (native.first, native.last) {
            case (let first?, let last?) where first.isFinite && last.isFinite && first < last && native.count - 1 <= limit:
                let start = binCount == nil ? min(low, first) : low
                let end = binCount == nil ? max(high, last) : high
                edges = [start] + native.dropFirst().dropLast() + [end]
            default:
                let parts = binCount ?? (low == high ? 1 : min(limit, Int(count.squareRoot().rounded(.up))))
                let divisions = Double(parts)
                let radius = low == high ? max(low.ulp * divisions, low.isZero ? 1 : min(abs(low), 1)) : 0
                let scale = NumericScale(in: low - radius...high + radius)
                let (lower, upper) = (scale.range.lowerBound, scale.range.upperBound)
                let length = upper - lower
                edges =
                    (0..<parts).map { index -> Double in
                        let fraction = Double(index) / divisions
                        return length.isFinite ? min(upper, lower.addingProduct(fraction, length)) : scale.value(at: fraction)
                    } + [upper]
            }
            return edges.adjacentPairs().compactMap { start, end in start < end ? start..<end : nil }
        } ?? []
    }
}

@MemberwiseInit(.public) public struct HistogramReadings: ChartReadings, Sendable {
    @Init(.public, label: "_") private let data: HistogramData
    @Init(.public) private let values: ChartDimension<Double>
    @Init(.public) private let counts: ChartDimension<Int>

    public var positions: Range<Int> { data.bins.indices }

    public func position(at point: CGPoint, in proxy: ChartProxy) -> Int? { proxy.value(atX: point.x, as: Double.self).flatMap(data.index(containing:)) }

    public func coordinate(of position: Int, in proxy: ChartProxy) -> CGFloat? {
        switch position {
        case positions:
            let range = data.bins[position].range
            return proxy.position(forX: range.lowerBound).flatMap { low in proxy.position(forX: range.upperBound).map { high in (low + high) / 2 } }
        default: return nil
        }
    }

    public func reading(of position: Int, in locale: Locale) -> ChartReading? {
        positions.contains(position)
            ? ChartReading(
                heading: label(of: data.bins[position], in: locale), entries: [ChartReading.Entry(name: counts.title.resolved(in: locale), text: text(of: data.bins[position].count, in: locale))])
            : nil
    }

    fileprivate func label(of bin: HistogramData.Bin, in locale: Locale) -> String {
        let interval = LocalizedStringResource("\(text(of: bin.range.lowerBound, in: locale))–\(text(of: bin.range.upperBound, in: locale))", bundle: .module).resolved(in: locale)
        let edge = LocalizedStringResource("Inclusive upper bound", bundle: .module)
        return bin.range.upperBound == data.inclusiveUpperBound ? LocalizedStringResource("\(interval); \(edge.resolved(in: locale))", bundle: .module).resolved(in: locale) : interval
    }

    fileprivate func text(of count: Int, in locale: Locale) -> String { counts.text?(count, locale) ?? count.formatted(.number.locale(locale)) }

    fileprivate func text(of value: Double, in locale: Locale) -> String {
        let format = FloatingPointFormatStyle<Double>(locale: locale).precision(.significantDigits(1...))
        let scientific = value.ulp >= 1 || !value.isZero && value.magnitude < Double.ulpOfOne
        return values.text?(value, locale) ?? value.formatted(scientific ? format.notation(.scientific) : format)
    }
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
        switch (data.bins.first, data.bins.last, data.peak) {
        case (let first?, let last?, let peak?):
            let readings = HistogramReadings(data, values: values, counts: counts)
            let x = values.covering(first.range.lowerBound...last.range.upperBound)
            let y = counts.covering(0...Double(max(1, data.bins[peak].count)))
            let plot = chart.chartXScale(domain: x).chartYScale(domain: y)
            plot.chartInspection(readings, selection: selected).accessibilityChartDescriptor(speech(readings, x: x, y: y, peak: peak)).chartExport(title, table: table) { plot }
        default: style.empty(symbol: "chart.bar")
        }
    }

    private var values: ChartDimension<Double> { stated ?? ChartDimension(LocalizedStringResource("Value", bundle: .module)) }
    private var counts: ChartDimension<Int> { counted ?? ChartDimension(LocalizedStringResource("Count", bundle: .module)) }
    private var title: LocalizedStringResource { description?.title ?? LocalizedStringResource("Histogram", bundle: .module) }

    private var selected: Binding<Int?> {
        (selection ?? $pinned).chartPosition(
            reading: { [data] range in data.index(containing: range.lowerBound).flatMap { index in data.bins[index].range == range ? index : nil } },
            storing: { [data] index in data.bins.indices.contains(index) ? data.bins[index].range : nil })
    }

    private var chart: some View {
        let (valueTitle, countTitle) = (Text(values.title), Text(counts.title))
        return Chart {
            BarPlot(data.bins, xStart: .value(valueTitle, \.range.lowerBound), xEnd: .value(valueTitle, \.range.upperBound), y: .value(countTitle, \.count)).foregroundStyle(
                style.histogramColor ?? accent)
        }.modifier(ChartAppearance(series: [Int](), category: ChartBand.init, xLabel: values.axisLabel(in: locale), yLabel: counts.axisLabel(in: locale)))
    }

    private var table: @Sendable () -> [[String]] {
        let titles = (value: values.title.resolved(in: locale), upper: LocalizedStringResource("Upper bound", bundle: .module).resolved(in: locale), count: counts.title.resolved(in: locale))
        return { [data] in
            [[titles.value, titles.upper, titles.count]] + data.bins.map { bin in [String(describing: bin.range.lowerBound), String(describing: bin.range.upperBound), String(describing: bin.count)] }
        }
    }

    private func speech(_ readings: HistogramReadings, x: ClosedRange<Double>, y: ClosedRange<Double>, peak: Int) -> ChartSpeech {
        let count = counts.title.resolved(in: locale)
        return ChartSpeech(
            title: title.resolved(in: locale), valueTitle: count, valueRange: y,
            valueText: { [locale] value in Int(exactly: value).map { readings.text(of: $0, in: locale) } ?? value.formatted(.number.locale(locale)) }, layoutDirection: layoutDirection,
            content: { [data, locale, description, title = values.title] in
                let names = data.bins.map { bin in readings.label(of: bin, in: locale) }
                let labels = ChartSpeech.categories(names, in: locale)
                let summary = description?.summary ?? LocalizedStringResource("Most in \(labels[peak]): \(readings.text(of: data.bins[peak].count, in: locale))", bundle: .module)
                let points = zip(labels, data.bins).map { label, bin in
                    let center = (bin.range.lowerBound...bin.range.upperBound).midpoint
                    let text = Double(exactly: bin.count) == nil ? ChartReading.Entry(name: label, text: readings.text(of: bin.count, in: locale)).line(in: locale) : label
                    return AXDataPoint(x: center, y: Double(bin.count), label: text)
                }
                let axis = ChartSpeech.numbers(title.resolved(in: locale), over: x) { readings.text(of: $0, in: locale) }
                return (axis, [AXDataSeriesDescriptor(name: count, isContinuous: false, dataPoints: points)], summary.resolved(in: locale))
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartDimension {
    fileprivate func covering(_ measured: ClosedRange<Double>) -> ClosedRange<Double> {
        span.flatMap { [measured.lowerBound, measured.upperBound, $0.lowerBound, $0.upperBound].filter(\.isFinite).extent } ?? measured
    }
}
