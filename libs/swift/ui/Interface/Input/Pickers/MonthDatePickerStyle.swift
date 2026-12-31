internal import Clocks
public import Color
public import CoreFoundation
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CalendarMetrics: Equatable, Sendable {
    public var surface: SurfaceStyle.Tier? = .panel
    public var corners: CornerRadii.Tier = .card
    public var dayCorners: CornerRadii.Tier = .control
    public var rangeCorners: CornerRadii.Tier? = nil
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
        let field = time.isEmpty ? nil : DatePicker(selection: configuration.$selection, in: bounds, displayedComponents: time) { configuration.label }.datePickerStyle(.stepperField)
        if configuration.displayedComponents.contains(.date) {
            MonthCalendar(
                label: configuration.label, selected: calendar.days(in: configuration.selection...configuration.selection), bounds: calendar.days(in: bounds), content: day,
                footer: field?.labelsHidden()
            ) { day in configuration.selection = calendar.date(on: day, atTimeOf: configuration.selection)[within: bounds] }
        } else {
            field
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
            let isOpening = opened != selection
            selection = chosen
            opened = isOpening && selection == chosen ? chosen : nil
        }.onChange(of: selection) { _, next in opened = opened == next ? opened : nil }.onChange(of: bounds) { opened = nil }.onChange(of: calendar) { opened = nil }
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
    @Environment(\.continuousClock) private var clock
    @Environment(\.isEnabled) private var isEnabled

    @State private var now = Date.now
    @State private var cursor: Date?

    @FocusState private var isFocused: Bool

    @AccessibilityFocusState private var spoken: Date?

    private var format: Date.FormatStyle { Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone) }

    var body: some View {
        let metrics = theme.calendar
        let current = calendar.startOfDay(for: cursor ?? selected.lowerBound)[within: bounds]
        let midnight = today == nil ? calendar.dateInterval(of: .day, for: now)?.end : nil
        calendar.month(containing: current).map { month in
            LabeledContent {
                VStack(alignment: .leading, spacing: metrics.spacing ?? theme.spacing.sm) {
                    header(month.days, current: current)
                    grid(month.weeks, of: month.days, current: current)
                    footer
                }.padding(metrics.padding ?? theme.spacing.sm).surface(metrics.surface, in: theme.surfaceShape(metrics.corners)).motionAnimation(.micro, value: month.days).accessibilityElement(
                    children: .contain
                ).accessibilityLabel { _ in label }
            } label: {
                label
            }
        }.onChange(of: current) { _, day in spoken = isFocused ? day : spoken }.onChange(of: selected) { _, days in
            cursor = cursor.flatMap { day in day == days.lowerBound || day == days.upperBound ? day : nil }
        }.task(id: midnight.map { [now, $0] }) {
            switch midnight {
            case let midnight?:
                let observer = NotificationCenter.default.addObserver(of: Date.self, for: .systemClockDidChange) { _ in now = .now }
                defer { NotificationCenter.default.removeObserver(observer) }
                do {
                    try await clock.sleep(for: .seconds(max(0, midnight.timeIntervalSinceNow)))
                    try Task.checkCancellation()
                    now = .now
                } catch { return }
            case nil: break
            }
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
        let weekdays = calendar.weekdays
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        return Grid(horizontalSpacing: metrics.columnSpacing ?? theme.spacing.xxs, verticalSpacing: metrics.rowSpacing ?? theme.spacing.xxs) {
            GridRow {
                ForEach(weekdays, id: \.self) { weekday in
                    Text(verbatim: symbols[weekday - 1]).textRole(.caption2).foregroundStyle(.theme(.secondary)).frame(maxWidth: .infinity, minHeight: metrics.weekdayHeight).accessibilityHidden(true)
                }
            }
            ForEach(weeks, id: \.self) { week in
                let days = Dictionary(week.map { (calendar.component(.weekday, from: $0), $0) }) { first, _ in first }
                GridRow {
                    ForEach(weekdays, id: \.self) { weekday in
                        switch days[weekday] {
                        case let day?: cell(day, in: month, isCurrent: day == current).id(day)
                        case nil: Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]).accessibilityHidden(true)
                        }
                    }
                }
            }
        }.fixedSize(horizontal: false, vertical: true).focusable(isEnabled, interactions: .activate).focused($isFocused).focusEffectDisabled().onRovingMoveCommand { delta in
            cursor = delta.day(from: current, in: calendar) ?? current
            return true
        }.onFieldKey([.return, .space], phases: .down) { press in
            let isPick = isEnabled && press.heldModifiers.isEmpty
            (isPick ? pick : nil)?(current)
            return isPick
        }
    }

    private func cell(_ day: Date, in month: Range<Date>, isCurrent: Bool) -> some View {
        let metrics = theme.calendar
        let shape = theme.surfaceShape(metrics.dayCorners)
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
                case (false, true):
                    switch metrics.rangeCorners {
                    case let tier?: theme.surfaceShape(tier).fill(.theme(metrics.rangeColor))
                    case nil: Rectangle().fill(.theme(metrics.rangeColor))
                    }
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

extension EnvironmentValues { @Entry public var today: Date? }

extension ClosedRange<Date> {
    func choosing(_ day: Date, after opened: Self?, in bounds: Self) -> Self { (opened == self ? Swift.min(lowerBound, day)...Swift.max(upperBound, day) : day...day).clamped(to: bounds) }
}

extension Calendar {
    func days(in range: ClosedRange<Date>) -> ClosedRange<Date> { startOfDay(for: range.lowerBound)...startOfDay(for: range.upperBound) }

    func month(containing date: Date) -> (days: Range<Date>, weeks: [[Date]])? {
        dateInterval(of: .month, for: date).map { month in
            let starts = sequence(first: month.start) { start in dateInterval(of: .weekOfYear, for: start).flatMap { week in week.end > start ? week.end : nil } }
            return (month.start..<month.end, starts.prefix { start in start < month.end }.map(days(inWeekContaining:)))
        }
    }

    func date(on day: Date, atTimeOf date: Date) -> Date {
        let time = dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let moved = self.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: time.second ?? 0, of: day)
        return moved?.addingTimeInterval(Double(time.nanosecond ?? 0) * 1e-9) ?? day
    }

    fileprivate func day(matching day: Date, inWeekContaining date: Date) -> Date? { days(inWeekContaining: date).first { component(.weekday, from: $0) == component(.weekday, from: day) } }
}

extension RovingDelta {
    func day(from day: Date, in calendar: Calendar) -> Date? {
        switch self {
        case .left: calendar.dateInterval(of: .day, for: day).flatMap { today in calendar.dateInterval(of: .day, for: today.start.addingTimeInterval(-1)) }?.start
        case .right: calendar.dateInterval(of: .day, for: day)?.end
        case .up: calendar.dateInterval(of: .weekOfYear, for: day).flatMap { week in calendar.day(matching: day, inWeekContaining: week.start.addingTimeInterval(-1)) }
        case .down: calendar.dateInterval(of: .weekOfYear, for: day).flatMap { week in calendar.day(matching: day, inWeekContaining: week.end) }
        case .pageUp: calendar.date(byAdding: .month, value: -1, to: day)
        case .pageDown: calendar.date(byAdding: .month, value: 1, to: day)
        case .home: calendar.dateInterval(of: .month, for: day)?.start
        case .end: calendar.dateInterval(of: .month, for: day).flatMap { month in calendar.date(byAdding: .day, value: -1, to: month.end) }
        }
    }
}
