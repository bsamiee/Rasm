internal import Algorithms
internal import Appearance
internal import Charts
public import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct ActivityHeatmap: View {
    // --- [DATA]

    private let dates: ActivityCalendar?
    private let daysByDate: [Date: ActivityDay]
    private let customColors: [Color]?
    private let dateFormat: Date.FormatStyle
    private let weekdays: [String]
    private let weekdayOrder: [Int]

    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .caption2) private var weekWidth: CGFloat = 13
    @State private var visibleWeekCount = 1
    @State private var scrollWeek = 0.0

    public init(_ days: [ActivityDay], range: ClosedRange<Date>, calendar: Calendar = .current, colors: [Color]? = nil) {
        self.customColors = colors.flatMap { palette in palette.isEmpty ? nil : palette }
        dateFormat = Date.FormatStyle(locale: calendar.locale ?? .autoupdatingCurrent, calendar: calendar, timeZone: calendar.timeZone)
        let weekdays = calendar.shortStandaloneWeekdaySymbols
        self.weekdays = weekdays
        weekdayOrder = (0..<weekdays.count).map { index in (index + calendar.firstWeekday - 1) % weekdays.count + 1 }
        let dates = ActivityCalendar(range, calendar: calendar)
        self.dates = dates
        daysByDate =
            dates.map { calendarRange in
                Dictionary(
                    days.lazy
                        .filter { day in calendarRange.days.contains(day.date) }
                        .map { day in (calendar.startOfDay(for: day.date), day) },
                    uniquingKeysWith: { _, latest in latest },
                )
            } ?? [:]
    }

    private var intensityRamp: [Color] {
        customColors
            ?? {
                let resolved = theme.colors.resolved(for: colorScheme, contrast: contrast)
                let base = resolved[.surface]
                let accent = resolved[.accent]
                return [0.0, 0.25, 0.5, 0.75, 1.0].map { ratio in
                    base.mixed(with: accent, ratio: ratio, in: .oklab).swiftUIColor
                }
            }()
    }

    // --- [VIEWPORT]

    private func projection(
        _ dates: ActivityCalendar,
        weeks: ClosedRange<Int>,
        colors: [Color],
    ) -> (cells: [ActivityCell], months: OrderedDictionary<Double, Date>) {
        let calendar = dates.calendar
        let dayFormat = dateFormat.month().day().year()
        func monthStart(for week: Range<Date>?) -> Date? {
            week.flatMap { range in calendar.dateInterval(of: .month, for: range.lowerBound)?.start }
        }
        let weekRanges = weeks.map { index in (index: index, range: dates.week(at: index)) }
        let priorWeek = (index: weeks.lowerBound - 1, range: dates.week(at: weeks.lowerBound - 1))
        let monthEntries = chain(CollectionOfOne(priorWeek), weekRanges)
            .adjacentPairs()
            .compactMap { previous, current -> (Double, Date)? in
                guard let week = current.range else { return nil }
                let month = monthStart(for: week)
                guard month != monthStart(for: previous.range) else { return nil }
                return (Double(current.index) + 0.5, week.lowerBound)
            }
        let cells = weekRanges.flatMap { entry -> [ActivityCell] in
            guard let week = entry.range else { return [] }
            let weekDates = sequence(first: week.lowerBound) { (date: Date) -> Date? in
                guard let end = calendar.dateInterval(of: .day, for: date)?.end, end > date, week.contains(end) else { return nil }
                return end
            }
            return weekDates.map { date in
                let input = daysByDate[date]
                let level = min(colors.count - 1, max(0, input?.level ?? 0))
                let label = input?.accessibilityLabel.map(Text.init(verbatim:)) ?? Text(date, format: dayFormat)
                return ActivityCell(
                    week: Double(entry.index),
                    weekday: calendar.component(.weekday, from: date),
                    color: colors[level],
                    label: label,
                    value: Text(level, format: .number),
                )
            }
        }
        return (cells, OrderedDictionary(uniqueKeysWithValues: monthEntries))
    }

    // --- [VIEW]

    public var body: some View {
        if let dates {
            let weekWidth = weekWidth
            let colors = intensityRamp
            chart(dates, colors: colors)
                .chartLegend(position: .bottom, alignment: .trailing) { legend(colors: colors) }
                .onGeometryChange(
                    for: Int.self,
                    of: { geometry in
                        max(1, Int(exactly: (geometry.size.width / weekWidth).rounded(.down)) ?? 1)
                    },
                    action: { visibleWeekCount = $0 },
                )
        } else {
            ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "calendar")
        }
    }

    private func chart(_ dates: ActivityCalendar, colors: [Color]) -> some View {
        let count = min(visibleWeekCount, dates.weekCount)
        let lastScrollWeek = dates.weekCount - count
        let first = min(lastScrollWeek, max(0, Int(exactly: scrollWeek.rounded(.down)) ?? 0))
        let weeks = max(0, first - 1)...min(dates.weekCount - 1, first + count)
        let (cells, months) = projection(dates, weeks: weeks, colors: colors)
        let weekLabel = Text("Week", bundle: .module)
        let plot = Chart {
            RectanglePlot(
                cells,
                xStart: .value(weekLabel, \.start),
                xEnd: .value(weekLabel, \.end),
                y: .value(Text("Weekday", bundle: .module), \.weekday),
                height: .ratio(CGFloat(ActivityCell.fillRatio)),
            )
            .foregroundStyle(\.color)
            .accessibilityLabel(\.label)
            .accessibilityValue(\.value)
        }
        let weekDomain: ClosedRange<Double> = 0...Double(dates.weekCount)
        let weekdayDomain: [Int] = weekdayOrder.reversed()
        let scaled =
            plot
            .chartXScale(domain: weekDomain, range: .plotDimension(padding: 0), type: .linear)
            .chartYScale(domain: weekdayDomain, type: .category)
        let axes: Axis.Set = lastScrollWeek > 0 ? .horizontal : []
        let viewport =
            scaled
            .chartScrollableAxes(axes)
            .chartXVisibleDomain(length: Double(count))
            .chartScrollPosition(x: $scrollWeek)
            .onChange(of: lastScrollWeek) { _, updatedLastScrollWeek in
                scrollWeek = min(scrollWeek, Double(updatedLastScrollWeek))
            }
        return viewport.chartXAxis {
            AxisMarks(values: [Double](months.keys)) { tick in
                if let week = tick.as(Double.self), let date = months[week] {
                    AxisValueLabel { Text(date, format: dateFormat.month(.abbreviated)) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: weekdayOrder) { tick in
                if let weekday = tick.as(Int.self), weekdays.indices.contains(weekday - 1) {
                    AxisValueLabel { Text(verbatim: weekdays[weekday - 1]) }
                }
            }
        }
    }

    private func legend(colors: [Color]) -> some View {
        HStack(spacing: 2) {
            Text("Less", bundle: .module)
            ForEach(colors.enumerated(), id: \.offset) { _, color in
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            }
            Text("More", bundle: .module)
        }
        .font(.caption2)
        .accessibilityHidden(true)
    }
}
