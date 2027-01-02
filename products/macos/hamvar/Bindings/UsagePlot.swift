private import Algorithms
private import Canvas
private import Charts
private import Color
internal import Foundation
internal import InputMapping
private import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct UsagePlot: View {
    struct Suggestion: Sendable {
        let binding: UUID
        let threshold: BindingTiming.Threshold
        let setting: Double
        let delay: Double
    }

    struct Point: Identifiable, Sendable {
        enum ID: Hashable, Sendable {
            case binding(UUID)
            case candidate(Usage.Candidate.ID)
        }

        let id: ID
        let title: String
        let frequency: Double
        let delay: Double
        var measurement: (observation: Usage.Point, suggestion: Suggestion?, isEstimated: Bool)?

        var loss: LocalizedStringResource {
            let total = frequency * delay
            return switch (measurement?.observation.days, frequency) {
            case (0, _): "No days observed"
            case (_, 0): "Never fired"
            case _ where !total.isFinite || total >= Double(Int64.max): "Daily delay unavailable"
            case _ where measurement?.isEstimated == true: "About \(Duration.milliseconds(total), format: .units(width: .abbreviated)) a day"
            default: "\(Duration.milliseconds(total), format: .units(width: .abbreviated)) a day"
            }
        }

        @MainActor static func binding(
            row: TriggerBinding<ActionValue>, in rule: MappingRule<ActionValue>, observed: Usage.Point, baseline: BindingTiming, current: BindingTiming, budget: Duration
        ) -> Self {
            let rate = observed.perDay ?? 0
            let measured = (observed.median ?? .zero) / .milliseconds(1)
            let phases = Set(row.outputs.lazy.map(\.phase))
            let threshold = row.thresholds(under: current).first { threshold in
                switch threshold {
                case .dragDistance: !phases.isEmpty && phases.allSatisfy { $0.directsMotion && $0 != .changed }
                case .longPress: phases == [.held]
                case .delay: phases == [.delayed]
                case .tapAlone, .stepPause, .chord, .doublePress, .debounce, .wheelDistance, .sampling, .sequence, .repeatDelay, .repeatInterval, .strokeTolerance: false
                }
            }
            let active = rule.enabled && row.enabled && row.disposition == .run ? threshold : nil
            let delay =
                active.map { field in
                    let start = baseline[threshold: field]
                    let estimate = start > 0 ? measured * current[threshold: field] / start : measured
                    return estimate.isFinite && estimate >= 0 ? estimate : measured
                } ?? measured
            let suggestion = active.flatMap { field -> UsagePlot.Suggestion? in
                let now = current[threshold: field]
                let cost = rate * delay
                let limit = budget / .milliseconds(1)
                let scale = NumericScale(in: field.limits, step: 1)
                let setting = cost.isFinite && cost > limit && now > 0 ? scale.snap((now * (limit / cost)).rounded(.down)) : now
                return setting < now ? .init(binding: row.id, threshold: field, setting: setting, delay: delay * (setting / now)) : nil
            }
            let title = rule.name.isEmpty ? row.title : String(localized: "\(rule.name) · \(row.title)")
            return Self(id: .binding(row.id), title: title, frequency: rate, delay: delay, measurement: (observed, suggestion, delay != measured))
        }

        fileprivate func reading(_ locale: Locale) -> ChartReading {
            let time = measurement?.isEstimated == true ? String(localized: "About \(delay, format: .number) ms", locale: locale) : String(localized: "\(delay, format: .number) ms", locale: locale)
            let rate = String(localized: "\(frequency, format: .number) a day", locale: locale)
            var daily = loss
            daily.locale = locale
            return ChartReading(heading: title, entries: [.init(text: rate), .init(text: time), .init(text: String(localized: daily))])
        }
    }

    let points: [Point]
    @Binding var selected: Point.ID?
    let budget: Duration
    let apply: @MainActor (Suggestion) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.chartStyle) private var style

    var body: some View {
        let spacing = theme.spacing
        let measured = points.filter { $0.frequency > 0 }
        let resolution = ContinuousClock().minimumResolution / .milliseconds(1)
        let data = points.map { point in
            let warning = point.measurement?.observation.isMisfiring == true ? (color: theme.colors.info.swiftUIColor, annotation: Text(Image(systemName: theme.symbols.warning.name))) : nil
            return ChartPoint(
                id: point.id, at: SIMD2(point.frequency, max(resolution, point.delay)), style: .init(color: warning?.color, symbol: point.measurement == nil ? .diamond : .circle),
                annotation: warning?.annotation,
                suggestion: point.measurement?.suggestion.map { proposal in (SIMD2(point.frequency, max(resolution, proposal.delay)), Text("Reduce delay"), { @MainActor _ in apply(proposal) }) },
                reading: point.reading)
        }
        VStack(alignment: .leading, spacing: spacing.md) {
            SeriesChart.scatter(
                data, positions: .init("Fires a day"), values: .init("Delay (ms)"), positionScale: .init(.logarithmic), valueScale: .init(.logarithmic), selection: $selected,
                strip: Text("Bindings without recorded actions"), stripEdge: .leading, hatch: (Gradient(colors: [.clear, .clear, .secondary]), CGSize(width: spacing.sm, height: spacing.sm)),
                layers: guides(measured, resolution: resolution)
            ).aspectRatio(style.plotAspectRatio, contentMode: .fit).accessibilityLabel("Usage").overlay {
                measured.isEmpty ? Text("No recorded actions").textRole(.caption).allowsHitTesting(false) : nil
            }
            HStack {
                Label("Misfires", systemImage: theme.symbols.warning.name).foregroundStyle(.theme(.info))
                Label("Suggested", systemImage: "circle")
                Label("Macro", systemImage: "diamond.fill")
            }.textRole(.caption).foregroundStyle(.theme(.secondary))
        }
    }

    private func guides(_ measured: [Point], resolution: Double) -> ChartLayers? {
        let delay = measured.flatMap { point in [point.delay, point.measurement?.suggestion?.delay].compactMap { $0.map { max(resolution, $0) } } }
        switch (measured.map(\.frequency).minAndMax(), delay.minAndMax()) {
        case (nil, _), (_, nil): return nil
        case (let x?, let y?):
            let minute = Measurement(value: 1, unit: UnitDuration.minutes).converted(to: .seconds)
            let totals = Set([.seconds(1), budget, Duration.seconds(minute.value)]).sorted()
            let guides = totals.compactMap { total -> (total: Duration, endpoints: [Double])? in
                let milliseconds = total / .milliseconds(1)
                let lower = max(x.min, milliseconds / y.max)
                let upper = min(x.max, milliseconds / y.min)
                return lower < upper ? (total, [lower, upper]) : nil
            }
            return ChartLayers(underlay: {
                ForEach(guides, id: \.total) { total, endpoints in
                    let milliseconds = total / .milliseconds(1)
                    ForEach(endpoints, id: \.self) { frequency in
                        LineMark(x: .value("Fires a day", frequency), y: .value("Delay (ms)", milliseconds / frequency), series: .value("Daily delay", milliseconds)).lineStyle(
                            StrokeStyle(lineWidth: style.marks.guideLineWidth, dash: style.marks.guideDashPattern ?? [])
                        ).foregroundStyle(.theme(total == budget ? .accent : .borderSubtle)).annotation(position: .leading) {
                            frequency == endpoints.last ? Text(total, format: .units(width: .narrow)).textRole(.caption) : nil
                        }
                    }
                }
            })
        }
    }
}
