internal import Algorithms
internal import Charts
internal import Color
internal import ColorStyles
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

struct ActivityCalendar: Equatable, Sendable {
    struct Input: Equatable, Sendable {
        let days: [ActivityDay]
        let range: ClosedRange<Date>
        let calendar: Calendar
    }

    let calendar: Calendar
    let dates: Range<Date>
    let weekCount: Int
    let entries: OrderedDictionary<Date, ActivityDay>
    private let firstWeek: DateInterval

    init?(_ input: Input) {
        let calendar = input.calendar
        let ends = [input.range.lowerBound, input.range.upperBound].filter(\.timeIntervalSinceReferenceDate.isFinite)
        let days = ends.compactMap { date in calendar.dateInterval(of: .day, for: date) }
        let weeks = ends.compactMap { date in calendar.dateInterval(of: .weekOfYear, for: date) }
        switch (days.count, weeks.count) {
        case (2, 2) where days[0].start < days[1].end:
            let dates = days[0].start..<days[1].end
            let known = input.days.filter(\.date.timeIntervalSinceReferenceDate.isFinite).map { day in (calendar.startOfDay(for: day.date), day) }
            let held = known.filter { start, _ in dates.contains(start) }.sorted { lhs, rhs in lhs.0 < rhs.0 }
            self.calendar = calendar
            self.dates = dates
            firstWeek = weeks[0]
            weekCount = 1 + max(0, calendar.dateComponents([.weekOfYear], from: weeks[0].start, to: weeks[1].start + weeks[1].duration / 2).weekOfYear ?? 0)
            entries = OrderedDictionary(held) { _, latest in latest }
        default: return nil
        }
    }

    var weekdays: [Int] {
        let count = calendar.shortStandaloneWeekdaySymbols.count
        return (0..<count).map { index in (index + calendar.firstWeekday - 1) % count + 1 }
    }

    func days(inWeek index: Int) -> [Date] {
        let middle = (0..<weekCount).contains(index) ? calendar.date(byAdding: .weekOfYear, value: index, to: firstWeek.start + firstWeek.duration / 2) : nil
        let week = middle.flatMap { middle in calendar.dateInterval(of: .weekOfYear, for: middle) }.map { week in (week.start..<week.end).clamped(to: dates) }
        return week.map { week in week.isEmpty ? [] : [week.lowerBound] + calendar.dates(byAdding: .day, startingAt: week.lowerBound, in: week) } ?? []
    }

    func week(of date: Date) -> Int? {
        let week = dates.contains(date) ? calendar.dateInterval(of: .weekOfYear, for: date) : nil
        return week.flatMap { week in calendar.dateComponents([.weekOfYear], from: firstWeek.start, to: week.start + week.duration / 2).weekOfYear }
    }

    func date(week: Double, weekday: Int) -> Date? { week >= 0 && week < Double(weekCount) ? days(inWeek: Int(week)).first { date in calendar.component(.weekday, from: date) == weekday } : nil }

    func moved(_ date: Date, byDays days: Int) -> Date? { calendar.date(byAdding: .day, value: days, to: date).flatMap { date in dates.contains(date) ? calendar.startOfDay(for: date) : nil } }

    func levels(steps: Int, thresholds: [Int]?) -> (Int) -> Int {
        let active = entries.values.lazy.map(\.count).filter { count in count > 0 }.sorted()
        let quantiles = active.isEmpty ? [] : (1..<max(1, steps - 1)).map { step in active[step * active.count / (steps - 1)] }
        let limits = thresholds?.sorted() ?? quantiles
        return { count in count > 0 ? min(steps - 1, 1 + limits.partitioningIndex { limit in limit > count }) : 0 }
    }
}

private struct ActivityCell {
    let week: Int
    let ratio: Double
    let weekday: Int
    let color: SwiftUI.Color
    let date: Date
    let readings: ActivityReadings

    var start: Double { Double(week) + (1 - ratio) / 2 }
    var end: Double { Double(week) + (1 + ratio) / 2 }
    var label: String { readings.label(of: date) }
    var value: String { readings.value(of: date) }
}

private struct ActivityReadings: ChartReadings {
    let model: ActivityCalendar
    let locale: Locale

    var axes: Axis.Set { [.horizontal, .vertical] }
    var positions: [Date] { [model.dates.lowerBound, model.calendar.startOfDay(for: model.dates.upperBound - 1)] }

    func position(at point: CGPoint, in proxy: ChartProxy) -> Date? { proxy.value(at: point, as: (Double, Int).self).flatMap { week, weekday in model.date(week: week, weekday: weekday) } }

    func coordinate(of position: Date, in proxy: ChartProxy) -> CGFloat? { model.week(of: position).flatMap { week in proxy.position(forX: Double(week) + 0.5) } }

    func reading(of position: Date, in _: Locale) -> ChartReading? {
        model.dates.contains(position) ? ChartReading(heading: label(of: position), entries: [ChartReading.Entry(text: value(of: position))]) : nil
    }

    func neighbor(of position: Date, toward direction: MoveCommandDirection) -> Date? {
        switch direction {
        case .up: model.moved(position, byDays: -1)
        case .down: model.moved(position, byDays: 1)
        case .left: model.moved(position, byDays: -7)
        case .right: model.moved(position, byDays: 7)
        @unknown default: nil
        }
    }

    func label(of date: Date) -> String {
        model.entries[date]?.label?.resolved(in: locale) ?? date.formatted(Date.FormatStyle(locale: locale, calendar: model.calendar, timeZone: model.calendar.timeZone).month().day().year())
    }

    func value(of date: Date) -> String { model.entries[date]?.count.formatted(.number.locale(locale)) ?? LocalizedStringResource("No Activity", bundle: .module).resolved(in: locale) }
}

public struct ActivityHeatmap: View {
    @Environment(\.chartDescription) private var description
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale
    @Environment(\.zonedCalendar) private var environmentCalendar
    @State private var model: (input: ActivityCalendar.Input, calendar: ActivityCalendar?)?
    @State private var pinned: Date?
    @State private var scrollWeek = 0.0

    private let days: [ActivityDay]
    private let range: ClosedRange<Date>
    private let calendar: Calendar?
    private let colors: [SwiftUI.Color]
    private let selection: Binding<Date?>?
    private let scroll: Binding<Double>?

    public init(_ days: [ActivityDay], range: ClosedRange<Date>, calendar: Calendar? = nil, colors: [SwiftUI.Color] = [], selection: Binding<Date?>? = nil, scroll: Binding<Double>? = nil) {
        self.days = days
        self.range = range
        self.calendar = calendar
        self.colors = colors
        self.selection = selection
        self.scroll = scroll
    }

    private var title: LocalizedStringResource { description?.title ?? LocalizedStringResource("Activity Heatmap", bundle: .module) }

    public var body: some View {
        let input = ActivityCalendar.Input(days: days, range: range, calendar: self.calendar ?? environmentCalendar)
        let calendar = model.flatMap { model -> ActivityCalendar?? in model.input == input ? .some(model.calendar) : nil } ?? ActivityCalendar(input)
        Group {
            switch calendar {
            case let calendar?: heatmap(ActivityReadings(model: calendar, locale: calendar.calendar.locale ?? locale))
            case nil: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "calendar")
            }
        }.onChange(of: input, initial: true) { model = (input, calendar) }
    }

    private func heatmap(_ readings: ActivityReadings) -> some View {
        let stored = selection ?? $pinned
        let selected = Binding(get: { stored.wrappedValue.map(readings.model.calendar.startOfDay(for:)) }, set: { date in stored.wrappedValue = date })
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
            title: title.resolved(in: locale), summary: (description?.summary ?? summary)?.resolved(in: locale),
            axisTitles: (LocalizedStringResource("Date", bundle: .module).resolved(in: locale), count), valueRange: 0...Double(max(1, highest?.value.count ?? 1)),
            valueText: { [locale] value in value.formatted(.number.locale(locale)) }, layoutDirection: layoutDirection,
            content: {
                let start = model.dates.lowerBound
                let points = model.entries.map { date, day -> (x: ChartSpeech.Place, y: Double?) in (.number(date.timeIntervalSince(start)), Double(day.count)) }
                let axis: ChartSpeech.Axis = .numeric(range: 0...model.dates.upperBound.timeIntervalSince(start)) { offset in readings.label(of: model.calendar.startOfDay(for: start + offset)) }
                return (axis, [ChartSpeech.Series(name: count, isContinuous: false, points: points)])
            })
    }
}

private struct ActivityViewport: View {
    @Environment(\.chartStyle.heatmap.cellSize) private var cellSize
    @Environment(\.theme) private var theme
    @State private var capacity = 1

    let readings: ActivityReadings
    let colors: [SwiftUI.Color]
    let selected: Binding<Date?>
    @Binding var scroll: Double

    private var weekCount: Int { readings.model.weekCount }
    private var visibleCount: Int { min(capacity, weekCount) }
    private var left: Double { min(max(0, scroll.isFinite ? scroll : 0), Double(weekCount - visibleCount)) }

    var body: some View {
        let first = Int(left)
        let weekWidth = max(theme.spacing.sm, cellSize * CGFloat(theme.typography.scale?.rawValue ?? 1))
        ActivityMarks(readings: readings, colors: colors, weeks: max(0, first - 1)...min(weekCount - 1, first + visibleCount)).chartScrollableAxes(weekCount > visibleCount ? .horizontal : [])
            .chartXVisibleDomain(length: Double(visibleCount)).chartScrollPosition(x: Binding(get: { left }, set: { week in scroll = week })).chartOverlay { proxy in
                GeometryReader { geometry in
                    let width = ChartPlotFrames(proxy, in: geometry)?.container.width ?? 0
                    Color.clear.onChange(of: width, initial: true) { capacity = max(1, Int(exactly: (width / weekWidth).rounded(.down)) ?? 1) }
                }.allowsHitTesting(false).accessibilityHidden(true)
            }.chartInspection(readings, selection: selected).onChange(of: selected.wrappedValue) { _, date in reveal(date) }
    }

    private func reveal(_ date: Date?) {
        switch date.flatMap(readings.model.week(of:)).map(Double.init) {
        case let week? where !(left..<left + Double(visibleCount)).contains(week): scroll = min(week, Double(weekCount - visibleCount))
        case .some, nil: ()
        }
    }
}

private struct ActivityMarks: View {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.theme) private var theme

    let readings: ActivityReadings
    let colors: [SwiftUI.Color]
    let weeks: ClosedRange<Int>

    private var model: ActivityCalendar { readings.model }

    private var ramp: [SwiftUI.Color] {
        let palette = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let mixed = chartStyle.heatmap.usableStops.map { stop in palette[.surface].mixed(with: palette[.accent], ratio: stop, in: .oklab).swiftUIColor }
        return colors.isEmpty ? mixed : colors
    }

    var body: some View {
        let ramp = ramp
        let week = Text("Week", bundle: .module)
        let weekday = Text("Weekday", bundle: .module)
        axes(
            Chart {
                RectanglePlot(cells(ramp: ramp), xStart: .value(week, \.start), xEnd: .value(week, \.end), y: .value(weekday, \.weekday), height: .ratio(CGFloat(chartStyle.heatmap.fillRatio)))
                    .foregroundStyle(\.color).accessibilityLabel(\.label).accessibilityValue(\.value)
            }.chartXScale(domain: 0...Double(model.weekCount), range: .plotDimension(padding: 0), type: .linear).chartYScale(domain: Array(model.weekdays.reversed()), type: .category)
        ).chartLegend(position: .bottom, alignment: .trailing) { chartStyle.legend == .hidden ? nil : legend(ramp) }.background(theme.colors.canvas)
    }

    private func cells(ramp: [SwiftUI.Color]) -> [ActivityCell] {
        let level = model.levels(steps: ramp.count, thresholds: chartStyle.heatmap.thresholds)
        return weeks.flatMap { week in
            model.days(inWeek: week).map { date in
                ActivityCell(
                    week: week, ratio: chartStyle.heatmap.fillRatio, weekday: model.calendar.component(.weekday, from: date), color: ramp[level(model.entries[date]?.count ?? 0)], date: date,
                    readings: readings)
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
            AxisMarks(position: .leading, values: chartStyle.yAxis == .hidden ? [] : model.weekdays) { tick in
                switch tick.as(Int.self) {
                case let weekday? where symbols.indices.contains(weekday - 1):
                    AxisValueLabel { Text(verbatim: symbols[weekday - 1]).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                default: AxisMarkBuilder.buildBlock()
                }
            }
        }
    }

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

    private func legend(_ ramp: [SwiftUI.Color]) -> some View {
        let heatmap = chartStyle.heatmap
        let side = max(theme.spacing.sm, heatmap.cellSize * CGFloat(theme.typography.scale?.rawValue ?? 1) * heatmap.legendSwatchScale)
        let shape = RoundedRectangle(cornerRadius: min(theme.radii.control, side * heatmap.legendSwatchCornerRatio), style: .continuous)
        return HStack(spacing: theme.spacing.xxs) {
            Text("Less", bundle: .module)
            ForEach(ramp.enumerated(), id: \.offset) { _, style in shape.fill(style).frame(width: side, height: side) }
            Text("More", bundle: .module)
        }.font(theme.typography.caption2).accessibilityHidden(true)
    }
}
