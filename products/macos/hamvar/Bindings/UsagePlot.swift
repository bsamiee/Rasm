internal import Canvas
internal import Charts
internal import Color
internal import Foundation
internal import InputMapping
internal import Interface
internal import SwiftUI
private import simd

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct UsageReadings: ChartReadings, Sendable {
    struct Suggestion: Hashable, Sendable {
        let threshold: TimingThreshold
        let setting: Double
        let delay: Double
    }

    struct Point: Identifiable, Hashable, Sendable {
        enum ID: Hashable, Sendable {
            case binding(UUID)
            case candidate(Usage.Candidate.ID)

            var symbol: BasicChartSymbolShape {
                switch self {
                case .binding: .circle
                case .candidate: .diamond
                }
            }
        }

        let id: ID
        let title: String
        let frequency: Double
        let delay: Double
        var days: Int?
        var misfiring = false
        var suggestion: Suggestion?
        var estimated = false

        var loss: String {
            switch (days, frequency) {
            case (0, _): "No days observed"
            case (_, 0): "Never fired"
            default:
                Duration(milliseconds: delay * frequency).map { total in
                    let duration = total.formatted(.units(allowed: [.minutes, .seconds], width: .narrow, fractionalPart: .show(length: 1)))
                    return "\(estimated ? "≈ " : "")\(duration) a day"
                } ?? "Daily delay unavailable"
            }
        }

        var x: Double { frequency[within: UsageReadings.frequency] }
        var y: Double { delay[within: UsageReadings.delay] }
    }

    static let frequency = 0.1...1000.0
    static let delay = 1.0...2000.0
    static let budget = 10.0

    let positions: ArraySlice<Point>
    var axes: Axis.Set { [.horizontal, .vertical] }

    func position(at point: CGPoint, in proxy: ChartProxy) -> Point? {
        nearest { sample in proxy.position(for: (sample.x, sample.y)).map { location in SIMD2(Double(location.x - point.x), Double(location.y - point.y)) } }
    }

    func coordinate(of position: Point, in proxy: ChartProxy) -> CGFloat? { proxy.position(forX: position.x) }

    func neighbor(of position: Point, toward direction: MoveCommandDirection) -> Point? {
        switch direction {
        case .left: return adjacent(to: position, direction: .decrement)
        case .right: return adjacent(to: position, direction: .increment)
        case .up, .down:
            let x = position.x
            let y = position.y
            let upward = direction == .up
            return nearest { candidate in
                let beyond = upward ? candidate.y > y : candidate.y < y
                return beyond ? SIMD2(log(candidate.x / x), log(candidate.y / y)) : nil
            }
        @unknown default: return nil
        }
    }

    private func nearest(offset: @escaping (Point) -> SIMD2<Double>?) -> Point? {
        let hits = positions.lazy.compactMap { sample -> (sample: Point, distance: Double)? in offset(sample).map { (sample, simd_length_squared($0)) } }
        return hits.min { candidate, current in candidate.distance < current.distance }?.sample
    }

    func reading(of position: Point, in locale: Locale) -> ChartReading? {
        let frequency = position.frequency.formatted(.number.locale(locale).precision(.fractionLength(0...1)))
        let delay = position.delay.formatted(.number.locale(locale).precision(.fractionLength(0)))
        let delayLabel = position.estimated ? "≈ \(delay) ms" : "\(delay) ms"
        return ChartReading(heading: position.title, entries: [.init(text: "\(frequency) a day"), .init(text: delayLabel), .init(text: position.loss)])
    }
}

struct UsagePlot: View {
    let readings: UsageReadings
    @Binding var selected: UsageReadings.Point.ID?

    @Environment(\.theme.spacing) private var spacing
    @Environment(\.chartStyle) private var style

    var body: some View {
        let unused = readings.positions.prefix { $0.frequency == 0 }
        let fired = UsageReadings(positions: readings.positions.dropFirst(unused.count))
        let pick = Binding<UsageReadings.Point?>(get: { fired.positions.first { $0.id == selected } }, set: { selected = $0?.id })
        VStack(alignment: .leading, spacing: spacing.md) {
            HStack(spacing: spacing.sm) {
                if !unused.isEmpty {
                    Menu {
                        ForEach(unused) { point in Button("\(point.title) · \(point.loss)") { selected = selected == point.id ? nil : point.id } }
                    } label: {
                        Text(unused.count, format: .number).monospacedDigit().padding(.horizontal, spacing.sm).frame(maxHeight: .infinity).background { hatching }.contentShape(.rect).foregroundStyle(
                            .theme(unused.contains { $0.id == selected } ? .accent : .secondary))
                    }.menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize(horizontal: true, vertical: false).accessibilityLabel("Bindings without recorded actions").help(
                        "Bindings without recorded actions")
                }
                chart(fired).chartInspection(fired, selection: pick).aspectRatio(2, contentMode: .fit).overlay {
                    if fired.positions.isEmpty { Text("No recorded actions").textRole(.caption).padding(spacing.sm).background(.regularMaterial, in: .capsule) }
                }
            }
            HStack {
                Label("Misfires", systemImage: "circle.fill").foregroundStyle(.theme(.info))
                Label("Suggested", systemImage: "circle")
                Label("Macro", systemImage: "diamond.fill")
            }.textRole(.caption).foregroundStyle(.theme(.secondary))
        }
    }

    private var hatching: some View {
        let stride = spacing.sm
        return SwiftUI.Canvas { context, size in
            let gradient = Gradient(colors: [.clear, .clear, .secondary])
            let fill = GraphicsContext.Shading.linearGradient(gradient, startPoint: .zero, endPoint: CGPoint(x: stride, y: stride), options: .repeat)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: fill)
        }.accessibilityHidden(true)
    }

    private func chart(_ readings: UsageReadings) -> some View {
        Chart {
            ForEach([1.0, UsageReadings.budget, 60.0], id: \.self) { seconds in
                let total = Duration.seconds(seconds).milliseconds
                let lower = max(UsageReadings.frequency.lowerBound, total / UsageReadings.delay.upperBound)
                let upper = min(UsageReadings.frequency.upperBound, total / UsageReadings.delay.lowerBound)
                ForEach([lower, upper], id: \.self) { x in
                    LineMark(x: .value("Fires a day", x), y: .value("Delay", total / x), series: .value("Seconds per day", seconds)).lineStyle(
                        StrokeStyle(lineWidth: style.marks.guideLineWidth, dash: style.marks.guideDashPattern ?? [spacing.xs, spacing.xs])
                    ).foregroundStyle(.theme(seconds == UsageReadings.budget ? .accent : .borderSubtle)).annotation(position: .leading) {
                        if x == upper { Text(Duration.seconds(seconds).formatted(.units(width: .narrow))).textRole(.caption) }
                    }
                }
            }
            ForEach(readings.positions) { point in
                let size = point.id == selected ? style.inspection.markSize : style.marks.symbolSize
                PointMark(x: .value("Fires a day", point.x), y: .value("Delay", point.y)).symbol(point.id.symbol).symbolSize(CGSize(width: size, height: size)).foregroundStyle(
                    .theme(point.misfiring ? .info : point.id == selected ? .accent : .primary)
                ).accessibilityLabel(Text(point.title)).accessibilityValue(Text(point.loss))
                if let suggestion = point.suggestion {
                    PointMark(x: .value("Fires a day", point.x), y: .value("Suggested delay", suggestion.delay[within: UsageReadings.delay])).symbol {
                        Circle().strokeBorder(.theme(point.id == selected ? .accent : .secondary), lineWidth: style.marks.guideLineWidth).frame(width: size, height: size)
                    }
                }
            }
        }.chartXScale(domain: UsageReadings.frequency, type: .log).chartYScale(domain: UsageReadings.delay, type: .log).chartXAxisLabel("Fires a day").chartYAxisLabel("Delay (ms)").chartLegend(
            .hidden
        ).accessibilityLabel("Usage")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UsageReadings.Point {
    @MainActor init(row: InputBinding<ActionValue>, in rule: InputRule<ActionValue>, observed: Usage.Point, baseline: InputTiming, current: InputTiming) {
        let rate = observed.perDay ?? 0
        let measured = observed.median?.milliseconds ?? 0
        let phases = Set(row.outputs.lazy.map(\.phase))
        let threshold: TimingThreshold? =
            switch row.trigger {
            case .wheel: nil
            case _ where !rule.enabled || !row.enabled || row.disposition != .run || phases.isEmpty: nil
            case _ where phases.isSubset(of: [.left, .right, .up, .down]): .distance
            case _ where phases == [.held] || phases == [.delayed] && current.delay == nil && baseline.delay == nil: .held
            default: nil
            }
        let delay =
            threshold.map { threshold in
                let field = threshold.setting.field
                let start = baseline[keyPath: field]
                let scale = start > 0 ? current[keyPath: field] / start : 1
                let estimate = measured * scale
                return estimate.isFinite && estimate >= 0 ? estimate : measured
            } ?? measured
        let budget = Duration.seconds(UsageReadings.budget).milliseconds
        let suggestion = threshold.flatMap { threshold -> UsageReadings.Suggestion? in
            let now = current[keyPath: threshold.setting.field]
            switch delay * rate {
            case let cost where cost > budget && cost.isFinite && now > 0:
                let setting = threshold.scale().snap((now * (budget / cost)).rounded(.down))
                return setting < now ? .init(threshold: threshold, setting: setting, delay: delay * (setting / now)) : nil
            default: return nil
            }
        }
        self.init(
            id: .binding(row.id), title: row.title(in: rule), frequency: rate, delay: delay, days: observed.days, misfiring: observed.isMisfiring, suggestion: suggestion, estimated: delay != measured)
    }
}
