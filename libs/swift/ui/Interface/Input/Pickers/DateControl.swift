internal import Algorithms
internal import Appearance
public import CasePaths
public import Foundation
internal import Interaction
internal import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable
public enum DateSelection: ~Sendable {
    case single(Binding<Date>)
    case range(Binding<ClosedRange<Date>>)
}

public enum DateDayPosition: Hashable, CaseIterable, Sendable {
    case unselected
    case single
    case rangeStart
    case rangeMiddle
    case rangeEnd
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CalendarDayCell: Identifiable, Equatable, Hashable, Sendable {
    public let date: Date
    public let isInDisplayedMonth: Bool
    public let isToday: Bool
    public let isSelectable: Bool

    public var id: Date { date }

    public init(
        date: Date,
        isInDisplayedMonth: Bool,
        isToday: Bool,
        isSelectable: Bool,
    ) {
        self.date = date
        self.isInDisplayedMonth = isInDisplayedMonth
        self.isToday = isToday
        self.isSelectable = isSelectable
    }
}

public struct CalendarMonth: Equatable, Hashable, Sendable {
    public let year: Int
    public let month: Int
    public let era: Int?
    public let isLeapMonth: Bool?

    public init(year: Int, month: Int, era: Int? = nil, isLeapMonth: Bool? = nil, calendar: Calendar = Calendar(identifier: .gregorian)) {
        self.year = year
        let range = calendar.maximumRange(of: .month) ?? 1..<13
        self.month = min(max(month, range.lowerBound), range.upperBound - 1)
        self.era = era
        self.isLeapMonth = isLeapMonth
    }

    public init(containing date: Date, calendar: Calendar) {
        let components = calendar.dateComponents([.era, .year, .month], from: date)
        self.init(
            year: components.year ?? 1,
            month: components.month ?? 1,
            era: calendar.identifier == .gregorian && components.era == 1 ? nil : components.era,
            isLeapMonth: components.isLeapMonth == true ? true : nil,
            calendar: calendar,
        )
    }

    public func firstDate(in calendar: Calendar) -> Date {
        var components = DateComponents(era: era, year: year, month: month, day: 1)
        components.isLeapMonth = isLeapMonth
        let date = calendar.date(from: components) ?? Date(timeIntervalSinceReferenceDate: 0)
        return calendar.dateInterval(of: .month, for: date)?.start ?? date
    }

    public func stepping(byMonths offset: Int, in calendar: Calendar) -> Self {
        let base = firstDate(in: calendar)
        let shifted = calendar.date(byAdding: .month, value: offset, to: base) ?? base
        return Self(containing: shifted, calendar: calendar)
    }

    public func weekdaySymbols(in calendar: Calendar) -> [String] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        guard !symbols.isEmpty else { return [] }
        let start = max(0, (calendar.firstWeekday - 1) % symbols.count)
        return Array(symbols[start...]) + Array(symbols[..<start])
    }

    public func weeks(
        in calendar: Calendar,
        referenceToday: Date,
        bounds: ClosedRange<Date>? = nil,
    ) -> [[CalendarDayCell]] {
        let monthStart = calendar.startOfDay(for: firstDate(in: calendar))
        let dayCount = calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 30
        let firstWeekday = calendar.component(.weekday, from: monthStart)
        let leadingOffset = (firstWeekday - calendar.firstWeekday + 7) % 7
        let totalSlots = ((leadingOffset + dayCount + 6) / 7) * 7
        let gridStart = calendar.date(byAdding: .day, value: -leadingOffset, to: monthStart) ?? monthStart
        let todayStart = calendar.startOfDay(for: referenceToday)
        let normalizedBounds = bounds.map { range in
            calendar.startOfDay(for: range.lowerBound)...calendar.startOfDay(for: range.upperBound)
        }

        let days: [CalendarDayCell] = (0..<totalSlots).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: gridStart) else { return nil }
            let dayStart = calendar.startOfDay(for: date)
            let inMonth = calendar.isDate(dayStart, equalTo: monthStart, toGranularity: .month)
            let selectable = normalizedBounds.map { allowed in allowed.contains(dayStart) } ?? true
            return CalendarDayCell(
                date: dayStart,
                isInDisplayedMonth: inMonth,
                isToday: calendar.isDate(dayStart, inSameDayAs: todayStart),
                isSelectable: selectable,
            )
        }
        return days.chunks(ofCount: 7).map(Array.init)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum DateSelectionMath: Sendable {
    public static func dayPosition(
        of date: Date,
        in selection: ClosedRange<Date>,
        calendar: Calendar,
    ) -> DateDayPosition {
        let day = calendar.startOfDay(for: date)
        let lower = calendar.startOfDay(for: selection.lowerBound)
        let upper = calendar.startOfDay(for: selection.upperBound)
        guard day >= lower, day <= upper else { return .unselected }
        return switch (calendar.isDate(day, inSameDayAs: lower), calendar.isDate(day, inSameDayAs: upper)) {
            case (true, true): .single
            case (true, false): .rangeStart
            case (false, true): .rangeEnd
            case (false, false): .rangeMiddle
        }
    }

    public static func applyRangeTap(
        _ tappedDay: Date,
        anchor: Date?,
        calendar: Calendar,
    ) -> (range: ClosedRange<Date>, nextAnchor: Date?) {
        let normalized = calendar.startOfDay(for: tappedDay)
        guard let anchor else {
            return (normalized...normalized, normalized)
        }
        let start = calendar.startOfDay(for: anchor)
        return start <= normalized ? (start...normalized, nil) : (normalized...start, nil)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct DateControl: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    private let selection: DateSelection
    private let bounds: ClosedRange<Date>?
    private let referenceToday: Date

    @Environment(\.theme) private var theme
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var displayedMonth: CalendarMonth?
    @State private var rangeAnchor: Date?
    @FocusState private var focusedDate: Date?
    @FocusState private var focusedHeader: Int?

    public init(
        _ title: LocalizedStringResource,
        selection: DateSelection,
        in bounds: ClosedRange<Date>? = nil,
        referenceToday: Date = Date(),
    ) {
        self.title = title
        self.selection = selection
        self.bounds = bounds
        self.referenceToday = referenceToday
    }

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
            case .range(let binding):
                return binding.wrappedValue
        }
    }

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }

    private var monthTitle: String {
        currentMonth.firstDate(in: calendar).formatted(dateFormat.month(.wide).year())
    }

    private var selectionCalendar: Calendar {
        var localized = calendar
        let firstWeekday = calendar.firstWeekday
        localized.locale = locale
        localized.firstWeekday = firstWeekday
        return localized
    }

    // --- [BODY]

    public var body: some View {
        let month = currentMonth
        let weeks = month.weeks(in: calendar, referenceToday: referenceToday, bounds: bounds)
        let weekdays = month.weekdaySymbols(in: selectionCalendar)
        let shape = theme.radii.concentricShape(tier: .card)

        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            headerBar(month: month)

            Grid(horizontalSpacing: 2, verticalSpacing: 2) {
                GridRow {
                    ForEach(Array(weekdays.enumerated()), id: \.offset) { _, symbol in
                        Text(verbatim: symbol)
                            .font(theme.typography.caption2)
                            .foregroundStyle(theme.colors.secondary)
                            .frame(maxWidth: .infinity, minHeight: 20)
                    }
                }

                ForEach(weeks, id: \.first?.id) { week in
                    GridRow {
                        ForEach(week) { cell in
                            dayButton(cell: cell)
                        }
                    }
                }
            }
            .onRovingMoveCommand(axes: [.horizontal, .vertical]) { delta in
                let eligible = weeks.flatMap(\.self).filter(\.isSelectable).map(\.date)
                let anchor = focusedDate ?? eligible.first(where: { calendar.isDate($0, inSameDayAs: initialSelectedDate) })
                let next =
                    switch delta {
                        case .home: eligible.first
                        case .end: eligible.last
                        case .left: RovingFocus.step(in: eligible, current: anchor, offset: -1)
                        case .right: RovingFocus.step(in: eligible, current: anchor, offset: 1)
                        case .up: RovingFocus.step(in: eligible, current: anchor, offset: -7)
                        case .down: RovingFocus.step(in: eligible, current: anchor, offset: 7)
                        case .pageUp(let count): RovingFocus.step(in: eligible, current: anchor, offset: -7 * count)
                        case .pageDown(let count): RovingFocus.step(in: eligible, current: anchor, offset: 7 * count)
                    }
                guard let next, eligible.contains(next) else { return false }
                focusedDate = next
                return true
            }
            .onKeyPress(.return) {
                guard isEnabled, let target = focusedDate else { return .ignored }
                select(day: target)
                return .handled
            }
        }
        .padding(theme.spacing.sm)
        .surface(.panel, in: shape)
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: month)
        .trackFocusModality()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    // --- [SUBVIEWS]

    private func headerBar(month: CalendarMonth) -> some View {
        HStack(spacing: theme.spacing.xs) {
            monthButton(month: month, direction: -1)
            Spacer(minLength: 0)
            Text(verbatim: monthTitle)
                .font(theme.typography.headline)
                .foregroundStyle(theme.colors.primary)
            Spacer(minLength: 0)
            monthButton(month: month, direction: 1)
        }
    }

    private func monthButton(month: CalendarMonth, direction: Int) -> some View {
        let target = month.stepping(byMonths: direction, in: calendar)
        let shape = theme.radii.concentricShape(tier: .control)
        return Button {
            displayedMonth = target
        } label: {
            Image(systemName: direction < 0 ? "chevron.backward" : "chevron.forward")
                .font(theme.typography.callout)
                .frame(width: 24, height: 24)
                .focusVisibleRing(isFocused: focusedHeader == direction)
        }
        .buttonStyle(.plain)
        .focused($focusedHeader, equals: direction)
        .focusEffectDisabled()
        .surface(.control(), in: shape)
        .disabled(!canDisplay(target))
        .accessibilityLabel(direction < 0 ? Text(.previousMonth) : Text(.nextMonth))
    }

    private func canDisplay(_ month: CalendarMonth) -> Bool {
        bounds.map { allowed in
            let day = month.firstDate(in: calendar)
            guard let interval = calendar.dateInterval(of: .month, for: day) else { return false }
            return interval.start <= allowed.upperBound && interval.end > allowed.lowerBound
        } ?? true
    }

    private func dayButton(cell: CalendarDayCell) -> some View {
        let position = DateSelectionMath.dayPosition(of: cell.date, in: activeRange, calendar: calendar)
        let isFocused = focusedDate.map { date in calendar.isDate(date, inSameDayAs: cell.date) } ?? false
        let dayNumber = calendar.component(.day, from: cell.date)
        let isEndpoint = position == .single || position == .rangeStart || position == .rangeEnd
        let cellShape = theme.radii.concentricShape(tier: .control)

        return Button {
            select(day: cell.date)
        } label: {
            Text(dayNumber, format: .number)
                .font(theme.typography.callout)
                .monospacedDigit()
                .foregroundStyle(dayForeground(cell: cell, isEndpoint: isEndpoint))
                .frame(maxWidth: .infinity, minHeight: 28)
                .background {
                    switch position {
                        case .single, .rangeStart, .rangeEnd:
                            cellShape.fill(theme.colors.accent)
                        case .rangeMiddle:
                            Rectangle().fill(theme.colors[.selected])
                        case .unselected:
                            EmptyView()
                    }
                }
                .focusVisibleRing(isFocused: isFocused)
                .hairlineBorder(
                    theme.colors.accent,
                    in: cellShape,
                    widthMultiplier: cell.isToday && !isEndpoint ? 1.5 : 0,
                )
        }
        .buttonStyle(.plain)
        .disabled(!cell.isSelectable || !isEnabled)
        .focused($focusedDate, equals: cell.date)
        .focusEffectDisabled()
        .accessibilityLabel(Text(cell.date, format: dateFormat.month().day().year()))
        .accessibilityAddTraits(position != .unselected ? .isSelected : [])
    }

    private func dayForeground(cell: CalendarDayCell, isEndpoint: Bool) -> SwiftUI.Color {
        switch (cell.isSelectable && isEnabled, isEndpoint, cell.isInDisplayedMonth) {
            case (false, _, _): theme.colors.disabled.swiftUIColor
            case (true, true, _): SwiftUI.Color(theme.colors.foreground(theme.colors.primary, on: theme.colors.accent))
            case (true, false, true): theme.colors.primary.swiftUIColor
            case (true, false, false): theme.colors.muted.swiftUIColor
        }
    }

    private func select(day: Date) {
        let normalized = calendar.startOfDay(for: day)
        guard isEnabled, bounds.map({ allowed in (calendar.startOfDay(for: allowed.lowerBound)...calendar.startOfDay(for: allowed.upperBound)).contains(normalized) }) ?? true else { return }
        focusedDate = normalized
        switch selection {
            case .single(let binding):
                binding.wrappedValue = normalized
                rangeAnchor = nil
            case .range(let binding):
                let result = DateSelectionMath.applyRangeTap(normalized, anchor: rangeAnchor, calendar: calendar)
                binding.wrappedValue = result.range
                rangeAnchor = result.nextAnchor
        }
        displayedMonth = CalendarMonth(containing: normalized, calendar: calendar)
    }
}
