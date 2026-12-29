internal import Algorithms
public import Color
internal import Concurrency
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CalendarMetrics: Equatable, Sendable {
    public var surface: SurfaceStyle.Tier = .panel
    public var padding: CGFloat? = nil
    public var spacing: CGFloat? = nil
    public var columnSpacing: CGFloat? = nil
    public var rowSpacing: CGFloat? = nil
    public var weekdayHeight: CGFloat = 20
    public var daySize: CGSize = .init(width: 28, height: 28)
    public var todayBorder: CGFloat = 1.5
    public var todayColor: SolvedColorScheme.Role = .accent
    public var selectedColor: SolvedColorScheme.Role = .accent
    public var rangeColor: SolvedColorScheme.Role = .selected
}

public struct MonthDatePickerStyle<Day: View>: DatePickerStyle {
    let day: (Date) -> Day

    @Environment(\.displayedCalendar) private var calendar

    @ContentBuilder public func makeBody(configuration: Configuration) -> some View {
        let earliest = configuration.minimumDate ?? .distantPast
        let bounds = earliest...max(earliest, configuration.maximumDate ?? .distantFuture)
        let time = configuration.displayedComponents.subtracting(.date)
        let field = DatePicker(selection: configuration.$selection, in: bounds, displayedComponents: time) { configuration.label }.datePickerStyle(.stepperField)
        switch configuration.displayedComponents.contains(.date) {
        case true:
            MonthCalendar(
                label: configuration.label, selected: calendar.days(in: configuration.selection...configuration.selection), bounds: calendar.days(in: bounds), content: day,
                footer: time.isEmpty ? nil : field.labelsHidden()
            ) { day in configuration.selection = calendar.date(on: day, atTimeOf: configuration.selection)[within: bounds] }
        case false: field
        }
    }
}

public struct DateRangePicker<Day: View>: View {
    private let title: LocalizedStringResource
    @Binding private var selection: ClosedRange<Date>
    private let bounds: ClosedRange<Date>
    private let day: (Date) -> Day

    @Environment(\.displayedCalendar) private var calendar
    @State private var opened: ClosedRange<Date>?

    public init(_ title: LocalizedStringResource, selection: Binding<ClosedRange<Date>>, in bounds: ClosedRange<Date>? = nil, @ContentBuilder day: @escaping (Date) -> Day = { _ in EmptyView() }) {
        (self.title, _selection, self.bounds, self.day) = (title, selection, bounds ?? Date.distantPast...Date.distantFuture, day)
    }

    public var body: some View {
        MonthCalendar(label: Text(title), selected: calendar.days(in: selection), bounds: calendar.days(in: bounds), content: day, footer: EmptyView()) { day in
            let chosen = selection.choosing(day, after: opened, in: bounds)
            (opened, selection) = (opened == selection ? nil : chosen, chosen)
        }
    }
}

private struct MonthCalendar<Label: View, Day: View, Footer: View>: View {
    let label: Label
    let selected: ClosedRange<Date>
    let bounds: ClosedRange<Date>
    let content: (Date) -> Day
    let footer: Footer
    let choose: (Date) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.displayedCalendar) private var calendar
    @Environment(\.today) private var today
    @Environment(\.isEnabled) private var isEnabled
    @State private var now = Date.now
    @State private var cursor: Date?
    @FocusState private var isFocused: Bool
    @AccessibilityFocusState private var spoken: Date?

    private var format: Date.FormatStyle { Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone) }

    var body: some View {
        let metrics = theme.calendar
        let current = calendar.startOfDay(for: cursor ?? selected.lowerBound)[within: bounds]
        calendar.month(containing: current).map { month in
            LabeledContent {
                VStack(alignment: .leading, spacing: metrics.spacing ?? theme.spacing.sm) {
                    header(month.days, current: current)
                    grid(month.weeks, of: month.days, current: current)
                    footer
                }.padding(metrics.padding ?? theme.spacing.sm).surface(metrics.surface, in: theme.surfaceShape(.card)).motionAnimation(.micro, value: month.days).accessibilityElement(
                    children: .contain
                ).accessibilityLabel { _ in label }
            } label: {
                label
            }
        }.onChange(of: current) { _, day in spoken = isFocused ? day : spoken }.onChange(of: selected) { _, days in
            cursor = cursor.flatMap { day in day == days.lowerBound || day == days.upperBound ? day : nil }
        }.task {
            now = .now
            await NotificationCenter.default.messages(of: Calendar.self, for: .calendarDayChanged).forEach { _ in now = .now }
        }
    }

    private func header(_ month: Range<Date>, current: Date) -> some View {
        HStack(spacing: theme.spacing.xs) {
            Button(.previousMonth, systemImage: "chevron.backward") { cursor = RovingDelta.pageUp().day(from: current, in: calendar) }.help(Text(.previousMonth)).disabled(
                month.lowerBound <= bounds.lowerBound)
            Text(month.lowerBound, format: format.month(.wide).year()).textRole(.headline).foregroundStyle(.theme(.primary)).frame(maxWidth: .infinity).accessibilityAddTraits(.isHeader)
            Button(.nextMonth, systemImage: "chevron.forward") { cursor = RovingDelta.pageDown().day(from: current, in: calendar) }.help(Text(.nextMonth)).disabled(
                bounds.upperBound < month.upperBound)
        }.labelStyle(.iconOnly).buttonStyle(.surface)
    }

    private func grid(_ weeks: [[Date]], of month: Range<Date>, current: Date) -> some View {
        let metrics = theme.calendar
        return Grid(horizontalSpacing: metrics.columnSpacing ?? theme.spacing.xxs, verticalSpacing: metrics.rowSpacing ?? theme.spacing.xxs) {
            GridRow {
                ForEach(weeks.first ?? [], id: \.self) { day in
                    Text(day, format: format.weekday(.narrow)).textRole(.caption2).foregroundStyle(.theme(.secondary)).frame(maxWidth: .infinity, minHeight: metrics.weekdayHeight).accessibilityHidden(
                        true)
                }
            }
            ForEach(weeks, id: \.self) { week in GridRow { ForEach(week, id: \.self) { day in cell(day, in: month, isCurrent: day == current) } } }
        }.fixedSize(horizontal: false, vertical: true).focusable(isEnabled).focused($isFocused).focusEffectDisabled().onRovingMoveCommand { delta in
            cursor = delta.day(from: current, in: calendar)
            return true
        }.onKeyPress(keys: [.return, .space], phases: .down) { press in
            switch isEnabled && press.heldModifiers.isEmpty {
            case true:
                pick(current)
                return .handled
            case false: return .ignored
            }
        }
    }

    private func cell(_ day: Date, in month: Range<Date>, isCurrent: Bool) -> some View {
        let metrics = theme.calendar
        let shape = theme.surfaceShape(.control)
        let (isEnd, isToday) = (day == selected.lowerBound || day == selected.upperBound, calendar.isDate(day, inSameDayAs: today ?? now))
        let ink: SolvedColorScheme.Role = !isEnabled || !bounds.contains(day) ? .disabled : isEnd || month.contains(day) ? .primary : .muted
        return Button {
            pick(day)
        } label: {
            VStack(spacing: 0) {
                Text(calendar.component(.day, from: day), format: .number).textRole(.callout).monospacedDigit().frame(minHeight: metrics.daySize.height).accessibilityHidden(true)
                content(day).textRole(.caption2)
            }.frame(minWidth: metrics.daySize.width, maxWidth: .infinity, maxHeight: .infinity, alignment: .top).foregroundStyle(.theme(ink)).grounded(
                on: isEnd ? theme.colors[metrics.selectedColor] : nil
            ).background {
                switch (isEnd, selected.contains(day)) {
                case (true, _): shape.fill(.theme(metrics.selectedColor))
                case (false, true): Rectangle().fill(.theme(metrics.rangeColor))
                case (false, false): EmptyView()
                }
            }.focusVisibleRing(isFocused: isFocused && isCurrent, in: shape).hairlineBorder(.theme(metrics.todayColor), in: shape, widthMultiplier: isToday && !isEnd ? metrics.todayBorder : 0)
                .contentShape(.rect)
        }.buttonStyle(.plain).focusable(false).disabled(!bounds.contains(day)).accessibilityFocused($spoken, equals: day).accessibilityLabel { existing in
            Text(day, format: format.weekday(.wide).month(.wide).day().year())
            existing
        }.accessibilityValue(Text(day, format: Date.AnchoredRelativeFormatStyle(anchor: day, allowedFields: [.day], presentation: .named)), isEnabled: isToday).accessibilityAddTraits(
            selected.contains(day) ? .isSelected : [])
    }

    private func pick(_ day: Date) {
        (cursor, isFocused) = (day, true)
        choose(day)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DatePickerStyle where Self == MonthDatePickerStyle<EmptyView> { public static var month: Self { Self { _ in EmptyView() } } }

extension DatePickerStyle { public static func month<Day: View>(@ContentBuilder day: @escaping (Date) -> Day) -> Self where Self == MonthDatePickerStyle<Day> { Self(day: day) } }

extension EnvironmentValues {
    @Entry public var today: Date?

    fileprivate var displayedCalendar: Calendar {
        var displayed = calendar
        (displayed.locale, displayed.timeZone) = (locale, timeZone)
        displayed.firstWeekday = calendar.firstWeekday
        return displayed
    }
}

extension ClosedRange<Date> {
    func choosing(_ day: Date, after opened: Self?, in bounds: Self) -> Self { (opened == self ? Swift.min(lowerBound, day)...Swift.max(upperBound, day) : day...day).clamped(to: bounds) }
}

extension Calendar {
    func days(in range: ClosedRange<Date>) -> ClosedRange<Date> { startOfDay(for: range.lowerBound)...startOfDay(for: range.upperBound) }

    func month(containing date: Date) -> (days: Range<Date>, weeks: [[Date]])? {
        dateInterval(of: .month, for: date).flatMap { month in
            dateInterval(of: .weekOfYear, for: month.start).map { first in
                let starts = chain([first.start], dates(byAdding: .weekOfYear, startingAt: first.start, in: first.start..<month.end))
                let weekdays = weekdaySymbols.indices
                return (month.start..<month.end, starts.map { start in weekdays.compactMap { offset in self.date(byAdding: .day, value: offset, to: start).map(startOfDay(for:)) } })
            }
        }
    }

    func date(on day: Date, atTimeOf date: Date) -> Date {
        let time = dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let moved = self.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: time.second ?? 0, of: day)
        return moved?.addingTimeInterval(Double(time.nanosecond ?? 0) * 1e-9) ?? day
    }
}

extension RovingDelta {
    func day(from day: Date, in calendar: Calendar) -> Date? {
        switch self {
        case .left: calendar.date(byAdding: .day, value: -1, to: day)
        case .right: calendar.date(byAdding: .day, value: 1, to: day)
        case .up: calendar.date(byAdding: .weekOfYear, value: -1, to: day)
        case .down: calendar.date(byAdding: .weekOfYear, value: 1, to: day)
        case .pageUp: calendar.date(byAdding: .month, value: -1, to: day)
        case .pageDown: calendar.date(byAdding: .month, value: 1, to: day)
        case .home: calendar.dateInterval(of: .month, for: day)?.start
        case .end: calendar.dateInterval(of: .month, for: day).flatMap { month in calendar.date(byAdding: .day, value: -1, to: month.end) }
        }
    }
}
