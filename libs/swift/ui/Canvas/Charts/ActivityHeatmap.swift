internal import Accessibility
internal import Algorithms
internal import Charts
internal import Color
internal import ColorUI
public import Foundation
internal import Interface
internal import MemberwiseInit
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ActivityDay: Equatable, Sendable {
    @Init(label: "_") public let date: Date
    public let count: Int
    @Init(default: nil) public let label: LocalizedStringResource?
}

@MemberwiseInit(.public) public struct ActivityHeatmap: View {
    @Init(.ignore) @Environment(\.chartDescription) private var description
    @Init(.ignore) @Environment(\.chartStyle) private var chartStyle
    @Init(.ignore) @Environment(\.layoutDirection) private var layoutDirection
    @Init(.ignore) @Environment(\.locale) private var locale
    @Init(.ignore) @Environment(\.displayedCalendar) private var environmentCalendar

    @Init(.ignore) @State private var model: (input: ActivityCalendar.Input, calendar: ActivityCalendar?)? = nil
    @Init(.ignore) @State private var pinned: Date? = nil
    @Init(.ignore) @State private var scrollWeek = 0.0

    @Init(.public, label: "_") private let days: [ActivityDay]
    @Init(.public) private let range: ClosedRange<Date>
    @Init(.public, default: nil) private let calendar: Calendar?
    @Init(.public, default: []) private let colors: [SwiftUI.Color]
    @Init(.public, default: nil) private let selection: Binding<Date?>?
    @Init(.public, default: nil) private let scroll: Binding<Double>?

    public var body: some View {
        let input = ActivityCalendar.Input(days: days, range: range, calendar: self.calendar ?? environmentCalendar)
        let calendar = model.flatMap { model -> ActivityCalendar?? in model.input == input ? .some(model.calendar) : nil } ?? ActivityCalendar(input)
        Group {
            switch calendar {
            case let calendar?: heatmap(ActivityReadings(model: calendar, locale: calendar.calendar.locale ?? locale, ratio: chartStyle.heatmap.fillRatio))
            case nil: chartStyle.empty(symbol: "calendar")
            }
        }.onChange(of: input, initial: true) { model = (input, calendar) }
    }

    private var title: LocalizedStringResource { description?.title ?? LocalizedStringResource("Activity Heatmap", bundle: .module) }

    private func heatmap(_ readings: ActivityReadings) -> some View {
        let selected = (selection ?? $pinned).chartPosition(reading: { [calendar = readings.model.calendar] date in calendar.startOfDay(for: date) }, storing: { $0 })
        return ActivityViewport(readings: readings, colors: colors, selected: selected, scroll: scroll ?? $scrollWeek).accessibilityChartDescriptor(speech(readings)).chartExport(
            title, table: table(readings)
        ) { ActivityMarks(readings: readings, colors: colors, weeks: 0...readings.model.weekCount - 1) }
    }

    private func table(_ readings: ActivityReadings) -> @Sendable () -> [[String]] {
        let titles = [LocalizedStringResource("Date", bundle: .module), LocalizedStringResource("Activity", bundle: .module)].map { title in title.resolved(in: locale) }
        return { [model = readings.model] in
            let style = Date.ISO8601FormatStyle(timeZone: model.calendar.timeZone).year().month().day()
            return [titles] + model.entries.map { date, day in [date.formatted(style), String(describing: day.count)] }
        }
    }

    private func speech(_ readings: ActivityReadings) -> ChartSpeech {
        let model = readings.model
        let count = LocalizedStringResource("Activity", bundle: .module).resolved(in: locale)
        let highest = model.entries.max { lhs, rhs in lhs.value.count < rhs.value.count }
        let summary = highest.map { date, day in LocalizedStringResource("Most on \(readings.label(of: date)): \(day.count.formatted(.number.locale(locale)))", bundle: .module) }
        return ChartSpeech(
            title: title.resolved(in: locale), valueTitle: count, valueRange: 0...Double(max(1, highest?.value.count ?? 1)), valueText: { [locale] value in value.formatted(.number.locale(locale)) },
            layoutDirection: layoutDirection,
            content: { [locale, description] in
                let start = model.dates.lowerBound
                let points = model.entries.map { date, day in AXDataPoint(x: date.timeIntervalSince(start), y: Double(day.count)) }
                let axis = ChartSpeech.numbers(LocalizedStringResource("Date", bundle: .module).resolved(in: locale), over: 0...model.lastDay.timeIntervalSince(start)) { offset in
                    readings.label(of: min(model.lastDay, max(start, model.calendar.startOfDay(for: start + offset))))
                }
                return (axis, [AXDataSeriesDescriptor(name: count, isContinuous: false, dataPoints: points)], (description?.summary ?? summary)?.resolved(in: locale))
            })
    }
}

struct ActivityCalendar: Equatable, Sendable {
    struct Input: Equatable, Sendable {
        let days: [ActivityDay]
        let range: ClosedRange<Date>
        let calendar: Calendar
    }

    let calendar: Calendar
    let dates: Range<Date>
    let lastDay: Date
    let weekCount: Int
    let entries: OrderedDictionary<Date, ActivityDay>

    private let active: [Int]
    fileprivate let firstWeek: DateInterval

    init?(_ input: Input) {
        let calendar = input.calendar
        let ends = [input.range.lowerBound, input.range.upperBound].filter(\.timeIntervalSinceReferenceDate.isFinite)
        let days = ends.compactMap { date in calendar.dateInterval(of: .day, for: date) }
        let weeks = ends.compactMap(calendar.week(containing:))
        switch (days.count, weeks.count) {
        case (2, 2) where days[0].start < days[1].end:
            let dates = days[0].start..<days[1].end
            let known = input.days.filter(\.date.timeIntervalSinceReferenceDate.isFinite).map { day in (calendar.startOfDay(for: day.date), day) }
            let held = known.filter { start, _ in dates.contains(start) }.sorted { lhs, rhs in lhs.0 < rhs.0 }
            self.calendar = calendar
            self.dates = dates
            lastDay = days[1].start
            firstWeek = weeks[0]
            weekCount = 1 + max(0, calendar.dateComponents([.weekOfYear], from: weeks[0].start, to: weeks[1].start + weeks[1].duration / 2).weekOfYear ?? 0)
            entries = OrderedDictionary(held) { _, latest in latest }
            active = entries.values.lazy.map(\.count).filter { count in count > 0 }.sorted()
        default: return nil
        }
    }

    func days(inWeek index: Int) -> [Date] {
        let middle = (0..<weekCount).contains(index) ? calendar.date(byAdding: .weekOfYear, value: index, to: firstWeek.start + firstWeek.duration / 2) : nil
        return middle.map { calendar.days(inWeekContaining: $0).filter(dates.contains) } ?? []
    }

    func week(of date: Date) -> Int? {
        let week = dates.contains(date) ? calendar.week(containing: date) : nil
        return week.flatMap { week in calendar.dateComponents([.weekOfYear], from: firstWeek.start, to: week.start + week.duration / 2).weekOfYear }
    }

    func date(week: Double, weekday: Int) -> Date? { week >= 0 && week < Double(weekCount) ? days(inWeek: Int(week)).first { date in calendar.component(.weekday, from: date) == weekday } : nil }

    func levels(steps: Int, thresholds: [Int]?) -> (Int) -> Int {
        let quantiles = active.isEmpty || thresholds != nil ? [] : (1..<max(1, steps - 1)).map { step in active[step * active.count / (steps - 1)] }
        let limits = thresholds?.sorted() ?? quantiles
        return { count in count > 0 ? min(steps - 1, 1 + limits.partitioningIndex { limit in limit > count }) : 0 }
    }
}

struct ActivityReadings: ChartReadings {
    let model: ActivityCalendar
    let locale: Locale
    var ratio = 1.0
    var window = -Double.infinity...Double.infinity

    var axes: Axis.Set { [.horizontal, .vertical] }
    var positions: [Date] { model.dates.lowerBound == model.lastDay ? [model.lastDay] : [model.dates.lowerBound, model.lastDay] }

    func span(of week: Int) -> ClosedRange<Double> { Double(week) + (1 - ratio) / 2...Double(week) + (1 + ratio) / 2 }

    func exposed(_ week: Int) -> ClosedRange<Double>? {
        let shown = span(of: week).clamped(to: window)
        return shown.lowerBound < shown.upperBound ? shown : nil
    }

    func position(at point: CGPoint, in proxy: ChartProxy) -> Date? {
        proxy.value(at: point, as: (Double, ChartBand).self).flatMap { week, weekday in
            let row = proxy.positionRange(forY: weekday).map { row in abs(2 * point.y - row.lowerBound - row.upperBound) <= CGFloat(ratio) * (row.upperBound - row.lowerBound) }
            return model.date(week: week, weekday: weekday.index).flatMap { date in row == true && exposed(Int(week))?.contains(week) == true ? date : nil }
        }
    }

    func coordinate(of position: Date, in proxy: ChartProxy) -> CGFloat? { model.week(of: position).flatMap(exposed).flatMap { shown in proxy.position(forX: shown.midpoint) } }

    func marks(of position: Date, in proxy: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)] {
        proxy.position(forY: ChartBand(model.calendar.component(.weekday, from: position))).map { row in [(row, AnyShapeStyle(.foreground))] } ?? []
    }

    func reading(of position: Date, in _: Locale) -> ChartReading? {
        model.dates.contains(position) ? ChartReading(heading: label(of: position), entries: [ChartReading.Entry(text: value(of: position))]) : nil
    }

    func neighbor(of position: Date, toward direction: MoveCommandDirection) -> Date? {
        func beside(_ weeks: Int) -> Date? { model.week(of: position).flatMap { week in model.date(week: Double(week + weeks), weekday: model.calendar.component(.weekday, from: position)) } }
        return switch direction {
        case .up: adjacent(to: position, direction: .decrement)
        case .down: adjacent(to: position, direction: .increment)
        case .left: beside(-1)
        case .right: beside(1)
        @unknown default: nil
        }
    }

    func adjacent(to position: Date, direction: AccessibilityAdjustmentDirection) -> Date? {
        let day = direction == .increment ? model.calendar.day(after: position) : model.calendar.day(before: position)
        return day.flatMap { model.dates.contains($0) ? $0 : nil }
    }

    func label(of date: Date) -> String {
        model.entries[date]?.label?.resolved(in: locale) ?? date.formatted(Date.FormatStyle(locale: locale, calendar: model.calendar, timeZone: model.calendar.timeZone).month().day().year())
    }

    func value(of date: Date) -> String { model.entries[date]?.count.formatted(.number.locale(locale)) ?? LocalizedStringResource("No Activity", bundle: .module).resolved(in: locale) }
}

private struct ActivityViewport: View {
    @Environment(\.chartStyle.heatmap) private var heatmap
    @Environment(\.theme) private var theme

    @State private var capacity: Int?

    let readings: ActivityReadings
    let colors: [SwiftUI.Color]
    let selected: Binding<Date?>

    @Binding var scroll: Double

    var body: some View {
        let weekWidth = max(theme.spacing.sm, heatmap.cellSize * CGFloat(theme.typography.scale?.rawValue ?? 1))
        let window = left...left + Double(visibleCount)
        let readings = ActivityReadings(model: readings.model, locale: readings.locale, ratio: readings.ratio, window: window)
        let day = selected.wrappedValue.flatMap { readings.model.dates.contains($0) ? $0 : nil }
        let shown = max(0, Int(left) - 1)...min(weekCount - 1, Int(window.upperBound.rounded(.up)))
        ActivityMarks(readings: readings, colors: colors, weeks: shown).chartScrollableAxes(weekCount > visibleCount ? .horizontal : []).chartXVisibleDomain(length: Double(visibleCount))
            .chartScrollPosition(x: Binding(get: { left }, set: { week in scroll = week })).chartInspection(
                readings, selection: selected,
                drawing: { _, frames in
                    let measured = frames.flatMap { frames in Int(exactly: (frames.container.width / weekWidth).rounded(.down)) }
                    SwiftUI.Color.clear.onChange(of: measured, initial: true) { capacity = measured.map { max(1, $0) } }
                }
            ).accessibilityScrollStatus(status(of: readings), isEnabled: weekCount > visibleCount).onChange(of: [day, readings.model.firstWeek.start]) { reveal(day) }.onChange(
                of: capacity, initial: true
            ) { reveal(day) }
    }

    private var weekCount: Int { readings.model.weekCount }
    private var visibleCount: Int { min(capacity ?? 1, weekCount) }
    private var left: Double { min(max(0, scroll.isFinite ? scroll : 0), Double(weekCount - visibleCount)) }

    private func status(of readings: ActivityReadings) -> Text {
        let weeks = Int(left)...min(weekCount - 1, Int(left) + visibleCount)
        let days = [weeks.first { readings.exposed($0) != nil }, weeks.last { readings.exposed($0) != nil }].compactMap(\.self).flatMap(readings.model.days(inWeek:)).map(readings.label(of:))
        return Text(LocalizedStringResource("\(days.first ?? "")–\(days.last ?? "")", bundle: .module))
    }

    private func reveal(_ date: Date?) {
        let week = date.flatMap(readings.model.week(of:)).map(Double.init)
        switch week {
        case let week? where capacity != nil && (week < left || week + 1 > left + Double(visibleCount)): scroll = min(max(left, week + 1 - Double(visibleCount)), week)
        default: ()
        }
    }
}

struct ActivityMarks: View {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.theme) private var theme

    let readings: ActivityReadings
    let colors: [SwiftUI.Color]
    let weeks: ClosedRange<Int>

    var body: some View {
        let ramp = ramp
        let week = Text("Week", bundle: .module)
        let weekday = Text("Weekday", bundle: .module)
        axes(
            Chart {
                RectanglePlot(cells(ramp: ramp), xStart: .value(week, \.start), xEnd: .value(week, \.end), y: .value(weekday, \.weekday), height: .ratio(CGFloat(readings.ratio))).foregroundStyle(
                    \.color
                ).accessibilityLabel(\.label).accessibilityValue(\.value).accessibilityHidden(\.isHidden)
            }.chartXScale(domain: 0...Double(model.weekCount), range: .plotDimension(padding: 0), type: .linear).chartYScale(domain: Array(weekdays.reversed()))
        ).chartLegend(position: chartStyle.legendPosition, alignment: chartStyle.alignment(default: .trailing)) { chartStyle.legend == .hidden ? nil : legend(ramp) }.background(
            chartStyle.background ?? theme.colors.canvas)
    }

    private var model: ActivityCalendar { readings.model }
    private var weekdays: [ChartBand] { model.calendar.weekdays.map(ChartBand.init) }

    private var ramp: [SwiftUI.Color] { colors.isEmpty ? chartStyle.heatmap.usableStops.map { stop in palette[.surface].mixed(with: palette[.accent], ratio: stop, in: .oklab).swiftUIColor } : colors }

    private var months: OrderedDictionary<Double, Date> {
        let starts = (weeks.lowerBound - 1...weeks.upperBound).map { week in (week: week, day: model.days(inWeek: week).first) }
        let changes = starts.adjacentPairs().compactMap { previous, current -> (Double, Date)? in
            current.day.flatMap { day in
                let continues = previous.day.map { earlier in model.calendar.isDate(earlier, equalTo: day, toGranularity: .month) } == true
                return continues ? nil : (Double(current.week) + 0.5, day)
            }
        }
        return OrderedDictionary(uniqueKeysWithValues: changes)
    }

    private func cells(ramp: [SwiftUI.Color]) -> [ActivityCell] {
        let level = model.levels(steps: ramp.count, thresholds: chartStyle.heatmap.thresholds)
        return weeks.flatMap { week in
            model.days(inWeek: week).map { date in
                ActivityCell(week: week, weekday: ChartBand(model.calendar.component(.weekday, from: date)), color: ramp[level(model.entries[date]?.count ?? 0)], date: date, readings: readings)
            }
        }
    }

    private func axes(_ chart: some View) -> some View {
        let months = months
        let symbols = model.calendar.shortStandaloneWeekdaySymbols
        let style = Date.FormatStyle(locale: readings.locale, calendar: model.calendar, timeZone: model.calendar.timeZone).month(.abbreviated)
        return chart.chartXAxis {
            AxisMarks(values: chartStyle.xAxis == .hidden ? [] : months.keys.elements) { tick in
                switch tick.as(Double.self).flatMap({ week in months[week] }) {
                case let date?: AxisValueLabel { Text(date, format: style).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                case nil: AxisMarkBuilder.buildBlock()
                }
            }
        }.chartYAxis {
            AxisMarks(position: chartStyle.heatmap.weekdayEdge == .leading ? .leading : .trailing, values: chartStyle.yAxis == .hidden ? [] : weekdays) { tick in
                switch tick.as(ChartBand.self)?.index {
                case let weekday? where symbols.indices.contains(weekday - 1):
                    AxisValueLabel { Text(verbatim: symbols[weekday - 1]).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                default: AxisMarkBuilder.buildBlock()
                }
            }
        }
    }

    private func legend(_ ramp: [SwiftUI.Color]) -> some View {
        let heatmap = chartStyle.heatmap
        let side = max(theme.spacing.sm, heatmap.cellSize * CGFloat(theme.typography.scale?.rawValue ?? 1) * heatmap.legendSwatchScale)
        let shape = RoundedRectangle(cornerRadius: min(theme.radii.control, side * heatmap.legendSwatchCornerRatio), style: .continuous)
        return HStack(spacing: theme.spacing.xxs) {
            Text(chartStyle.labels.lowerIntensity ?? LocalizedStringResource("Less", bundle: .module))
            ForEach(ramp.enumerated(), id: \.offset) { _, style in shape.fill(style).frame(width: side, height: side) }
            Text(chartStyle.labels.upperIntensity ?? LocalizedStringResource("More", bundle: .module))
        }.font(theme.typography.caption2).accessibilityHidden(true)
    }
}

private struct ActivityCell {
    let week: Int
    let weekday: ChartBand
    let color: SwiftUI.Color
    let date: Date
    let readings: ActivityReadings

    var start: Double { readings.span(of: week).lowerBound }
    var end: Double { readings.span(of: week).upperBound }
    var isHidden: Bool { readings.exposed(week) == nil }
    var label: String { readings.label(of: date) }
    var value: String { readings.value(of: date) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Calendar {
    fileprivate func week(containing date: Date) -> DateInterval? {
        let days = days(inWeekContaining: date)
        return days.first.flatMap { start in days.last.flatMap(day(after:)).map { DateInterval(start: start, end: $0) } }
    }
}
