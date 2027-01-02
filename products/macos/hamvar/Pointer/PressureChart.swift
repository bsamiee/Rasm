internal import Canvas
internal import Charts
internal import Color
internal import Foundation
internal import Interface
internal import Pointer
internal import SwiftUI
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

struct PressureChart: View {
    private enum Stage: Int, CaseIterable, Sendable {
        case click
        case forceClick

        var spec: (title: LocalizedStringResource, threshold: LocalizedStringResource, edge: Edge) {
            switch self {
            case .click: ("Click", "Click threshold", .top)
            case .forceClick: ("Force Click", "Force Click threshold", .bottom)
            }
        }
    }

    let presses: PressMeasurement.Reading
    let click: PointerField<TrackpadSettings.Click>
    let second: PointerField<TrackpadSettings.Click>
    let usesForceClick: Bool
    let width: CGFloat
    let cache: ResponsePlot.Cache

    @Environment(\.chartStyle) private var style
    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline
    @State private var held: (stage: Stage, level: TrackpadSettings.Click, sample: PressMeasurement.Reading)?

    private var sample: PressMeasurement.Reading { held?.sample ?? presses }
    private var stages: [Stage] { usesForceClick ? Stage.allCases : [.click] }

    private func reading(_ stage: Stage) -> (field: PointerField<TrackpadSettings.Click>, forces: [TrackpadSettings.Click: Double]) {
        switch stage {
        case .click: (click, sample.first)
        case .forceClick: (second, sample.second)
        }
    }

    private var active: Binding<Stage?> {
        Binding(
            get: { held?.stage },
            set: { next in
                let last = held
                held = next.map { stage in (stage, reading(stage).field.edit.value, presses) }
                let selected = last.map { reading($0.stage).field }
                selected?.indicateClick(from: last?.level)
            })
    }

    private func handle(_ stage: Stage) -> ChartHandle<Stage>? {
        let (click, forces) = reading(stage)
        return forces[click.edit.value].flatMap { selected in
            NumericScale.choices(Array(forces.values), position: .linear).flatMap { scale in
                let value = click.edit.map({ level in forces[level] ?? selected }) { proposed, prior in
                    forces[prior] == proposed ? prior : TrackpadSettings.Click.allCases.first { level in forces[level] == proposed } ?? prior
                }
                return scale.canMove ? ChartHandle(id: stage, value: value, axis: AdjustableAxis(stage.spec.title, on: scale), along: stage.spec.edge, reset: (Text("Reset"), click.resetClick)) : nil
            }
        }
    }

    var body: some View {
        let thresholds = stages.compactMap { reading($0).forces.values.max() }
        let maximum = max(sample.pressures.maximum ?? 0, sample.clicks.values.max() ?? 0, thresholds.max() ?? 0)
        switch maximum {
        case ...0: Text("Press the trackpad to measure click force.").foregroundStyle(.secondary).modifier(RowMetrics.detail)
        default:
            let divisions = max(1, Int((width / theme.spacing.md).rounded(.down)))
            let interval = maximum / Double(divisions)
            switch Result(catching: { () throws(PointerError) in
                try cache.histogram.bins(for: sample.pressures, step: interval, divisions: divisions) { () throws(PointerError) in
                    try sample.pressures.bins(countSpeed: interval, wholeCounts: divisions)
                }
            }) {
            case .failure(let error): Text(error.localizedDescription).foregroundStyle(.secondary).modifier(RowMetrics.detail)
            case .success(let bins): plot(bins, maximum: maximum + interval)
            }
        }
    }

    private func plot(_ bins: [SpeedDistribution.Bin], maximum: Double) -> some View {
        let thresholds = Dictionary(
            uniqueKeysWithValues: stages.compactMap { stage in
                let (field, forces) = reading(stage)
                return forces[field.edit.value].map { (stage, $0) }
            })
        let handles = stages.compactMap(handle)
        let summary: LocalizedStringResource =
            switch (thresholds[.click], thresholds[.forceClick]) {
            case (.some, .some): "Lines mark the median click and Force Click pressures. Adjust each threshold separately."
            case (.some, nil): "The line marks the median pressure at the first click."
            case (nil, .some): "The line marks the median Force Click pressure."
            case (nil, nil) where !sample.clicks.isEmpty: "Diamonds mark the median first click at each measured setting."
            case (nil, nil): "The bars show the share of contacts in each measured pressure range."
            }
        let domain = 0...(bins.lazy.map(\.share).max() ?? 1)
        let forces = ChartSeries<Double>(String(localized: "Contact pressure"), samples: bins.map { bin in .init((bin.speeds.lowerBound + bin.speeds.upperBound) / 2, bin.share) })
        let counts = bins.map { HistogramData.Bin(range: $0.speeds, count: $0.count) }
        let data = HistogramData(bins: counts) ?? []
        let sensor = ChartDimension<Double>("Sensor force", format: .number.precision(.fractionLength(0...2)))
        let readings = HistogramReadings(data, values: sensor, counts: ChartDimension("Samples"))
        return Chart {
            BarPlot(bins, xStart: .value("Force", \.speeds.lowerBound), xEnd: .value("Force", \.speeds.upperBound), y: .value("Share", \.share)).foregroundStyle(.theme(.highlight))
            ForEach(stages, id: \.self) { stage in
                thresholds[stage].map { amount in
                    RuleMark(x: .value("Threshold", amount)).lineStyle(StrokeStyle(lineWidth: hairline)).foregroundStyle(.theme(.primary)).accessibilityLabel(Text(stage.spec.threshold))
                        .accessibilityValue(Text(amount, format: .number))
                }
            }
        }.chartXScale(domain: 0...maximum, range: .plotDimension(padding: style.inspection.markSize)).chartYScale(domain: domain, range: .plotDimension(padding: style.inspection.markSize)).chartYAxis(
            .hidden
        ).chartXAxisLabel("Sensor force").chartAudioGraph(
            for: [forces], positions: sensor, values: ChartDimension("Share of readings", format: .percent), style: .bars(), positionDomain: 0...maximum, valueDomain: domain
        ).chartDescription("Click force", summary: summary).chartInspection(readings, pinsOnTap: false, showsCallout: true) { _, _, proxy, plot, visible in
            ForEach(TrackpadSettings.Click.allCases, id: \.self) { level in
                let selected = level == click.edit.value
                sample.clicks[level].map { force in
                    proxy.choice(
                        Text("Median press · \(Text(level.title))"), value: force, label: Text(force, format: .number), in: plot, visible: visible, along: .bottom, inset: style.inspection.labelInset,
                        symbol: .diamond, isSelected: selected
                    ) { click.select(level) }
                }
                ForEach(stages.filter { stage in level != reading(stage).field.edit.value || !handles.contains { handle in handle.id == stage } }, id: \.self) { stage in
                    let (field, forces) = reading(stage)
                    forces[level].map { amount in
                        proxy.choice(
                            Text("\(Text(stage.spec.title)) · \(Text(level.title))"), value: amount, label: Text(amount, format: .number), in: plot, visible: visible, along: stage.spec.edge,
                            isSelected: level == field.edit.value
                        ) { field.select(level) }
                    }
                }
            }
        }.chartHandles(handles, active: active).chartStyle { [theme] style in
            style.inspection.handleColor = theme.colors.primary
            style.inspection.handleFill = theme.colors.primary
        }.padding(.horizontal, theme.spacing.contentPadding).frame(height: style.compactPlotHeight)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerField<TrackpadSettings.Click> {
    func select(_ level: Value) { change { edit.set(level) } }

    func resetClick() { change(edit.reset) }

    private func change(_ work: () -> Void) {
        let previous = edit.value
        work()
        indicateClick(from: previous)
    }

    func indicateClick(from previous: Value?) {
        indicate(from: previous) { level in
            let levels = Value.allCases
            return PointerNotice(title: "Click · \(String(localized: level.title))", fraction: Double(levels.firstIndex(of: level) ?? levels.startIndex) / Double(levels.count - 1))
        }
    }
}
