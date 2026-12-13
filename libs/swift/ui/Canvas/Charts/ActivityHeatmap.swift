internal import Algorithms
internal import Charts
internal import Color
public import Foundation
internal import Interface
internal import OrderedCollections
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ActivityHeatmap: View {
    // --- [DATA]

    private let days: [ActivityDay]
    private let range: ClosedRange<Date>
    private let calendarOverride: Calendar?
    private let customColors: [SwiftUI.Color]?
    private let showsHover: Bool
    private let showsLegend: Bool
    private let selection: Binding<Date?>?
    private let scroll: Binding<Double>?

    @Environment(\.calendar) private var environmentCalendar
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .caption2) private var dynamicTypeScale: CGFloat = 1
    @State private var visibleWeekCount = 1
    @State private var scrollWeek = 0.0
    @State private var pinned: Date?
    @State private var hovered: Date?

    public init(
        _ days: [ActivityDay], range: ClosedRange<Date>, calendar: Calendar? = nil, colors: [SwiftUI.Color]? = nil, showsHover: Bool = true, showsLegend: Bool = true, selection: Binding<Date?>? = nil,
        scroll: Binding<Double>? = nil
    ) {
        self.days = days
        self.range = range
        calendarOverride = calendar
        customColors = colors.flatMap { palette in palette.isEmpty ? nil : palette }
        self.showsHover = showsHover
        self.showsLegend = showsLegend
        self.selection = selection
        self.scroll = scroll
    }

    private var calendar: Calendar {
        switch calendarOverride {
        case let supplied?: return supplied
        case nil:
            var calendar = environmentCalendar
            calendar.locale = locale
            calendar.timeZone = timeZone
            return calendar
        }
    }

    private var cellMetric: CGFloat { chartStyle.heatmap.cellSize * dynamicTypeScale }

    private var selected: Binding<Date?> { selection ?? $pinned }
    private var scrollPosition: Binding<Double> { scroll ?? $scrollWeek }

    private var intensityRamp: [SwiftUI.Color] { customColors ?? Self.defaultRamp(theme: theme, colorScheme: colorScheme, contrast: contrast, stops: chartStyle.heatmap.intensityStops) }

    private static func defaultRamp(theme: Theme, colorScheme: ColorScheme, contrast: ColorSchemeContrast, stops: [Double]) -> [SwiftUI.Color] {
        let resolved = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let base = resolved[.surface]
        let accent = resolved[.accent]
        return stops.map { ratio in base.mixed(with: accent, ratio: ratio, in: .oklab).swiftUIColor }
    }

    // --- [VIEWPORT]

    private func projection(
        _ dates: ActivityCalendar, weeks: ClosedRange<Int>, colors: [SwiftUI.Color], dateFormat: Date.FormatStyle
    ) -> (cells: [ActivityCell], months: OrderedDictionary<Double, Date>) {
        let calendar = dates.calendar
        let dayFormat = dateFormat.month().day().year()
        let normalized = days.lazy.filter(\.date.timeIntervalSinceReferenceDate.isFinite).map { day in (calendar.startOfDay(for: day.date), day) }
        let daysByDate = Dictionary(normalized, uniquingKeysWith: { _, latest in latest })
        func monthStart(for week: Range<Date>?) -> Date? { week.flatMap { range in calendar.dateInterval(of: .month, for: range.lowerBound)?.start } }
        let weekRanges = weeks.map { index in (index: index, range: dates.week(at: index)) }
        let priorWeek = (index: weeks.lowerBound - 1, range: dates.week(at: weeks.lowerBound - 1))
        let monthEntries = chain(CollectionOfOne(priorWeek), weekRanges).adjacentPairs().compactMap { previous, current -> (Double, Date)? in
            current.range.flatMap { week in monthStart(for: week) != monthStart(for: previous.range) ? (Double(current.index) + 0.5, week.lowerBound) : nil }
        }
        let cells = weekRanges.flatMap { entry -> [ActivityCell] in
            entry.range.map { week in
                let weekDates = sequence(first: week.lowerBound) { (date: Date) -> Date? in
                    calendar.dateInterval(of: .day, for: date).map(\.end).flatMap { end in end > date && week.contains(end) ? end : nil }
                }
                return weekDates.map { date in
                    let input = daysByDate[date]
                    let value = input?.level ?? 0
                    let level = min(colors.count - 1, max(0, value))
                    let label = input?.accessibilityLabel.map(Text.init) ?? Text(date, format: dayFormat)
                    return ActivityCell(
                        date: date, week: Double(entry.index), weekday: calendar.component(.weekday, from: date), color: colors[level], label: label, value: Text(value, format: .number),
                        fillRatio: chartStyle.heatmap.cellFillRatio)
                }
            } ?? []
        }
        return (cells, OrderedDictionary(uniqueKeysWithValues: monthEntries))
    }

    // --- [VIEW]

    public var body: some View {
        switch ActivityCalendar(range, calendar: calendar) {
        case let dates?:
            let colors = intensityRamp
            chart(dates, colors: colors).chartLegend(position: .bottom, alignment: .trailing) { (showsLegend ? colors : nil).map(legend(colors:)) }.focusable(isEnabled).onKeyPress(
                keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .home, .end], phases: [.down, .repeat]
            ) { press in
                switch press.modifiers {
                case [] where isEnabled:
                    let forward = (press.key == .rightArrow) == (layoutDirection == .leftToRight)
                    switch press.key {
                    case .home: setSelection(dates.days.lowerBound, in: dates)
                    case .end:
                        switch dates.calendar.date(byAdding: .day, value: -1, to: dates.days.upperBound) {
                        case let date?: setSelection(date, in: dates)
                        case nil: break
                        }
                    case .upArrow: step(-1, in: dates)
                    case .downArrow: step(1, in: dates)
                    default: step(forward ? 7 : -7, in: dates)
                    }
                    return .handled
                default: return .ignored
                }
            }.accessibilityAdjustableAction { direction in
                switch direction {
                case .increment where isEnabled: step(1, in: dates)
                case .decrement where isEnabled: step(-1, in: dates)
                default: break
                }
            }
        case nil: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "calendar")
        }
    }

    private func chart(_ dates: ActivityCalendar, colors: [SwiftUI.Color]) -> some View {
        let count = min(visibleWeekCount, dates.weekCount)
        let lastScrollWeek = dates.weekCount - count
        let rawScroll = scrollPosition.wrappedValue
        let left = min(max(0, rawScroll.isFinite ? rawScroll : 0), Double(lastScrollWeek))
        let first = Int(exactly: left.rounded(.down)) ?? 0
        let weeks = max(0, first - 1)...(first + min(count, dates.weekCount - 1 - first))
        let dateFormat = Date.FormatStyle(locale: dates.calendar.locale ?? locale, calendar: dates.calendar, timeZone: dates.calendar.timeZone)
        let weekdays = dates.calendar.shortStandaloneWeekdaySymbols
        let weekdayOrder = (0..<weekdays.count).map { index in (index + dates.calendar.firstWeekday - 1) % weekdays.count + 1 }
        let (cells, months) = projection(dates, weeks: weeks, colors: colors, dateFormat: dateFormat)
        let weekLabel = Text("Week", bundle: .module)
        let pin = selected.wrappedValue.flatMap { dates.days.contains($0) ? dates.calendar.startOfDay(for: $0) : nil }
        let inspectedCell = (pin ?? (showsHover && !suppressesPointerHover ? hovered : nil)).flatMap { target in cells.first { $0.date == target } }
        let plot = Chart {
            RectanglePlot(
                cells, xStart: .value(weekLabel, \.start), xEnd: .value(weekLabel, \.end), y: .value(Text("Weekday", bundle: .module), \.weekday),
                height: .ratio(CGFloat(chartStyle.heatmap.cellFillRatio))
            ).foregroundStyle(\.color).accessibilityLabel(\.label).accessibilityValue(\.value)

            switch inspectedCell {
            case let inspectedCell? where isEnabled:
                RuleMark(x: .value(weekLabel, inspectedCell.week + 0.5)).foregroundStyle(theme.colors.secondary).annotation(
                    position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
                ) { ChartInspectionCallout(heading: inspectedCell.label) { inspectedCell.value } }.accessibilityHidden(true)
            default: ChartContentBuilder.buildBlock()
            }
        }
        let weekDomain: ClosedRange<Double> = 0...Double(dates.weekCount)
        let weekdayDomain: [Int] = weekdayOrder.reversed()
        let scaled = plot.chartXScale(domain: weekDomain, range: .plotDimension(padding: 0), type: .linear).chartYScale(domain: weekdayDomain, type: .category)
        let axes: Axis.Set = lastScrollWeek > 0 ? .horizontal : []
        return scaled.chartScrollableAxes(axes).chartXVisibleDomain(length: Double(count)).chartScrollPosition(x: Binding(get: { left }, set: { scrollPosition.wrappedValue = $0 })).chartGesture {
            proxy in
            SpatialTapGesture().onEnded { tap in
                switch cell(at: tap.location, in: cells, using: proxy) {
                case let cell? where isEnabled: setSelection(cell.date, in: dates)
                case .some, nil: break
                }
            }
        }.chartOverlay { proxy in
            ChartPlotHoverOverlay(
                proxy: proxy, isInteractive: showsHover, revision: dates,
                onFramesChange: { frames in
                    let weekWidth = max(theme.spacing.sm, cellMetric)
                    let width = frames?.container.width ?? 0
                    visibleWeekCount = max(1, Int(exactly: (width / weekWidth).rounded(.down)) ?? 1)
                }, onHover: { point, frames in hovered = point.flatMap { location in frames.flatMap { cell(at: $0.plotPoint(at: location), in: cells, using: proxy)?.date } } })
        }.chartXAxis {
            AxisMarks(values: months.keys.elements) { tick in
                switch tick.as(Double.self).flatMap({ months[$0] }) {
                case let date?: AxisValueLabel { Text(date, format: dateFormat.month(.abbreviated)).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                case nil: AxisMarkBuilder.buildBlock()
                }
            }
        }.chartYAxis {
            AxisMarks(position: .leading, values: weekdayOrder) { tick in
                switch tick.as(Int.self) {
                case let weekday? where weekdays.indices.contains(weekday - 1):
                    AxisValueLabel { Text(verbatim: weekdays[weekday - 1]).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                default: AxisMarkBuilder.buildBlock()
                }
            }
        }.background(theme.colors.canvas)
    }

    private func cell(at point: CGPoint, in cells: [ActivityCell], using proxy: ChartProxy) -> ActivityCell? {
        proxy.value(at: point, as: (Double, Int).self).flatMap { week, weekday in cells.first { $0.week == week.rounded(.down) && $0.weekday == weekday } }
    }

    private func step(_ days: Int, in dates: ActivityCalendar) {
        let current = (selected.wrappedValue ?? hovered).flatMap { date in dates.days.contains(date) ? date : nil }
        let initial = days < 0 ? dates.calendar.date(byAdding: .day, value: -1, to: dates.days.upperBound) : dates.days.lowerBound
        let next = current.flatMap { dates.calendar.date(byAdding: .day, value: days, to: $0) } ?? initial
        switch next {
        case let date?: setSelection(date, in: dates)
        case nil: break
        }
    }

    private func setSelection(_ date: Date, in dates: ActivityCalendar) {
        let day = dates.calendar.startOfDay(for: date)
        switch dates.weekIndex(containing: day) {
        case let week?:
            selected.wrappedValue = day
            let capacity = min(visibleWeekCount, dates.weekCount)
            let scroll = scrollPosition
            let raw = scroll.wrappedValue
            let left = min(max(0, raw.isFinite ? raw : 0), Double(dates.weekCount - capacity))
            switch Double(week) {
            case let week where !(left..<(left + Double(capacity))).contains(week): scroll.wrappedValue = min(week, Double(dates.weekCount - capacity))
            default: break
            }
        case nil: break
        }
    }

    private func legend(colors: [SwiftUI.Color]) -> some View {
        let heatmap = chartStyle.heatmap
        let swatchSide = max(theme.spacing.sm, cellMetric * heatmap.legendSwatchScale)
        let corner = min(theme.radii.control, swatchSide * heatmap.legendSwatchCornerRatio)
        return HStack(spacing: theme.spacing.xxs) {
            Text("Less", bundle: .module)
            ForEach(colors.enumerated(), id: \.offset) { _, color in RoundedRectangle(cornerRadius: corner, style: .continuous).fill(color).frame(width: swatchSide, height: swatchSide) }
            Text("More", bundle: .module)
        }.font(theme.typography.caption2).accessibilityHidden(true)
    }
}
