public import Appearance
public import Charts
public import Foundation
internal import Pointer
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Histogram: View {
    private let bins: [HistogramBin]
    private let showsHover: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @State private var selectedBinID: Double?
    @State private var plotBounds: (plot: CGRect, container: CGRect)?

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
                            VStack(alignment: .leading, spacing: theme.spacing.tight) {
                                Text("\(Text(selected.lowerBound, format: .number))–\(Text(selected.upperBound, format: .number))")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(theme.colors.primary)
                                Text(selected.count, format: .number)
                                    .foregroundStyle(theme.colors.secondary)
                            }
                            .font(.caption.monospacedDigit())
                            .padding(theme.spacing.compact)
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
                        .onGeometryChange(for: (plot: CGRect, container: CGRect)?.self) { geometry in
                            proxy.plotFrame.map { anchor in
                                (geometry[anchor], geometry[proxy.plotContainerFrame ?? anchor])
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
