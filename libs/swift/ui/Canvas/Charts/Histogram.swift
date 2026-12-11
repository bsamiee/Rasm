internal import Algorithms
internal import Appearance
internal import Charts
internal import Foundation
internal import Interaction
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Histogram: View {
    private let bins: [HistogramBin]
    private let showsHover: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @State private var selectedBinIndex: Int?
    @State private var plotFrames: ChartPlotFrames?

    public init(_ samples: [Double], binCount: Int? = nil, showsHover: Bool = true) {
        bins = HistogramBin.counts(samples, binCount: binCount)
        self.showsHover = showsHover
    }

    public var body: some View {
        if bins.isEmpty {
            ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.bar")
        } else {
            let valueLabel = Text("Value", bundle: .module)
            let countLabel = Text("Count", bundle: .module)
            Chart {
                BarPlot(
                    bins,
                    xStart: .value(valueLabel, \.lowerBound),
                    xEnd: .value(valueLabel, \.upperBound),
                    y: .value(countLabel, \.count),
                )
                .foregroundStyle(theme.colors.accent)

                if let index = selectedBinIndex, bins.indices.contains(index), isEnabled {
                    let selected = bins[index]
                    let midpoint = (selected.lowerBound + selected.upperBound) / 2
                    RuleMark(x: .value(valueLabel, midpoint))
                        .foregroundStyle(theme.colors.secondary)
                        .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                            ChartInspectionCallout(
                                heading: Text("\(selected.lowerBound, format: .number)–\(selected.upperBound, format: .number)", bundle: .module)
                            ) {
                                Text(selected.count, format: .number)
                            }
                        }
                        .accessibilityHidden(true)
                }
            }
            .chartOverlay { proxy in
                if showsHover {
                    ChartPlotHoverOverlay(
                        proxy: proxy,
                        frames: plotFrames,
                        isInteractive: isEnabled,
                        onFramesChange: { plotFrames = $0 },
                        onHover: { phase, frames in
                            guard isEnabled, !suppressesPointerHover else {
                                selectedBinIndex = nil
                                return
                            }
                            switch phase {
                                case .active(let location):
                                    let x = location.x + frames.container.minX - frames.plot.minX
                                    selectedBinIndex = proxy.value(atX: x, as: Double.self).flatMap(binIndex(containing:))
                                case .ended:
                                    selectedBinIndex = nil
                            }
                        },
                    )
                }
            }
            .onDisappear { selectedBinIndex = nil }
        }
    }

    private func binIndex(containing value: Double) -> Int? {
        guard !bins.isEmpty else { return nil }
        let idx = bins.partitioningIndex { bin in bin.upperBound >= value }
        guard bins.indices.contains(idx), value >= bins[idx].lowerBound, value <= bins[idx].upperBound else { return nil }
        return idx
    }
}
