internal import Accessibility
internal import Algorithms
internal import Charts
internal import Foundation
internal import Interface
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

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

    public init(_ samples: [Double], binCount: Int? = nil, showsHover: Bool = true, selection: Binding<ClosedRange<Double>?>? = nil) {
        model = HistogramModel(samples, binCount: binCount)
        self.showsHover = showsHover
        self.selection = selection
    }

    private var selected: Binding<ClosedRange<Double>?> { selection ?? $pinned }

    public var body: some View {
        switch model.bins {
        case []: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.bar")
        default:
            let transient = showsHover && !suppressesPointerHover ? hovered : nil
            let inspectedBin =
                selected.wrappedValue.flatMap { range in model.bins.first { $0.range == range } }
                ?? transient.flatMap { range in model.bins.first { $0.range == range } }
            let spoken: Text? = selected.wrappedValue.flatMap { range in
                model.bins.first { $0.range == range }.map { bin in
                    Text("\(model.rangeLabel(for: bin, locale: locale)): \(bin.count, format: .number)", bundle: .module)
                }
            }
            let position = Binding(
                get: { selected.wrappedValue.flatMap { range in model.bins.first { $0.range == range }?.midpoint } },
                set: { value in selected.wrappedValue = value.flatMap(model.binIndex(containing:)).map { model.bins[$0].range } })
            let accessibility = model.accessibilityProjection(locale: locale, layoutDirection: layoutDirection)

            HistogramMarksView(bins: model.bins, accent: theme.colors.accent)
                .chartXSelection(value: isEnabled ? position : .constant(position.wrappedValue))
                .chartGesture { proxy in SpatialTapGesture().onEnded { tap in proxy.selectXValue(at: tap.location.x) } }
                .chartOverlay { proxy in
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
                        switch isEnabled ? inspectedBin : nil {
                        case let bin?:
                            ChartInspectionRuleOverlay(axis: .horizontal, plotCoordinate: proxy.position(forX: bin.midpoint), frames: plotFrames) {
                                ChartInspectionCallout(heading: Text(verbatim: model.rangeLabel(for: bin, locale: locale))) {
                                    Text(bin.count, format: .number)
                                }
                            }
                        case nil: EmptyView()
                        }
                    }
                }.accessibilityChartDescriptor(ChartAccessibilityDescriptorBridge(projection: accessibility))
                .accessibilityValue(spoken ?? Text(verbatim: ""), isEnabled: spoken != nil)
                .chartPlotHover(showsHover).focusable(isEnabled)
                .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end, .escape], phases: [.down, .repeat]) { press in
                    switch press.modifiers {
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
        Chart {
            BarPlot(bins, xStart: .value(valueLabel, \.lowerBound), xEnd: .value(valueLabel, \.upperBound), y: .value(countLabel, \.count)).foregroundStyle(accent)
        }
    }
}
