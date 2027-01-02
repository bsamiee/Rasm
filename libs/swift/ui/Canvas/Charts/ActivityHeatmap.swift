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
        let calendar = model?.input == input ? model?.calendar : ActivityCalendar(input)
        Group {
            switch calendar {
            case let calendar?: heatmap(ActivityReadings(model: calendar, locale: calendar.calendar.locale ?? locale, ratio: chartStyle.heatmap.fillRatio))
            case nil: chartStyle.empty(symbol: "calendar")
            }
        }.onChange(of: input, initial: true) { model = (input, calendar) }
    }

    private var title: LocalizedStringResource { description?.title ?? LocalizedStringResource("Activity Heatmap", bundle: .module) }

    private func heatmap(_ readings: ActivityReadings) -> some View {
        let selected = (selection ?? $pinned).chartPosition(reading: { [model = readings.model] date in model.dates.contains(date) ? model.calendar.startOfDay(for: date) : nil }, storing: { $0 })
        let weeks = 0...(readings.model.weekCount - 1)
        return ActivityMarks(readings: readings, colors: colors, weeks: weeks, selected: selected, scroll: scroll ?? $scrollWeek).accessibilityChartDescriptor(speech(readings)).chartExport(
            title, table: table(readings)
        ) { ActivityMarks(readings: readings, colors: colors, weeks: weeks) }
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
        return ChartSpeech(
            title: title.resolved(in: locale), valueTitle: count, valueRange: Double(model.counts.lowerBound)...Double(model.counts.upperBound),
            valueText: { [locale = readings.locale] value in value.formatted(.number.locale(locale)) }, layoutDirection: layoutDirection,
            content: { [locale, description] in
                let start = model.dates.lowerBound
                let summary = description?.summary ?? model.peak.map { date in LocalizedStringResource("Most on \(readings.heading(of: date)): \(readings.value(of: date))", bundle: .module) }
                let points = model.entries.map { date, day in
                    let name = day.label == nil ? nil : readings.heading(of: date)
                    let label = Double(exactly: day.count) == nil ? ChartReading.Entry(name: name, text: readings.value(of: date)).line(in: readings.locale) : name
                    return AXDataPoint(x: date.timeIntervalSince(start), y: Double(day.count), label: label)
                }
                let axis = ChartSpeech.numbers(LocalizedStringResource("Date", bundle: .module).resolved(in: locale), over: 0...model.lastDay.timeIntervalSince(start)) { offset in
                    min(model.lastDay, max(start, model.calendar.startOfDay(for: start + offset))).formatted(readings.dateStyle)
                }
                return (axis, [AXDataSeriesDescriptor(name: count, isContinuous: false, dataPoints: points)], summary?.resolved(in: locale))
            })
    }
}

struct ActivityCalendar: Sendable {
    struct Input: Equatable, Sendable {
        let days: [ActivityDay]
        let range: ClosedRange<Date>
        let calendar: Calendar
    }

    let calendar: Calendar
    let dates: Range<Date>
    let lastDay: Date
    let weekCount: Int
    let weekdays: [ChartBand]
    let entries: OrderedDictionary<Date, ActivityDay>
    let counts: ClosedRange<Int>
    let peak: Date?

    private let active: [Int]
    private let firstWeek: [Date]

    init?(_ input: Input) {
        let calendar = input.calendar
        func day(_ date: Date) -> DateInterval? { date.timeIntervalSinceReferenceDate.isFinite ? calendar.dateInterval(of: .day, for: date) : nil }
        switch (day(input.range.lowerBound), day(input.range.upperBound)) {
        case (let first?, let last?) where first.start < last.end:
            let dates = first.start..<last.end
            let held = input.days.lazy.filter { dates.contains($0.date) }.map { day in (calendar.startOfDay(for: day.date), day) }
            self.calendar = calendar
            self.dates = dates
            lastDay = last.start
            weekdays = calendar.weekdays.map(ChartBand.init)
            firstWeek = calendar.days(inWeekContaining: first.start)
            weekCount = 1 + (calendar.week(of: last.start, relativeTo: firstWeek) ?? 0)
            entries = OrderedDictionary(held.sorted { lhs, rhs in lhs.0 < rhs.0 }) { _, latest in latest }
            let extremes = entries.elements.reversed().minAndMax { lhs, rhs in lhs.value.count < rhs.value.count }
            let low = min(0, extremes?.min.value.count ?? 0)
            let high = max(0, extremes?.max.value.count ?? 0)
            counts = low == high ? 0...1 : low...high
            peak = extremes?.max.key
            active = entries.values.lazy.map(\.count).filter { count in count > low }.sorted()
        default: return nil
        }
    }

    func days(inWeek index: Int) -> [Date] {
        let days: [Date] =
            switch index {
            case 0: firstWeek
            case 1..<weekCount: calendar.date(byAdding: .weekOfYear, value: index, to: firstWeek[firstWeek.count / 2]).map(calendar.days(inWeekContaining:)) ?? []
            default: []
            }
        return days.filter(dates.contains)
    }

    func week(of date: Date) -> Int? {
        switch date {
        case dates.lowerBound: 0
        case lastDay: weekCount - 1
        case dates: calendar.week(of: date, relativeTo: firstWeek)
        default: nil
        }
    }

    func date(week: Double, weekday: Int) -> Date? { week >= 0 && week < Double(weekCount) ? days(inWeek: Int(week)).first { date in calendar.component(.weekday, from: date) == weekday } : nil }

    func levels(steps: Int, thresholds: [Int]?) -> (Int) -> Int {
        let highest = max(1, steps) - 1
        let limits = thresholds?.sorted() ?? (active.isEmpty ? [] : (1..<max(1, highest)).map { step in active[step * active.count / highest] })
        return { [floor = counts.lowerBound] count in count > floor ? min(highest, 1 + limits.partitioningIndex { $0 > count }) : 0 }
    }
}

struct ActivityWeeks: Equatable, Sendable {
    let range: Range<Int>
    let days: [Int: [(weekday: ChartBand, date: Date)]]
    let months: OrderedDictionary<Double, Date>
    private let calendar: Calendar
    private let dates: Range<Date>

    init(_ weeks: ClosedRange<Int>, in model: ActivityCalendar, reusing previous: Self?) {
        let range = Range(weeks)
        let prior = previous.flatMap { held in held.calendar == model.calendar && held.dates == model.dates ? held : nil }
        switch prior {
        case let held? where held.range == range: self = held
        default:
            self.range = range
            calendar = model.calendar
            dates = model.dates
            let indices = max(0, range.lowerBound - 1)..<range.upperBound
            let columns = Dictionary(
                uniqueKeysWithValues: indices.lazy.map { week in
                    let column = prior?.days[week] ?? model.days(inWeek: week).map { date in (weekday: ChartBand(model.calendar.component(.weekday, from: date)), date: date) }
                    return (week, column)
                })
            days = columns
            months = OrderedDictionary(
                uniqueKeysWithValues: range.compactMap { week -> (Double, Date)? in
                    columns[week]?.first.flatMap { first in
                        let continues = columns[week - 1]?.first.map { earlier in model.calendar.isDate(earlier.date, equalTo: first.date, toGranularity: .month) } == true
                        return continues ? nil : (Double(week) + 0.5, first.date)
                    }
                })
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.range == rhs.range && lhs.calendar == rhs.calendar && lhs.dates == rhs.dates }

    func week(of date: Date) -> Int? {
        let index = range.partitioningIndex { week in days[week]?.last.map { date <= $0.date } == true }
        return days[index]?.first.flatMap { $0.date <= date ? index : nil }
    }
}

final class ActivityReadings: ChartReadings, Sendable {
    let model: ActivityCalendar
    let dateStyle: Date.FormatStyle
    let ratio: Double
    private let window: ClosedRange<Double>
    private let weeks: ActivityWeeks?

    init(model: ActivityCalendar, locale: Locale, ratio: Double = 1, window: ClosedRange<Double> = -Double.infinity...Double.infinity, weeks: ActivityWeeks? = nil) {
        (self.model, self.ratio, self.window, self.weeks) = (model, ratio, window, weeks)
        dateStyle = Date.FormatStyle(locale: locale, calendar: model.calendar, timeZone: model.calendar.timeZone).weekday(.wide).month().day().year()
    }

    var axes: Axis.Set { [.horizontal, .vertical] }
    var positions: [Date] { model.dates.lowerBound == model.lastDay ? [model.lastDay] : [model.dates.lowerBound, model.lastDay] }

    func span(of week: Int) -> ClosedRange<Double> { Double(week) + (1 - ratio) / 2...Double(week) + (1 + ratio) / 2 }

    func exposed(_ week: Int) -> ClosedRange<Double>? {
        let shown = span(of: week).clamped(to: window)
        return shown.lowerBound < shown.upperBound ? shown : nil
    }

    func position(at point: CGPoint, in proxy: ChartProxy) -> Date? {
        proxy.value(at: point, as: (Double, ChartBand).self).flatMap { week, weekday in
            switch (Int(exactly: week.rounded(.down)), proxy.positionRange(forY: weekday)) {
            case (let index?, let row?) where exposed(index)?.contains(week) == true && abs(2 * point.y - row.lowerBound - row.upperBound) <= CGFloat(ratio) * (row.upperBound - row.lowerBound):
                date(in: index, weekday: weekday)
            default: nil
            }
        }
    }

    fileprivate func week(of date: Date) -> Int? { weeks?.week(of: date) ?? model.week(of: date) }

    func coordinate(of position: Date, in proxy: ChartProxy) -> CGFloat? { week(of: position).flatMap(exposed).flatMap { shown in proxy.position(forX: shown.midpoint) } }

    func marks(of position: Date, in proxy: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)] {
        proxy.position(forY: ChartBand(model.calendar.component(.weekday, from: position))).map { row in [(row, AnyShapeStyle(.foreground))] } ?? []
    }

    func reading(of position: Date, in _: Locale) -> ChartReading? {
        model.dates.contains(position) ? ChartReading(heading: heading(of: position), entries: [ChartReading.Entry(text: value(of: position))]) : nil
    }

    func neighbor(of position: Date, toward direction: MoveCommandDirection) -> Date? {
        func beside(_ offset: Int) -> Date? { week(of: position).flatMap { week in date(in: week + offset, weekday: ChartBand(model.calendar.component(.weekday, from: position))) } }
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

    var locale: Locale { dateStyle.locale }

    func label(of date: Date) -> String { model.entries[date]?.label?.resolved(in: locale) ?? date.formatted(dateStyle) }

    func heading(of date: Date) -> String {
        let day = date.formatted(dateStyle)
        return model.entries[date]?.label == nil ? day : ChartReading.Entry(name: day, text: label(of: date)).line(in: locale)
    }

    func value(of date: Date) -> String { model.entries[date]?.count.formatted(.number.locale(locale)) ?? LocalizedStringResource("No Activity", bundle: .module).resolved(in: locale) }

    private func date(in week: Int, weekday: ChartBand) -> Date? {
        switch weeks?.days[week] {
        case let days?: days.first { $0.weekday == weekday }?.date
        case nil: model.date(week: Double(week), weekday: weekday.index)
        }
    }
}

struct ActivityMarks: View {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.theme) private var theme

    @State private var capacity: Int?
    @State private var cached: ActivityWeeks?

    let readings: ActivityReadings
    let colors: [SwiftUI.Color]
    let weeks: ClosedRange<Int>
    var selected: Binding<Date?>?
    var scroll: Binding<Double>?

    var body: some View {
        let count = scroll == nil ? weeks.count : min(capacity ?? 1, weeks.count)
        let limits = Double(weeks.lowerBound)...Double(weeks.upperBound + 1 - count)
        let offset = scroll?.wrappedValue ?? limits.lowerBound
        let left = offset.isFinite ? offset[within: limits] : limits.lowerBound
        let window = left...left + Double(count)
        let shown = (Int(left) - 1...Int(window.upperBound.rounded(.up))).clamped(to: weeks)
        let grid = ActivityWeeks(shown, in: model, reusing: cached)
        let projected = scroll == nil ? readings : ActivityReadings(model: model, locale: readings.locale, ratio: readings.ratio, window: window, weeks: grid)
        let chart = chart(in: grid, readings: projected)
        switch scroll {
        case let scroll?:
            let weekWidth = max(theme.spacing.sm, chartStyle.heatmap.cellSize * CGFloat(theme.typography.scale?.rawValue ?? 1))
            let day = selected?.wrappedValue
            let target = day.flatMap(projected.week(of:))
            let visible = target.flatMap { week in capacity.map { size in Double(week + 1 - size)...Double(week) } }?.clamped(to: limits) ?? limits
            let reveal: () -> Void = { scroll.commit(left[within: visible]) }
            let position = Binding(get: { left }, set: { next, transaction in scroll.transaction(transaction).wrappedValue = next.isFinite ? next[within: limits] : left })
            chart.chartScrollableAxes(count < weeks.count ? .horizontal : []).chartXVisibleDomain(length: Double(count)).chartScrollPosition(x: position).chartInspection(
                projected, selection: selected,
                drawing: { _, frames in
                    let measured = frames.flatMap { frames in Int(exactly: (frames.container.width / weekWidth).rounded(.down)) }
                    SwiftUI.Color.clear.onChange(of: measured, initial: true) { capacity = measured.map { max(1, $0) } }
                }
            ).accessibilityScrollStatus(status(of: grid, in: projected), isEnabled: count < weeks.count).onChange(of: grid, initial: true) { cached = grid }.onChange(
                of: visible, initial: true, reveal
            ).onChange(of: day, reveal)
        case nil: chart
        }
    }

    private var model: ActivityCalendar { readings.model }

    private func status(of weeks: ActivityWeeks, in readings: ActivityReadings) -> Text {
        let first = weeks.range.first { readings.exposed($0) != nil }.flatMap { weeks.days[$0]?.first?.date }
        let last = weeks.range.last { readings.exposed($0) != nil }.flatMap { weeks.days[$0]?.last?.date }
        return switch (first, last) {
        case (let start?, let end?) where start < end: Text(LocalizedStringResource("\(start.formatted(readings.dateStyle))–\(end.formatted(readings.dateStyle))", bundle: .module))
        case (let start?, _): Text(verbatim: start.formatted(readings.dateStyle))
        default: Text(verbatim: "")
        }
    }

    private func chart(in grid: ActivityWeeks, readings: ActivityReadings) -> some View {
        let ramp = ramp
        let week = Text("Week", bundle: .module)
        let weekday = Text("Weekday", bundle: .module)
        let level = model.levels(steps: ramp.count, thresholds: chartStyle.heatmap.thresholds)
        let cells = grid.range.flatMap { week in
            let span = readings.span(of: week)
            let hidden = readings.exposed(week) == nil
            return grid.days[week, default: []].map { weekday, date in
                let color = model.entries[date].map { day in ramp[level(day.count)] } ?? .clear
                return ActivityCell(span: span, weekday: weekday, color: color, isHidden: hidden, date: date, readings: self.readings)
            }
        }
        return axes(
            Chart {
                RectanglePlot(cells, xStart: .value(week, \.span.lowerBound), xEnd: .value(week, \.span.upperBound), y: .value(weekday, \.weekday), height: .ratio(CGFloat(readings.ratio)))
                    .foregroundStyle(\.color).accessibilityLabel(\.label).accessibilityValue(\.value).accessibilityHidden(\.isHidden)
            }.chartXScale(domain: 0...Double(model.weekCount), range: .plotDimension(padding: 0), type: .linear).chartYScale(domain: Array(model.weekdays.reversed())), grid: grid
        ).chartLegend(position: chartStyle.legendPosition, alignment: chartStyle.alignment(default: .trailing)) { chartStyle.legend == .hidden ? nil : legend(ramp) }.background(
            chartStyle.background ?? theme.colors.canvas)
    }

    private var ramp: [SwiftUI.Color] { colors.isEmpty ? chartStyle.heatmap.usableStops.map { stop in palette[.surface].mixed(with: palette[.accent], ratio: stop, in: .oklab).swiftUIColor } : colors }

    private func axes(_ chart: some View, grid: ActivityWeeks) -> some View {
        var calendar = model.calendar
        calendar.locale = readings.locale
        let symbols = calendar.shortStandaloneWeekdaySymbols
        let style = Date.FormatStyle(locale: readings.locale, calendar: model.calendar, timeZone: model.calendar.timeZone).month(.abbreviated)
        return chart.chartXAxis {
            AxisMarks(values: chartStyle.xAxis == .hidden ? [] : grid.months.keys.elements) { tick in
                switch tick.as(Double.self).flatMap({ week in grid.months[week] }) {
                case let date?: AxisValueLabel { Text(verbatim: date.formatted(style)).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                case nil: AxisMarkBuilder.buildBlock()
                }
            }
        }.chartYAxis {
            AxisMarks(position: chartStyle.heatmap.weekdayEdge == .leading ? .leading : .trailing, values: chartStyle.yAxis == .hidden ? [] : model.weekdays) { tick in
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
    let span: ClosedRange<Double>
    let weekday: ChartBand
    let color: SwiftUI.Color
    let isHidden: Bool
    let date: Date
    let readings: ActivityReadings

    var label: String { readings.heading(of: date) }
    var value: String { readings.value(of: date) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Calendar {
    fileprivate func week(of date: Date, relativeTo first: [Date]) -> Int? {
        let ordinal = ordinality(of: .weekday, in: .weekOfYear, for: date)
        let middle = ordinal.flatMap { self.date(byAdding: .day, value: first.count / 2 + 1 - $0, to: date) }
        return middle.flatMap { dateComponents([.weekOfYear], from: first[0], to: $0).weekOfYear }
    }
}
