internal import Algorithms
public import CasePaths
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum DateSelection: ~Sendable {
    case single(Binding<Date>)
    case range(Binding<ClosedRange<Date>>)
}

enum DateDayPosition: Hashable, CaseIterable, Sendable {
    case unselected
    case single
    case rangeStart
    case rangeMiddle
    case rangeEnd
}

// --- [MODELS] --------------------------------------------------------------------------

public struct DateControlMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var gridHorizontalSpacing: CGFloat?
    public var gridVerticalSpacing: CGFloat?
    public var weekdayHeaderMinHeight: CGFloat
    public var navigationButtonSize: CGFloat
    public var dayCellMinHeight: CGFloat
    public var todayBorderMultiplier: CGFloat
    public var contentPadding: CGFloat?
    public var sectionSpacing: CGFloat?

    public init(
        gridHorizontalSpacing: CGFloat? = nil, gridVerticalSpacing: CGFloat? = nil, weekdayHeaderMinHeight: CGFloat = 20, navigationButtonSize: CGFloat = 24, dayCellMinHeight: CGFloat = 28,
        todayBorderMultiplier: CGFloat = 1.5, contentPadding: CGFloat? = nil, sectionSpacing: CGFloat? = nil
    ) {
        self.gridHorizontalSpacing = gridHorizontalSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.gridVerticalSpacing = gridVerticalSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.weekdayHeaderMinHeight = weekdayHeaderMinHeight.isFinite && weekdayHeaderMinHeight > 0 ? weekdayHeaderMinHeight : 20
        self.navigationButtonSize = navigationButtonSize.isFinite && navigationButtonSize > 0 ? navigationButtonSize : 24
        self.dayCellMinHeight = dayCellMinHeight.isFinite && dayCellMinHeight > 0 ? dayCellMinHeight : 28
        self.todayBorderMultiplier = todayBorderMultiplier.isFinite && todayBorderMultiplier >= 0 ? todayBorderMultiplier : 1.5
        self.contentPadding = contentPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.sectionSpacing = sectionSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
    }
}

struct CalendarDayCell: Identifiable, Equatable, Hashable, Sendable {
    let date: Date
    let isInDisplayedMonth: Bool
    let isToday: Bool
    let isSelectable: Bool

    var id: Date { date }
}

struct CalendarMonth: Equatable, Hashable, Sendable {
    let year: Int
    let month: Int
    let era: Int?
    let isLeapMonth: Bool?

    init(year: Int, month: Int, era: Int? = nil, isLeapMonth: Bool? = nil, calendar: Calendar = Calendar(identifier: .gregorian)) {
        self.year = year
        let range = calendar.maximumRange(of: .month) ?? 1..<13
        self.month = min(max(month, range.lowerBound), range.upperBound - 1)
        self.era = era
        self.isLeapMonth = isLeapMonth
    }

    init(containing date: Date, calendar: Calendar) {
        let components = calendar.dateComponents([.era, .year, .month], from: date)
        self.init(
            year: components.year ?? 1, month: components.month ?? 1, era: calendar.identifier == .gregorian && components.era == 1 ? nil : components.era,
            isLeapMonth: components.isLeapMonth == true ? true : nil, calendar: calendar)
    }

    func firstDate(in calendar: Calendar) -> Date {
        var components = DateComponents(era: era, year: year, month: month, day: 1)
        components.isLeapMonth = isLeapMonth
        let date = calendar.date(from: components) ?? Date(timeIntervalSinceReferenceDate: 0)
        return calendar.dateInterval(of: .month, for: date)?.start ?? date
    }

    func stepping(byMonths offset: Int, in calendar: Calendar) -> Self {
        let base = firstDate(in: calendar)
        let shifted = calendar.date(byAdding: .month, value: offset, to: base) ?? base
        return Self(containing: shifted, calendar: calendar)
    }

    func weekdaySymbols(in calendar: Calendar) -> [String] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let start = (max(1, calendar.firstWeekday) - 1) % max(1, symbols.count)
        return Array(chain(symbols.dropFirst(start), symbols.prefix(start)))
    }

    func weeks(in calendar: Calendar, referenceToday: Date, bounds: ClosedRange<Date>? = nil) -> [[CalendarDayCell]] {
        let monthStart = calendar.startOfDay(for: firstDate(in: calendar))
        let dayCount = calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 30
        let firstWeekday = calendar.component(.weekday, from: monthStart)
        let weekLength = max(1, calendar.maximumRange(of: .weekday)?.count ?? 7)
        let leadingOffset = (firstWeekday - calendar.firstWeekday + weekLength) % weekLength
        let totalSlots = ((leadingOffset + dayCount + weekLength - 1) / weekLength) * weekLength
        let gridStart = calendar.date(byAdding: .day, value: -leadingOffset, to: monthStart) ?? monthStart
        let todayStart = calendar.startOfDay(for: referenceToday)
        let normalizedBounds = bounds.map { range in calendar.startOfDay(for: range.lowerBound)...calendar.startOfDay(for: range.upperBound) }

        return (0..<totalSlots).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: gridStart).map { date in
                let dayStart = calendar.startOfDay(for: date)
                return CalendarDayCell(
                    date: dayStart, isInDisplayedMonth: calendar.isDate(dayStart, equalTo: monthStart, toGranularity: .month), isToday: dayStart == todayStart,
                    isSelectable: normalizedBounds?.contains(dayStart) ?? true)
            }
        }.chunks(ofCount: weekLength).map(Array.init)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class DateClock: Equatable, Sendable {
    public static let system = DateClock { Date() }

    private let now: @Sendable () -> Date

    public init(_ now: @escaping @Sendable () -> Date) { self.now = now }

    public func callAsFunction() -> Date { now() }

    public static func == (lhs: DateClock, rhs: DateClock) -> Bool { lhs === rhs }
}

extension EnvironmentValues {
    @Entry public var dateControlMetrics = DateControlMetrics.standard
    @Entry public var dateClock = DateClock.system
}

extension View {
    public func dateControlMetrics(_ metrics: DateControlMetrics) -> some View { environment(\.dateControlMetrics, metrics) }

    public func dateClock(_ now: @escaping @Sendable () -> Date) -> some View { environment(\.dateClock, DateClock(now)) }
}

enum DateSelectionMath: Sendable {
    static func dayPosition(of date: Date, in selection: ClosedRange<Date>, calendar: Calendar) -> DateDayPosition {
        let day = calendar.startOfDay(for: date)
        let lower = calendar.startOfDay(for: selection.lowerBound)
        let upper = calendar.startOfDay(for: selection.upperBound)
        return switch day {
        case lower where lower == upper: .single
        case lower: .rangeStart
        case upper: .rangeEnd
        case lower...upper: .rangeMiddle
        default: .unselected
        }
    }

    static func applyRangeTap(_ tappedDay: Date, anchor: Date?, calendar: Calendar) -> (range: ClosedRange<Date>, nextAnchor: Date?) {
        let normalized = calendar.startOfDay(for: tappedDay)
        return switch anchor.map({ calendar.startOfDay(for: $0) }) {
        case let start?: (min(start, normalized)...max(start, normalized), nil)
        case nil: (normalized...normalized, normalized)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct DateControl: View {
    // --- [TYPES]

    public enum Presentation: Sendable {
        case calendar
        case compact(components: DatePickerComponents = .date)
    }

    // --- [STATE]

    private let title: LocalizedStringResource
    private let selection: DateSelection
    private let bounds: ClosedRange<Date>?
    private let presentation: Presentation
    private let referenceTodayOverride: Date?
    private let clockOverride: (@Sendable () -> Date)?

    @Environment(\.theme) private var theme
    @Environment(\.dateControlMetrics) private var metrics
    @Environment(\.dateClock) private var dateClock
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @State private var displayedMonth: CalendarMonth?
    @State private var pendingDayFocus: Date?
    @State private var rangeAnchor: Date?
    @State private var lastLocalSelection: ClosedRange<Date>?
    @FocusState private var focusedDate: Date?
    @FocusState private var focusedHeader: Int?

    public init(
        _ title: LocalizedStringResource, selection: DateSelection, in bounds: ClosedRange<Date>? = nil, referenceToday: Date? = nil, clock: (@Sendable () -> Date)? = nil,
        presentation: Presentation = .calendar
    ) {
        self.title = title
        self.selection = selection
        self.bounds = bounds
        self.presentation = presentation
        referenceTodayOverride = referenceToday
        clockOverride = clock
    }

    private var resolvedToday: Date { referenceTodayOverride ?? clockOverride?() ?? dateClock() }

    private var initialSelectedDate: Date {
        switch selection {
        case .single(let binding): binding.wrappedValue
        case .range(let binding): binding.wrappedValue.lowerBound
        }
    }

    private var currentMonth: CalendarMonth {
        let selected = bounds.map { allowed in min(max(initialSelectedDate, allowed.lowerBound), allowed.upperBound) } ?? initialSelectedDate
        return displayedMonth.flatMap { month in canDisplay(month) ? month : nil } ?? CalendarMonth(containing: selected, calendar: calendar)
    }

    private var activeRange: ClosedRange<Date> {
        switch selection {
        case .single(let binding):
            let day = calendar.startOfDay(for: binding.wrappedValue)
            return day...day
        case .range(let binding): return binding.wrappedValue
        }
    }

    private var dateFormat: Date.FormatStyle { Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone) }

    private var monthTitle: String { currentMonth.firstDate(in: calendar).formatted(dateFormat.month(.wide).year()) }

    private var selectionCalendar: Calendar {
        var localized = calendar
        let firstWeekday = calendar.firstWeekday
        localized.locale = locale
        localized.firstWeekday = firstWeekday
        return localized
    }

    // --- [BODY]

    public var body: some View {
        switch presentation {
        case .calendar: calendarBody
        case .compact(let components):
            switch selection {
            case .single(let date): nativeDatePicker(title, selection: date, components: components)
            case .range(let range):
                let lower = Binding(
                    get: { range.wrappedValue.lowerBound },
                    set: { date, transaction in
                        let current = range.wrappedValue
                        range.transaction(transaction).wrappedValue = date...max(date, current.upperBound)
                    })
                let upper = Binding(
                    get: { range.wrappedValue.upperBound },
                    set: { date, transaction in
                        let current = range.wrappedValue
                        range.transaction(transaction).wrappedValue = min(date, current.lowerBound)...date
                    })
                VStack(alignment: .leading, spacing: theme.spacing.xs) {
                    nativeDatePicker(LocalizedStringResource("Start Date", bundle: .module), selection: lower, components: components)
                    nativeDatePicker(LocalizedStringResource("End Date", bundle: .module), selection: upper, components: components)
                }.accessibilityElement(children: .contain).accessibilityLabel(Text(title))
            }
        }
    }

    private func nativeDatePicker(_ title: LocalizedStringResource, selection: Binding<Date>, components: DatePickerComponents) -> some View {
        Group {
            switch bounds {
            case let bounds?:
                let bounded = Binding(
                    get: { min(max(selection.wrappedValue, bounds.lowerBound), bounds.upperBound) },
                    set: { date, transaction in selection.transaction(transaction).wrappedValue = min(max(date, bounds.lowerBound), bounds.upperBound) })
                DatePicker(selection: bounded, in: bounds, displayedComponents: components) { Text(title) }
            case nil: DatePicker(selection: selection, displayedComponents: components) { Text(title) }
            }
        }.datePickerStyle(.compact).environment(\.calendar, selectionCalendar).environment(\.locale, locale)
    }

    private var calendarBody: some View {
        let month = currentMonth
        let weeks = month.weeks(in: selectionCalendar, referenceToday: resolvedToday, bounds: bounds)
        let weekdays = month.weekdaySymbols(in: selectionCalendar)
        let shape = theme.surfaceShape(.card)

        return VStack(alignment: .leading, spacing: metrics.sectionSpacing ?? theme.spacing.sm) {
            headerBar(month: month)

            Grid(horizontalSpacing: metrics.gridHorizontalSpacing ?? theme.spacing.xxs, verticalSpacing: metrics.gridVerticalSpacing ?? theme.spacing.xxs) {
                GridRow {
                    ForEach(Array(weekdays.enumerated()), id: \.offset) { _, symbol in
                        Text(verbatim: symbol).font(theme.typography.caption2).foregroundStyle(theme.colors.secondary).frame(maxWidth: .infinity, minHeight: metrics.weekdayHeaderMinHeight)
                    }
                }

                ForEach(weeks, id: \.first?.id) { week in GridRow { ForEach(week) { cell in dayButton(cell: cell) } } }
            }.onRovingMoveCommand(axes: [.horizontal, .vertical]) { delta in
                let eligible = weeks.flatMap(\.self).filter(\.isSelectable).map(\.date)
                let anchor = focusedDate ?? eligible.first { calendar.isDate($0, inSameDayAs: initialSelectedDate) } ?? eligible.first
                let next = anchor.flatMap { date in
                    switch delta {
                    case .home: eligible.first
                    case .end: eligible.last
                    case .left: calendar.date(byAdding: .day, value: -1, to: date)
                    case .right: calendar.date(byAdding: .day, value: 1, to: date)
                    case .up: calendar.date(byAdding: .weekOfYear, value: -1, to: date)
                    case .down: calendar.date(byAdding: .weekOfYear, value: 1, to: date)
                    case .pageUp: calendar.date(byAdding: .month, value: -1, to: date)
                    case .pageDown: calendar.date(byAdding: .month, value: 1, to: date)
                    }
                }.map { calendar.startOfDay(for: $0) }
                switch next.flatMap({ isSelectable($0) ? $0 : nil }) {
                case let day?:
                    let target = CalendarMonth(containing: day, calendar: calendar)
                    switch target == month ? nil : target {
                    case let nextMonth?:
                        pendingDayFocus = day
                        displayedMonth = nextMonth
                    case nil: focusedDate = day
                    }
                    return true
                case nil: return false
                }
            }.onKeyPress(.return) {
                switch isEnabled ? focusedDate : nil {
                case let target?:
                    select(day: target)
                    return .handled
                case nil: return .ignored
                }
            }
        }.onChange(of: month) {
            switch pendingDayFocus.take() {
            case let day?: focusedDate = day
            case nil: ()
            }
        }.onChange(of: calendar) {
            pendingDayFocus = nil
            rangeAnchor = nil
            displayedMonth = nil
        }.onChange(of: activeRange) { _, selected in
            let external = lastLocalSelection.take() != selected
            rangeAnchor = external ? nil : rangeAnchor
            displayedMonth = external ? nil : displayedMonth
        }.padding(metrics.contentPadding ?? theme.spacing.sm).surface(.panel, in: shape).motionAnimation(.micro, value: month).accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }

    // --- [SUBVIEWS]

    private func headerBar(month: CalendarMonth) -> some View {
        HStack(spacing: theme.spacing.xs) {
            monthButton(month: month, direction: -1)
            Spacer(minLength: 0)
            Text(verbatim: monthTitle).font(theme.typography.headline).foregroundStyle(theme.colors.primary)
            Spacer(minLength: 0)
            monthButton(month: month, direction: 1)
        }
    }

    private func monthButton(month: CalendarMonth, direction: Int) -> some View {
        let target = month.stepping(byMonths: direction, in: calendar)
        let shape = theme.surfaceShape(.control)
        return Button {
            displayedMonth = target
        } label: {
            Image(systemName: direction < 0 ? "chevron.backward" : "chevron.forward").font(theme.typography.callout).frame(width: metrics.navigationButtonSize, height: metrics.navigationButtonSize)
                .focusVisibleRing(isFocused: focusedHeader == direction, in: shape)
        }.buttonStyle(.plain).focused($focusedHeader, equals: direction).focusEffectDisabled().surface(.control(), in: shape).disabled(!canDisplay(target)).accessibilityLabel(
            direction < 0 ? Text(.previousMonth) : Text(.nextMonth))
    }

    private func canDisplay(_ month: CalendarMonth) -> Bool {
        bounds.map { allowed in
            calendar.dateInterval(of: .month, for: month.firstDate(in: calendar)).map { interval in interval.start <= allowed.upperBound && interval.end > allowed.lowerBound } ?? false
        } ?? true
    }

    private func dayButton(cell: CalendarDayCell) -> some View {
        let position = DateSelectionMath.dayPosition(of: cell.date, in: activeRange, calendar: calendar)
        let isFocused = focusedDate.map { date in calendar.isDate(date, inSameDayAs: cell.date) } ?? false
        let dayNumber = calendar.component(.day, from: cell.date)
        let isEndpoint = position == .single || position == .rangeStart || position == .rangeEnd
        let cellShape = theme.surfaceShape(.control)

        return Button {
            select(day: cell.date)
        } label: {
            Text(dayNumber, format: .number.locale(locale)).frame(maxWidth: .infinity, minHeight: metrics.dayCellMinHeight).font(theme.typography.callout).monospacedDigit().foregroundStyle(
                dayForeground(cell: cell, isEndpoint: isEndpoint)
            ).background {
                switch position {
                case .single, .rangeStart, .rangeEnd: cellShape.fill(theme.colors.accent)
                case .rangeMiddle: Rectangle().fill(theme.colors[.selected])
                case .unselected: EmptyView()
                }
            }.focusVisibleRing(isFocused: isFocused, in: cellShape).hairlineBorder(theme.colors.accent, in: cellShape, widthMultiplier: cell.isToday && !isEndpoint ? metrics.todayBorderMultiplier : 0)
        }.buttonStyle(.plain).disabled(!cell.isSelectable || !isEnabled).focused($focusedDate, equals: cell.date).focusEffectDisabled().accessibilityLabel(
            Text(cell.date, format: dateFormat.month().day().year())
        ).accessibilityAddTraits(position != .unselected ? .isSelected : [])
    }

    private func dayForeground(cell: CalendarDayCell, isEndpoint: Bool) -> SwiftUI.Color {
        switch (cell.isSelectable && isEnabled, isEndpoint, cell.isInDisplayedMonth) {
        case (false, _, _): theme.colors.disabled.swiftUIColor
        case (true, true, _): SwiftUI.Color(theme.colors.foreground(theme.colors.primary, on: theme.colors.accent))
        case (true, false, true): theme.colors.primary.swiftUIColor
        case (true, false, false): theme.colors.muted.swiftUIColor
        }
    }

    private func isSelectable(_ day: Date) -> Bool {
        isEnabled && (bounds.map { range in (calendar.startOfDay(for: range.lowerBound)...calendar.startOfDay(for: range.upperBound)).contains(day) } ?? true)
    }

    private func select(day: Date) {
        let normalized = calendar.startOfDay(for: day)
        switch isSelectable(normalized) ? normalized : nil {
        case let selected?:
            focusedDate = selected
            switch selection {
            case .single(let binding):
                let clockTime = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: binding.wrappedValue)
                let date = calendar.date(bySettingHour: clockTime.hour ?? 0, minute: clockTime.minute ?? 0, second: clockTime.second ?? 0, of: selected)
                let sameDay = date.flatMap { candidate in calendar.isDate(candidate, inSameDayAs: selected) ? candidate.addingTimeInterval(Double(clockTime.nanosecond ?? 0) * 1e-9) : nil } ?? selected
                binding.wrappedValue = bounds.map { limits in min(max(sameDay, limits.lowerBound), limits.upperBound) } ?? sameDay
                rangeAnchor = nil
            case .range(let binding):
                let anchor = rangeAnchor.flatMap { binding.wrappedValue == $0...$0 ? $0 : nil }
                let result = DateSelectionMath.applyRangeTap(selected, anchor: anchor, calendar: calendar)
                binding.wrappedValue = result.range
                rangeAnchor = result.nextAnchor
            }
            lastLocalSelection = activeRange
            let target = CalendarMonth(containing: selected, calendar: calendar)
            pendingDayFocus = target == currentMonth ? nil : selected
            displayedMonth = target
        case nil: ()
        }
    }
}
