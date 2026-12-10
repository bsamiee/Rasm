internal import Appearance
internal import Charts
internal import Foundation
internal import Pointer
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Histogram: View {
    private struct PlotBounds: Equatable {
        let plot: CGRect
        let container: CGRect
    }

    private let bins: [HistogramBin]
    private let showsHover: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @State private var selectedBinID: Double?
    @State private var plotBounds: PlotBounds?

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
            let tooltipShape = RoundedRectangle(cornerRadius: theme.radii.control, style: .continuous)
            Chart {
                BarPlot(
                    bins,
                    xStart: .value(valueLabel, \.lowerBound),
                    xEnd: .value(valueLabel, \.upperBound),
                    y: .value(countLabel, \.count),
                )
                .foregroundStyle(theme.colors.accent)

                if let selected = selectedBin, isEnabled {
                    let midpoint = (selected.lowerBound + selected.upperBound) / 2
                    RuleMark(x: .value(valueLabel, midpoint))
                        .foregroundStyle(theme.colors.secondary)
                        .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                                Text(verbatim: "\(selected.lowerBound.formatted(.number))–\(selected.upperBound.formatted(.number))")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(theme.colors.primary)
                                Text(selected.count, format: .number)
                                    .foregroundStyle(theme.colors.secondary)
                            }
                            .font(.caption.monospacedDigit())
                            .padding(theme.spacing.sm)
                            .surface(.panel, in: tooltipShape)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                        }
                        .accessibilityHidden(true)
                }
            }
            .chartOverlay { proxy in
                if showsHover {
                    let containerSize = plotBounds?.container.size ?? .zero
                    Color.clear
                        .contentShape(Rectangle())
                        .frame(width: max(0, containerSize.width), height: max(0, containerSize.height))
                        .onContinuousHover { phase in
                            guard isEnabled, !suppressesPointerHover, let bounds = plotBounds else {
                                selectedBinID = nil
                                return
                            }
                            switch phase {
                                case .active(let location):
                                    let x = location.x + bounds.container.minX - bounds.plot.minX
                                    if let value = proxy.value(atX: x, as: Double.self) {
                                        selectedBinID = bins.first { bin in value >= bin.lowerBound && value <= bin.upperBound }?.id
                                    } else {
                                        selectedBinID = nil
                                    }
                                case .ended:
                                    selectedBinID = nil
                            }
                        }
                        .onGeometryChange(for: PlotBounds?.self) { [plotAnchor = proxy.plotFrame, containerAnchor = proxy.plotContainerFrame] geometry in
                            plotAnchor.map { anchor in
                                PlotBounds(plot: geometry[anchor], container: geometry[containerAnchor ?? anchor])
                            }
                        } action: { bounds in
                            plotBounds = bounds
                        }
                        .position(x: plotBounds?.container.midX ?? 0, y: plotBounds?.container.midY ?? 0)
                        .allowsHitTesting(isEnabled)
                        .accessibilityHidden(true)
                }
            }
            .onDisappear { selectedBinID = nil }
        }
    }

    private var selectedBin: HistogramBin? {
        selectedBinID.flatMap { id in bins.first { bin in bin.id == id } }
    }
}
