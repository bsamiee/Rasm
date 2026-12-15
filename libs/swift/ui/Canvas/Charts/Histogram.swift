internal import Algorithms
internal import Charts
internal import Foundation
internal import Interface
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Histogram: View {
    private let bins: [HistogramBin]
    private let showsHover: Bool
    private let selection: Binding<ClosedRange<Double>?>?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @State private var pinned: ClosedRange<Double>?
    @State private var hovered: ClosedRange<Double>?

    public init(_ samples: [Double], binCount: Int? = nil, showsHover: Bool = true, selection: Binding<ClosedRange<Double>?>? = nil) {
        bins = HistogramBin.counts(samples, binCount: binCount)
        self.showsHover = showsHover
        self.selection = selection
    }

    private var selected: Binding<ClosedRange<Double>?> { selection ?? $pinned }

    public var body: some View {
        switch bins {
        case []: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.bar")
        default:
            let valueLabel = Text("Value", bundle: .module)
            let countLabel = Text("Count", bundle: .module)
            let transient = showsHover && !suppressesPointerHover ? hovered : nil
            let bin = selected.wrappedValue.flatMap { range in bins.first { $0.range == range } } ?? transient.flatMap { range in bins.first { $0.range == range } }
            let position = Binding(
                get: { selected.wrappedValue.flatMap { range in bins.first { $0.range == range }?.midpoint } },
                set: { value in selected.wrappedValue = value.flatMap(binIndex(containing:)).map { bins[$0].range } })
            Chart {
                BarPlot(bins, xStart: .value(valueLabel, \.lowerBound), xEnd: .value(valueLabel, \.upperBound), y: .value(countLabel, \.count)).foregroundStyle(theme.colors.accent)
                switch bin {
                case let bin? where isEnabled:
                    RuleMark(x: .value(valueLabel, bin.midpoint)).foregroundStyle(theme.colors.secondary).annotation(
                        position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
                    ) { ChartInspectionCallout(heading: Text("\(bin.lowerBound, format: .number)–\(bin.upperBound, format: .number)", bundle: .module)) { Text(bin.count, format: .number) } }
                    .accessibilityHidden(true)
                default: ChartContentBuilder.buildBlock()
                }
            }.chartXSelection(value: isEnabled ? position : .constant(position.wrappedValue)).chartGesture { proxy in SpatialTapGesture().onEnded { tap in proxy.selectXValue(at: tap.location.x) } }
                .chartOverlay { proxy in
                    ChartPlotHoverOverlay(
                        proxy: proxy, revision: bins, onFramesChange: { _ in },
                        onHover: { point, frames in
                            let value = point.flatMap { location in frames.flatMap { proxy.value(atX: $0.plotPoint(at: location).x, as: Double.self) } }
                            hovered = value.flatMap(binIndex(containing:)).map { bins[$0].range }
                        })
                }.chartPlotHover(showsHover).focusable(isEnabled).onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end], phases: [.down, .repeat]) { press in
                    switch press.modifiers {
                    case [] where isEnabled:
                        let destination: ClosedRange<Double>? =
                            switch press.key {
                            case .home: bins.first?.range
                            case .end: bins.last?.range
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
        let index = selected.wrappedValue.flatMap { range in bins.firstIndex { $0.range == range } }
        let next = index.map { min(bins.count - 1, max(0, $0 + (forward ? 1 : -1))) } ?? (forward ? 0 : bins.count - 1)
        return bins.indices.contains(next) ? bins[next].range : nil
    }

    private func binIndex(containing value: Double) -> Int? {
        let index = bins.partitioningIndex { bin in bin.upperBound > value }
        return switch (bins.indices.contains(index), bins.last) {
        case (true, _) where value >= bins[index].lowerBound: index
        case (false, let last?) where value == last.upperBound: bins.endIndex - 1
        default: nil
        }
    }
}
