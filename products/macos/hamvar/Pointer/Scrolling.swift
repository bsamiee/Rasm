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
    let reading: Motion.Reading
    let click: PointerField<TrackpadSettings.Click>
    let forceClick: Bool
    let width: CGFloat
    let cache: ResponsePlot.Cache

    @Environment(\.chartStyle) private var style
    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline
    @State private var held: (stage: Int, level: TrackpadSettings.Click, sample: Motion.Reading)?

    private var sample: Motion.Reading { held?.sample ?? reading }
    private var stages: [Int] { forceClick ? [0, 1] : [0] }

    private var active: Binding<Int?> {
        Binding(
            get: { held?.stage },
            set: { next in
                switch next {
                case let stage?: held = (stage, click.edit.value, reading)
                case nil: click.indicateClick(from: held.take()?.level)
                }
            })
    }

    private func handle(_ stage: Int) -> ChartHandle<Int>? {
        let forces = sample.thresholds.mapValues { $0[stage] }
        return forces[click.edit.value].flatMap { selected in
            NumericScale.choices(Array(forces.values), position: .linear).flatMap { scale in
                let value = click.edit.map({ forces[$0] ?? selected }) { proposed, prior in
                    forces[prior] == proposed ? prior : TrackpadSettings.Click.allCases.first { forces[$0] == proposed } ?? prior
                }
                let axis = AdjustableAxis(stage == 0 ? "Click" : "Force Click", on: scale)
                return scale.canMove ? ChartHandle(id: stage, value: value, axis: axis, along: stage == 0 ? .top : .bottom, reset: Text("Reset")) : nil
            }
        }
    }

    var body: some View {
        let thresholds = sample.thresholds.values.map { forceClick ? max($0.x, $0.y) : $0.x }
        let maximum = max(sample.pressures.maximum ?? 0, sample.clickForces.values.max() ?? 0, thresholds.max() ?? 0)
        switch maximum {
        case ...0: Text("Press the trackpad to measure click force.").foregroundStyle(.secondary).panelRow(.detail)
        default:
            let divisions = max(1, Int((width / theme.spacing.md).rounded(.down)))
            let interval = maximum / Double(divisions)
            switch Result(catching: { () throws(PointerError) in try cache.bins(sample.pressures, step: interval, divisions: divisions) }) {
            case .failure(let error): Text(error.localizedDescription).foregroundStyle(.secondary).panelRow(.detail)
            case .success(let bins): plot(bins, maximum: maximum + interval)
            }
        }
    }

    private func plot(_ bins: [SpeedDistribution.Bin], maximum: Double) -> some View {
        let thresholds = sample.thresholds[click.edit.value]
        let handles = stages.compactMap(handle)
        let summary: LocalizedStringResource =
            switch thresholds {
            case .some where forceClick: "Lines mark the median click and Force Click pressures. Selecting either changes both."
            case .some: "The line marks the median pressure at the first click."
            case nil where !sample.clickForces.isEmpty: "Diamonds mark the median first click at each measured setting."
            case nil: "The bars show the share of contacts in each measured pressure range."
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
                thresholds.map { pair in
                    RuleMark(x: .value("Threshold", pair[stage])).lineStyle(StrokeStyle(lineWidth: hairline)).foregroundStyle(.theme(.primary)).accessibilityLabel(
                        stage == 0 ? Text("Click threshold") : Text("Force Click threshold")
                    ).accessibilityValue(Text(pair[stage], format: .number))
                }
            }
        }.chartXScale(domain: 0...maximum, range: .plotDimension(padding: style.inspection.markSize)).chartYScale(domain: domain, range: .plotDimension(padding: style.inspection.markSize)).chartYAxis(
            .hidden
        ).chartXAxisLabel("Sensor force").chartAudioGraph(
            for: [forces], positions: sensor, values: ChartDimension("Share of readings", format: .percent), style: .bars(), positionDomain: 0...maximum, valueDomain: domain
        ).chartDescription("Click force", summary: summary).chartInspection(readings, pinsOnTap: false, showsCallout: true) { _, _, _, _, _ in EmptyView() }.chartOverlay { proxy in
            alternatives(in: proxy, handles: Set(handles.map(\.id)))
        }.chartHandles(
            handles, active: active,
            onClick: { _, modifiers, count in
                let reset = modifiers.contains(theme.adjustment.reset) && count == 1 ? click.resetClick : nil
                reset?()
            }
        ).chartStyle { [theme] style in
            style.inspection.handleColor = theme.colors.primary
            style.inspection.handleFill = theme.colors.primary
        }.padding(.horizontal, theme.spacing.contentPadding).frame(height: 120)
    }

    private func alternatives(in proxy: ChartProxy, handles: Set<Int>) -> some View {
        GeometryReader { geometry in
            proxy.plotFrame.map { frame in
                let area = geometry[frame]
                let inset = style.inspection.markSize / 2
                return ForEach(TrackpadSettings.Click.allCases, id: \.self) { level in
                    let selected = level == click.edit.value
                    sample.clickForces[level].map { force in
                        proxy.position(forX: force).map { position in
                            mark(level, title: "Median press", value: force, selected: selected).rotationEffect(.degrees(45)).position(
                                x: area.minX + position, y: area.maxY - style.inspection.markSize * 2)
                        }
                    }
                    ForEach(stages, id: \.self) { stage in
                        let candidate: Double? = selected && handles.contains(stage) ? nil : sample.thresholds[level]?[stage]
                        candidate.map { value in
                            proxy.position(forX: value).map { position in
                                mark(level, title: stage == 0 ? "Click" : "Force Click", value: value, selected: selected).position(
                                    x: area.minX + position, y: stage == 0 ? area.minY + inset : area.maxY - inset)
                            }
                        }
                    }
                }
            }
        }
    }

    private func mark(_ level: TrackpadSettings.Click, title: LocalizedStringResource, value: Double, selected: Bool) -> some View {
        let label = Text("\(Text(title)) · \(Text(level.label))")
        return Button {
            click.select(level)
        } label: {
            Rectangle().fill(.theme(.primary).opacity(selected ? 1 : 0)).overlay { Rectangle().stroke(.theme(.primary), lineWidth: style.inspection.ringWidth) }.frame(
                width: style.inspection.markSize, height: style.inspection.markSize
            ).padding(theme.spacing.xs).contentShape(.rect)
        }.buttonStyle(.plain).help(Text("\(label) · \(value, format: .number)")).accessibilityLabel(label).accessibilityValue(Text(value, format: .number)).accessibilityAddTraits(
            selected ? .isSelected : [])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TrackpadSettings.Click {
    var label: LocalizedStringResource {
        switch self {
        case .light: "Light"
        case .medium: "Medium"
        case .firm: "Firm"
        }
    }
}

extension PointerField where Value == TrackpadSettings.Click {
    func select(_ level: Value) {
        let previous = edit.value
        edit.set(level)
        indicateClick(from: previous)
    }

    func resetClick() {
        let previous = edit.value
        reset()
        indicateClick(from: previous)
    }

    func indicateClick(from previous: Value?) {
        let levels = Value.allCases
        let value = edit.value
        switch (previous, levels.firstIndex(of: value)) {
        case (let previous?, let position?) where value != previous: indicate?("Click · \(String(localized: value.label))", Double(position) / Double(levels.count - 1))
        default: break
        }
    }
}

extension PointerEditor {
    func timing() throws(PointerError) -> ResponsePlot? {
        let glide = subject == .padScroll
        let path: WritableKeyPath<PointerSettings, Duration?> = glide ? \.glide : thumb ? \.thumbDuration : \.wheelDuration
        let timespan = 0.0...(glide ? 2_000 : 600)
        let baseline = glide ? reading?.systemGlide : nil
        let time = field(path, fallback: baseline ?? .zero)
        let duration = time?.edit.value ?? value(path) ?? baseline ?? .zero
        let title: LocalizedStringResource = glide ? "Content speed after lift" : "Share of the step delivered"
        var plot = ResponsePlot(domain: timespan, range: 0...1, unit: "ms", response: title, quantity: .share)
        switch time {
        case let time?:
            let milliseconds = time.map({ $0 / .milliseconds(1) }, { amount, _ in .milliseconds(amount) })
            let bar = PointerBar(id: glide ? .inertia : .duration, field: milliseconds, scale: NumericScale(in: timespan, step: 10), unit: .suffix("ms"), digits: 0, minimum: "Off")
            plot.bars.append(bar)
            plot.grip(bar)
        case nil: break
        }
        switch subject {
        case .padScroll: try plot.measure(.glide(duration, comparison: baseline), editor: self, including: [duration / .milliseconds(1)])
        default:
            let key: WritableKeyPath<PointerSettings, Double?> = thumb ? \.thumbEasing : \.wheelEasing
            let smoothing = try WheelSmoothing(duration: duration, easing: value(key) ?? 1)
            let median = (thumb ? reading?.thumbRates : reading?.wheelRates)?.quantile(0.5)
            let increment = try reading?.subdivision(thumb: thumb, fine: fine)?.stepsPerIncrement ?? 1
            switch median {
            case let rate? where rate > 0:
                let gap: Double = Duration.seconds(increment / rate) / Duration.milliseconds(1)
                plot.rules += timespan.contains(gap) ? [gap] : []
            default: break
            }
            let midpoint = duration / 2
            let x = midpoint / .milliseconds(1)
            try plot.measure(.smoothing(smoothing), editor: self, including: [x, duration / .milliseconds(1)])
            switch field(key, fallback: smoothing.easing) {
            case let field?:
                let scale = NumericScale(in: 1...5, step: 0.1)
                plot.bars.append(PointerBar(id: .easing, field: field, scale: scale, unit: .multiplier, minimum: "Even"))
                switch duration {
                case .zero: break
                default:
                    func share(_ amount: Double) throws(PointerError) -> Double { try WheelSmoothing(duration: duration, easing: amount).fraction(at: midpoint) }
                    let ordinate = try field.projecting(
                        { amount throws(PointerError) in SIMD2(x, try share(amount)) }, report: report,
                        write: { point, _ throws(PointerError) in try scale.snap(WheelSmoothing(duration: duration, midpointShare: point.y).easing) })
                    let horizontal = AdjustableAxis("Time", on: NumericScale(in: x...x))
                    let shares = try share(scale.range.lowerBound)...share(scale.range.upperBound)
                    let vertical = AdjustableAxis("Share", on: NumericScale(in: shares), format: .percent)
                    plot.handles.append(ChartHandle(id: .easing, point: ordinate.edit, x: horizontal, y: vertical, reset: Text("Reset")))
                }
            case nil: break
            }
        }
        return plot.bars.isEmpty ? nil : plot
    }
}
