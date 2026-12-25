internal import Algorithms
internal import Charts
internal import Foundation
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct HistogramBin: Equatable, Identifiable, Sendable {
    let lowerBound: Double
    let upperBound: Double
    let count: Int

    var id: Double { lowerBound }
    var midpoint: Double { lowerBound / 2 + upperBound / 2 }
    var range: ClosedRange<Double> { lowerBound...upperBound }

    static func counts(_ samples: [Double], binCount: Int? = nil, maximumBinCount: Int = 10_000) -> [Self] {
        let finite = samples.filter(\.isFinite)
        return finite.minAndMax().map { low, high in
            let limit = Double.greatestFiniteMagnitude
            let padding = low == high ? max(0.5, abs(low) * 0.05) : 0
            let lower = max(-limit, low - padding)
            let upper = min(limit, high + padding)
            let candidates = thresholdCandidates(
                finite: finite, low: low, high: high, lower: lower, upper: upper, binCount: binCount.map { count in min(count, maximumBinCount) }, maximumBinCount: maximumBinCount)
            let start = min(lower, candidates.first ?? lower)
            let end = max(upper, candidates.last ?? upper)
            let thresholds = Array(chain(chain(CollectionOfOne(start), candidates), CollectionOfOne(end)).sorted().uniqued())
            let ranges = NumberBins(thresholds: thresholds)
            let last = ranges.endIndex - 1
            let bins = finite.lazy.map { sample in (min(last, max(ranges.startIndex, ranges.index(for: sample))), 1) }
            let frequencies = Dictionary(bins, uniquingKeysWith: +)
            return ranges.indices.map { index in
                let range = ranges[index]
                return Self(lowerBound: range.lowerBound, upperBound: range.upperBound, count: frequencies[index, default: 0])
            }
        } ?? []
    }

    private static func thresholdCandidates(finite: [Double], low: Double, high: Double, lower: Double, upper: Double, binCount: Int?, maximumBinCount: Int) -> [Double] {
        let span = upper - lower
        let magnitude = max(abs(low), abs(high))
        let resolution = max(low.ulp, high.ulp)
        let sampleCount = Double(finite.count)
        switch binCount {
        case _ where high == low.nextUp, nil where low == high: return []
        case let count?:
            let unit = NumberBins<Double>(range: 0...1, count: max(1, count))
            return unit.thresholds.dropFirst().dropLast().map { fraction in span.isFinite ? lower.addingProduct(span, fraction) : (lower * (1 - fraction)).addingProduct(upper, fraction) }
        case nil where span / sampleCount > max(resolution, Double.leastNormalMagnitude.squareRoot()) && magnitude < (Double.greatestFiniteMagnitude / (4 * sampleCount)).squareRoot():
            return NumberBins(data: finite, minimumStride: span / Double(maximumBinCount)).thresholds
        case nil:
            let origin = span.isFinite ? low : 0
            let scale = span.isFinite ? span : magnitude
            let values = finite.map { value in (value - origin) / scale }
            let normalized = NumberBins(data: values, minimumStride: max(resolution / scale, 1 / Double(maximumBinCount)))
            let limit = Double.greatestFiniteMagnitude
            return normalized.thresholds.map { value in min(limit, max(-limit, origin.addingProduct(value, scale))) }
        }
    }
}

struct HistogramModel: Equatable, Sendable {
    let bins: [HistogramBin]
    let totalSamples: Int
    let excludedSamples: Int
    let domain: ClosedRange<Double>?
    let maximumCount: Int

    init(_ samples: [Double], binCount: Int? = nil, maximumBinCount: Int = 10_000) {
        let computed = HistogramBin.counts(samples, binCount: binCount, maximumBinCount: maximumBinCount)
        bins = computed
        totalSamples = computed.reduce(0) { sum, bin in sum + bin.count }
        excludedSamples = max(0, samples.count - totalSamples)
        domain = computed.first.flatMap { first in computed.last.map { last in first.lowerBound...last.upperBound } }
        maximumCount = computed.map(\.count).max() ?? 0
    }

    func binIndex(containing value: Double) -> Int? {
        switch value.isFinite {
        case false: return nil
        case true:
            let index = bins.partitioningIndex { bin in bin.upperBound > value }
            return switch (bins.indices.contains(index), bins.last) {
            case (true, _) where value >= bins[index].lowerBound: index
            case (false, let last?) where value == last.upperBound: bins.endIndex - 1
            default: nil
            }
        }
    }

    func probe(value: Double) -> ChartProbeOutcome<ClosedRange<Double>, HistogramBin> {
        switch binIndex(containing: value) {
        case let index?:
            let bin = bins[index]
            return switch bin.count {
            case 0: .missing(position: bin.range)
            default: .hit(position: bin.range, value: bin)
            }
        case nil: return .outOfRange
        }
    }

    func rangeLabel(for bin: HistogramBin, locale: Locale) -> String { "\(bin.lowerBound.formatted(.number.locale(locale)))–\(bin.upperBound.formatted(.number.locale(locale)))" }

    func bin(matching range: ClosedRange<Double>) -> HistogramBin? { binIndex(containing: range.lowerBound).flatMap { index in bins[index].range == range ? bins[index] : nil } }

    func accessibilityProjection(locale: Locale, layoutDirection: LayoutDirection) -> ChartAccessibilityProjection {
        let countTitle = LocalizedStringResource("Count", bundle: .module).resolved(in: locale)
        return ChartAccessibilityProjection(
            title: LocalizedStringResource("Histogram", bundle: .module).resolved(in: locale), yAxisTitle: countTitle, yRange: 0...Double(max(1, maximumCount)), locale: locale,
            layoutDirection: layoutDirection
        ) {
            let categories = bins.map { rangeLabel(for: $0, locale: locale) }
            let points = zip(bins, categories).map { bin, label in ChartAccessibilityProjection.Point(x: .category(label), y: Double(bin.count)) }
            return (.categorical(title: LocalizedStringResource("Value", bundle: .module).resolved(in: locale), categories: categories), [.init(name: countTitle, isContinuous: false, points: points)])
        }
    }
}

public struct Histogram: View {
    private let model: HistogramModel
    private let showsHover: Bool
    private let selection: Binding<ClosedRange<Double>?>?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @State private var pinned: ClosedRange<Double>?
    @State private var hovered: ClosedRange<Double>?
    @State private var plotFrames: ChartPlotFrames?

    public init(_ samples: [Double], binCount: Int? = nil, maximumBinCount: Int = 10_000, showsHover: Bool = true, selection: Binding<ClosedRange<Double>?>? = nil) {
        model = HistogramModel(samples, binCount: binCount, maximumBinCount: max(1, maximumBinCount))
        self.showsHover = showsHover
        self.selection = selection
    }

    private var selected: Binding<ClosedRange<Double>?> { selection ?? $pinned }

    public var body: some View {
        switch model.bins {
        case []: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.bar")
        default:
            let transient = showsHover && !suppressesPointerHover ? hovered : nil
            let selectedBin = selected.wrappedValue.flatMap(model.bin(matching:))
            let inspectedBin = selectedBin ?? transient.flatMap(model.bin(matching:))
            let spoken = selectedBin.map { bin in Text("\(model.rangeLabel(for: bin, locale: locale)): \(bin.count, format: .number)", bundle: .module) }
            let accessibility = model.accessibilityProjection(locale: locale, layoutDirection: layoutDirection)

            HistogramMarksView(bins: model.bins, accent: theme.colors.accent).chartGesture { proxy in
                SpatialTapGesture().onEnded { tap in
                    let tapped = proxy.value(atX: tap.location.x, as: Double.self).flatMap(model.binIndex(containing:)).map { index in model.bins[index].range }
                    switch isEnabled {
                    case true: selected.wrappedValue = tapped == selected.wrappedValue ? nil : tapped
                    case false: ()
                    }
                }
            }.chartOverlay { proxy in
                ZStack {
                    ChartPlotHoverOverlay(
                        proxy: proxy, revision: model.bins, onFramesChange: { frames in plotFrames = frames },
                        onHover: { point, frames in
                            let value = point.flatMap { location in frames.flatMap { proxy.value(atX: $0.plotPoint(at: location).x, as: Double.self) } }
                            hovered = value.flatMap { raw in
                                switch model.probe(value: raw) {
                                case .hit(let range, _), .missing(let range): range
                                case .outOfRange: nil
                                }
                            }
                        })
                    switch (isEnabled, inspectedBin) {
                    case (true, let bin?):
                        ChartInspectionRuleOverlay(axis: .horizontal, plotCoordinate: proxy.position(forX: bin.midpoint), frames: plotFrames) {
                            ChartInspectionCallout(heading: Text(verbatim: model.rangeLabel(for: bin, locale: locale))) { Text(bin.count, format: .number) }
                        }
                    default: EmptyView()
                    }
                }
            }.spokenChart(accessibility).accessibilityValue(spoken ?? Text(verbatim: ""), isEnabled: spoken != nil).chartPlotHover(showsHover).focusable(isEnabled).onKeyPress(
                keys: [.leftArrow, .rightArrow, .home, .end, .escape], phases: [.down, .repeat]
            ) { press in
                switch press.heldModifiers {
                case [] where isEnabled:
                    let destination: ClosedRange<Double>? =
                        switch press.key {
                        case .escape: nil
                        case .home: model.bins.first?.range
                        case .end: model.bins.last?.range
                        default: nextSelection(forward: (press.key == .rightArrow) == (layoutDirection == .leftToRight))
                        }
                    selected.wrappedValue = destination
                    return .handled
                default: return .ignored
                }
            }.accessibilityAdjustableAction { direction in
                switch direction {
                case .increment where isEnabled: selected.wrappedValue = nextSelection(forward: true)
                case .decrement where isEnabled: selected.wrappedValue = nextSelection(forward: false)
                default: break
                }
            }.chartAppearance(series: [Int]())
        }
    }

    private func nextSelection(forward: Bool) -> ClosedRange<Double>? {
        let index = selected.wrappedValue.flatMap { range in model.bins.firstIndex { $0.range == range } }
        let next = index.map { min(model.bins.count - 1, max(0, $0 + (forward ? 1 : -1))) } ?? (forward ? 0 : model.bins.count - 1)
        return model.bins.indices.contains(next) ? model.bins[next].range : nil
    }
}

private struct HistogramMarksView: View, Equatable {
    let bins: [HistogramBin]
    let accent: AdaptiveColor

    var body: some View {
        let valueLabel = Text("Value", bundle: .module)
        let countLabel = Text("Count", bundle: .module)
        Chart { BarPlot(bins, xStart: .value(valueLabel, \.lowerBound), xEnd: .value(valueLabel, \.upperBound), y: .value(countLabel, \.count)).foregroundStyle(accent) }
    }
}
