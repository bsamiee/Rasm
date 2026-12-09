internal import Algorithms
public import Foundation
public import SwiftUI

// --- [TYPES] ------------------------------------------------------------------------------

private enum CalendarPresentation {
    case inline
    case popover
}

// --- [MODELS] -----------------------------------------------------------------------------

public struct CalendarDayRules: ~Sendable {
    fileprivate let minimum: Date?
    fileprivate let maximum: Date?
    fileprivate let maximumSpan: Int?
    fileprivate let isEnabled: ((Date) -> Bool)?

    public init(
        minimum: Date? = nil,
        maximum: Date? = nil,
        maximumSpan: Int? = nil,
        isEnabled: ((Date) -> Bool)? = nil,
    ) {
        self.minimum = minimum
        self.maximum = maximum
        self.maximumSpan = maximumSpan.map { max(1, $0) }
        self.isEnabled = isEnabled
    }
}

public struct DateRangePreset: Identifiable, ~Sendable {
    public let id: String
    fileprivate let title: Text
    fileprivate let resolve: (Date, Calendar) -> ClosedRange<Date>?

    public init(id: String, title: Text, resolve: @escaping (Date, Calendar) -> ClosedRange<Date>?) {
        self.id = id
        self.title = title
        self.resolve = resolve
    }
}

private struct CalendarBounds {
    let calendar: Calendar
    let minimum: Date?
    let maximum: Date?
    let span: Int?
    let isEnabled: ((Date) -> Bool)?

    init(_ rules: CalendarDayRules, calendar: Calendar) {
        self.calendar = calendar
        let minimum = rules.minimum.flatMap(calendar.civilDay)
        self.minimum = minimum
        maximum = rules.maximum.flatMap(calendar.civilDay).map { max($0, minimum ?? $0) }
        span = rules.maximumSpan
        isEnabled = rules.isEnabled
    }

    // --- [AVAILABILITY]

    func clamp(_ day: Date) -> Date {
        let lower = max(minimum ?? day, day)
        return min(maximum ?? lower, lower)
    }

    func permits(_ day: Date) -> Bool {
        clamp(day) == day && (isEnabled?(day) ?? true)
    }

    // --- [RANGE_SELECTION]

    func endpoints(from anchor: Date?, over days: [Date]) -> [Date: Date] {
        guard let anchor else {
            return Dictionary(uniqueKeysWithValues: days.lazy.filter(permits).map { ($0, $0) })
        }
        let visible = days.lazy.filter { clamp($0) == $0 }
        guard let first = visible.first, let last = visible.last else { return [:] }
        let lower = reach(from: anchor, toward: min(anchor, first), requiring: span == nil && last < anchor ? last : nil)
        let upper = reach(from: anchor, toward: max(anchor, last), requiring: span == nil && anchor < first ? first : nil)
        return Dictionary(
            uniqueKeysWithValues: visible.compactMap { day -> (Date, Date)? in
                let extent = day < anchor ? lower : upper
                let reached = day < anchor ? day >= extent.day : day <= extent.day
                if reached { return (day, day) }
                return extent.capped && (isEnabled?(day) ?? true) ? (day, extent.day) : nil
            }
        )
    }

    func endpoint(_ day: Date, from anchor: Date?) -> Date? {
        guard let anchor, anchor != day else { return permits(day) ? day : nil }
        guard clamp(day) == day, permits(anchor) else { return nil }
        let extent = reach(from: anchor, toward: day, requiring: day)
        return extent.day == day || extent.capped ? extent.day : nil
    }

    private func reach(from anchor: Date, toward limit: Date, requiring required: Date?) -> (day: Date, capped: Bool) {
        guard anchor != limit else { return (anchor, false) }
        if let required, isEnabled?(required) == false { return (anchor, false) }
        if isEnabled == nil, span == nil { return (limit, false) }
        let forward = anchor < limit
        var endpoint = anchor
        for _ in 1..<(span ?? .max) {
            guard endpoint != limit, let next = calendar.adjacentDay(to: endpoint, forward: forward),
                forward ? next <= limit : next >= limit, next == required || (isEnabled?(next) ?? true)
            else { return (endpoint, false) }
            endpoint = next
        }
        return (endpoint, endpoint != limit)
    }

    func preset(_ preset: DateRangePreset, on date: Date) -> ClosedRange<Date>? {
        guard let days = preset.resolve(calendar.startOfDay(for: date), calendar).flatMap(calendar.civilRange) else { return nil }
        let start = max(days.lowerBound, minimum ?? days.lowerBound)
        let end = min(days.upperBound, maximum ?? days.upperBound)
        guard start <= end, endpoint(end, from: start) == end else { return nil }
        return start...end
    }
}

private struct CalendarMonth {
    let interval: DateInterval
    let slots: [Date?]
    let weekdays: [(short: String, full: String)]

    init?(_ date: Date, calendar: Calendar, locale: Locale) {
        var display = calendar
        display.locale = locale
        let symbols = zip(display.veryShortStandaloneWeekdaySymbols, display.standaloneWeekdaySymbols)
            .map { short, full in (short: short, full: full) }
        let weekLength = symbols.count
        guard date.timeIntervalSinceReferenceDate.isFinite,
            let interval = calendar.dateInterval(of: .month, for: date), interval.start < interval.end, weekLength > 0
        else { return nil }
        self.interval = interval
        let firstColumn = (calendar.firstWeekday % weekLength + weekLength - 1) % weekLength
        weekdays = Array(symbols.dropFirst(firstColumn) + symbols.prefix(firstColumn))
        let days = sequence(first: interval.start) { calendar.adjacentDay(to: $0, forward: true) }
        var slots: [Date?] = []
        for day in days.prefix(while: { $0 < interval.end }) {
            let column = calendar.component(.weekday, from: day) - 1
            let gap = (column - firstColumn - slots.count % weekLength + 2 * weekLength) % weekLength
            slots.append(contentsOf: repeatElement(nil, count: gap))
            slots.append(day)
        }
        let padding = (weekLength - slots.count % weekLength) % weekLength
        slots.append(contentsOf: repeatElement(nil, count: max(6 * weekLength - slots.count, padding)))
        self.slots = slots
    }
}

private struct CalendarEnvironment: DynamicProperty {
    @Environment(\.calendar) private var source
    @Environment(\.locale) var locale
    @Environment(\.timeZone) private var timeZone

    var calendar: Calendar {
        var calendar = source
        calendar.timeZone = timeZone
        return calendar
    }

    // --- [FORMATTING]

    var dateFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
    }

    func rangeLabel(_ selection: ClosedRange<Date>?, placeholder: Text) -> Text {
        guard let days = selection.flatMap(calendar.civilRange) else { return placeholder }
        if days.lowerBound == days.upperBound {
            return Text(days.lowerBound, format: dateFormat.day().month().year())
        }
        let style = Date.IntervalFormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: timeZone)
        return Text(verbatim: style.format(days.lowerBound..<days.upperBound))
    }
}

// --- [OPERATIONS] -------------------------------------------------------------------------

extension Calendar {
    fileprivate func civilDay(_ date: Date) -> Date? {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return dateInterval(of: .day, for: date)?.start
    }

    fileprivate func civilRange(_ range: ClosedRange<Date>) -> ClosedRange<Date>? {
        guard let first = civilDay(range.lowerBound), let last = civilDay(range.upperBound), first <= last else { return nil }
        return first...last
    }

    fileprivate func adjacentDay(to day: Date, forward: Bool) -> Date? {
        let neighbor = forward ? dateInterval(of: .day, for: day)?.end : civilDay(day.addingTimeInterval(-1))
        return neighbor.flatMap { (forward ? $0 > day : $0 < day) ? $0 : nil }
    }
}

// --- [COMPOSITION] ------------------------------------------------------------------------

public struct CalendarDays<Detail: View>: View {
    private var dates = CalendarEnvironment()
    @Binding private var month: Date
    private let selection: ClosedRange<Date>?
    private let pendingStart: Date?
    private let rules: CalendarDayRules
    private let onSelect: (Date) -> Void
    private let detail: (Date) -> Detail

    public init(
        month: Binding<Date>,
        selection: ClosedRange<Date>? = nil,
        pendingStart: Date? = nil,
        rules: CalendarDayRules = .init(),
        onSelect: @escaping (Date) -> Void,
        @ViewBuilder detail: @escaping (Date) -> Detail = { _ in EmptyView() },
    ) {
        _month = month
        self.selection = selection
        self.pendingStart = pendingStart
        self.rules = rules
        self.onSelect = onSelect
        self.detail = detail
    }

    // --- [LAYOUT]

    public var body: some View {
        let bounds = CalendarBounds(rules, calendar: dates.calendar)
        let anchor = pendingStart.flatMap(bounds.calendar.civilDay).flatMap { bounds.permits($0) ? $0 : nil }
        CalendarGrid(month: $month, selection: selection, anchor: anchor, bounds: bounds, format: dates.dateFormat, detail: detail) { day in
            guard let endpoint = bounds.endpoint(day, from: anchor) else { return false }
            onSelect(endpoint)
            return true
        }
    }
}

private struct CalendarGrid<Detail: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @FocusState private var gridFocused: Bool
    @State private var cursor: Date?
    @State private var hover: Date?

    @Binding private var month: Date
    private let page: CalendarMonth
    private let bounds: CalendarBounds
    private let available: [Date: Date]
    private let committed: ClosedRange<Date>?
    private let anchor: Date?
    private let format: Date.FormatStyle
    private let presentation: CalendarPresentation
    private let detail: (Date) -> Detail
    private let onSelect: (Date) -> Bool

    init?(
        month: Binding<Date>,
        selection: ClosedRange<Date>?,
        anchor: Date?,
        bounds: CalendarBounds,
        format: Date.FormatStyle,
        presentation: CalendarPresentation = .inline,
        detail: @escaping (Date) -> Detail,
        onSelect: @escaping (Date) -> Bool,
    ) {
        guard let page = CalendarMonth(month.wrappedValue, calendar: bounds.calendar, locale: format.locale) else { return nil }
        _month = month
        self.bounds = bounds
        self.anchor = anchor
        self.format = format
        self.presentation = presentation
        self.detail = detail
        self.onSelect = onSelect
        committed = selection.flatMap(bounds.calendar.civilRange)
        self.page = page
        available = bounds.endpoints(from: anchor, over: page.slots.compactMap(\.self))
    }

    // --- [LAYOUT]

    var body: some View {
        let focused = focusedDay
        let preview = anchor.map { start in
            let end = available[hover ?? (gridFocused ? focused : start)] ?? start
            return min(start, end)...max(start, end)
        }
        let content = VStack(spacing: 8) {
            HStack {
                monthButton(.backward)
                Spacer()
                Text(page.interval.start, format: format.month(.wide).year())
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                monthButton(.forward)
            }
            Grid(horizontalSpacing: 0, verticalSpacing: 3) {
                GridRow {
                    ForEach(page.weekdays.enumerated(), id: \.offset) { _, symbol in
                        Text(verbatim: symbol.short)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text(verbatim: symbol.full))
                    }
                }
                ForEach(page.slots.chunks(ofCount: page.weekdays.count).enumerated(), id: \.offset) { _, week in
                    GridRow {
                        ForEach(week.enumerated(), id: \.offset) { _, day in
                            if let day {
                                cell(day, focused: gridFocused && day == focused, band: preview ?? committed, preview: preview != nil)
                                    .id(day)
                            } else {
                                Color.clear.frame(width: 32, height: 28).accessibilityHidden(true)
                            }
                        }
                    }
                }
            }
            .focusable(isEnabled)
            .focused($gridFocused)
            .focusEffectDisabled()
            .onKeyPress { keyPress($0, from: focused) }
            .onChange(of: month) { hover = nil }
        }
        .fixedSize()
        if presentation == .popover {
            content.defaultFocus($gridFocused, true)
        } else {
            content
        }
    }

    private func monthButton(_ direction: Calendar.SearchDirection) -> some View {
        let forward = direction == .forward
        let edge = forward ? page.interval.end : page.interval.start.addingTimeInterval(-1)
        let next = bounds.calendar.dateInterval(of: .month, for: edge).flatMap { interval -> DateInterval? in
            let available = forward ? interval.start <= (bounds.maximum ?? interval.start) : (bounds.minimum ?? interval.start) < interval.end
            return available ? interval : nil
        }
        let title: LocalizedStringResource = forward ? .nextMonth : .previousMonth
        return Button(title, systemImage: forward ? "chevron.forward" : "chevron.backward") {
            if let next { month = next.start }
        }
        .labelStyle(.iconOnly)
        .disabled(next == nil)
    }

    private func cell(_ day: Date, focused: Bool, band: ClosedRange<Date>?, preview: Bool) -> some View {
        let active = available[day] != nil
        let today = bounds.calendar.isDateInToday(day)
        let selected = committed?.contains(day) == true
        let fill: Color = band?.contains(day) == true ? Color.accentColor.opacity(preview ? 0.11 : 0.21) : .clear
        let border: Color = focused ? .accentColor : .clear
        let spoken = day.formatted(format.weekday(.wide).month(.wide).day().year())
        let spokenLabel: Text = today ? Text("Today, \(spoken)", bundle: .module) : Text(verbatim: spoken)
        let traits: AccessibilityTraits = selected ? .isSelected : []
        let button = Button {
            _ = activate(day)
        } label: {
            VStack(spacing: 1) {
                Text(day, format: format.day())
                    .font(.body.monospacedDigit())
                    .fontWeight(today ? .bold : .regular)
                    .accessibilityLabel(spokenLabel)
                detail(day)
            }
            .frame(minWidth: 32, minHeight: 28)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .background(fill)
        return
            button
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(border, lineWidth: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .accessibilityAddTraits(traits)
            .disabled(!active)
            .onHover { (inside: Bool) in
                if inside, active {
                    hover = day
                } else if hover == day {
                    hover = nil
                }
            }
    }

    // --- [NAVIGATION]

    private var focusedDay: Date {
        let preferred = cursor ?? committed?.upperBound ?? .now
        if let day = bounds.calendar.civilDay(preferred), day >= page.interval.start, day < page.interval.end,
            cursor != nil || available[day] != nil
        {
            return day
        }
        return available.keys.min() ?? page.interval.start
    }

    private func activate(_ day: Date) -> Bool {
        guard isEnabled, available[day] != nil, onSelect(day) else { return false }
        cursor = day
        gridFocused = true
        return true
    }

    private func keyPress(_ press: KeyPress, from day: Date) -> KeyPress.Result {
        guard isEnabled, press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
        if press.key == .space || (presentation == .popover && press.key == .return) {
            guard available[day] != nil else { return .ignored }
            return press.phase != .down || activate(day) ? .handled : .ignored
        }
        let calendar = bounds.calendar
        let step: Calendar.Component = press.modifiers.contains(.shift) ? .year : .month
        let destination: Date? =
            switch press.key {
                case .leftArrow, .rightArrow:
                    calendar.adjacentDay(to: day, forward: (press.key == .rightArrow) == (direction == .leftToRight))
                case .upArrow: calendar.date(byAdding: .weekOfYear, value: -1, to: day)
                case .downArrow: calendar.date(byAdding: .weekOfYear, value: 1, to: day)
                case .pageUp: calendar.date(byAdding: step, value: -1, to: day)
                case .pageDown: calendar.date(byAdding: step, value: 1, to: day)
                case .home: calendar.dateInterval(of: .weekOfYear, for: day)?.start
                case .end: calendar.dateInterval(of: .weekOfYear, for: day)?.end.addingTimeInterval(-1)
                default: nil
            }
        guard let next = destination.flatMap(calendar.civilDay).map(bounds.clamp) else { return .ignored }
        cursor = next
        if next < page.interval.start || next >= page.interval.end { month = next }
        hover = nil
        return .handled
    }
}

public struct DateRangeCalendar: View {
    private var dates = CalendarEnvironment()
    @Binding private var selection: ClosedRange<Date>?
    @Binding private var month: Date
    @State private var draft: (day: Date, base: ClosedRange<Date>?, calendar: Calendar)?
    private let rules: CalendarDayRules
    private let presets: [DateRangePreset]
    private let presentation: CalendarPresentation
    private let onCommit: () -> Void

    public init(
        selection: Binding<ClosedRange<Date>?>,
        month: Binding<Date>,
        presets: [DateRangePreset] = [],
        rules: CalendarDayRules = .init(),
        onCommit: @escaping () -> Void = {},
    ) {
        self.init(selection: selection, month: month, presets: presets, rules: rules, presentation: .inline, onCommit: onCommit)
    }

    fileprivate init(
        selection: Binding<ClosedRange<Date>?>,
        month: Binding<Date>,
        presets: [DateRangePreset],
        rules: CalendarDayRules,
        presentation: CalendarPresentation,
        onCommit: @escaping () -> Void,
    ) {
        _selection = selection
        _month = month
        self.presets = presets
        self.rules = rules
        self.presentation = presentation
        self.onCommit = onCommit
    }

    // --- [SELECTION]

    public var body: some View {
        let calendar = dates.calendar
        let bounds = CalendarBounds(rules, calendar: calendar)
        let base = selection
        let anchor = pending(in: bounds)
        VStack(alignment: .leading, spacing: 10) {
            if !presets.isEmpty {
                let now = Date.now
                let committed = base.flatMap(calendar.civilRange)
                Menu {
                    ForEach(presets) { preset in
                        let range = bounds.preset(preset, on: now)
                        Button {
                            guard let current = bounds.preset(preset, on: .now), selection == base else { return }
                            month = current.upperBound
                            if selection == base { commit(current) }
                        } label: {
                            if let range, anchor == nil, range == committed {
                                Label {
                                    preset.title
                                } icon: {
                                    Image(systemName: "checkmark")
                                }
                            } else {
                                preset.title
                            }
                        }
                        .disabled(range == nil)
                    }
                } label: {
                    Text("Date ranges", bundle: .module)
                }
            }
            CalendarGrid(
                month: $month,
                selection: base,
                anchor: anchor,
                bounds: bounds,
                format: dates.dateFormat,
                presentation: presentation,
                detail: { _ in EmptyView() },
            ) { day in
                guard let endpoint = bounds.endpoint(day, from: anchor), anchor == pending(in: bounds), selection == base
                else { return false }
                if let anchor {
                    commit(min(anchor, endpoint)...max(anchor, endpoint))
                } else {
                    draft = (endpoint, base, calendar)
                }
                return true
            }
            HStack {
                anchor == nil
                    ? dates.rangeLabel(base, placeholder: Text("Select a start date", bundle: .module))
                    : Text("Select an end date", bundle: .module)
                Spacer()
                Button {
                    if selection == base { commit(nil) }
                } label: {
                    Text("Clear", bundle: .module)
                }
                .disabled(base == nil && anchor == nil)
            }
            .font(.caption)
        }
        .fixedSize()
        .onKeyPress(.escape, phases: .down) { press in
            guard press.modifiers.isEmpty, anchor != nil else { return .ignored }
            draft = nil
            return .handled
        }
        .onChange(of: draft != nil && anchor == nil) { _, invalid in
            if invalid, pending(in: bounds) == nil { draft = nil }
        }
    }

    private func pending(in bounds: CalendarBounds) -> Date? {
        guard let draft, draft.base == selection, draft.calendar == bounds.calendar, bounds.permits(draft.day) else { return nil }
        return draft.day
    }

    private func commit(_ range: ClosedRange<Date>?) {
        draft = nil
        selection = range
        onCommit()
    }
}

public struct DateRangePicker: View {
    private var dates = CalendarEnvironment()
    @Binding private var selection: ClosedRange<Date>?
    @State private var month = Date()
    @State private var presented = false
    private let title: LocalizedStringResource
    private let presets: [DateRangePreset]
    private let rules: CalendarDayRules

    public init(
        _ title: LocalizedStringResource,
        selection: Binding<ClosedRange<Date>?>,
        presets: [DateRangePreset] = [],
        rules: CalendarDayRules = .init(),
    ) {
        self.title = title
        _selection = selection
        self.presets = presets
        self.rules = rules
    }

    // --- [PRESENTATION]

    public var body: some View {
        let value = dates.rangeLabel(selection, placeholder: Text("Select dates", bundle: .module))
        LabeledContent(title) {
            Button {
                let calendar = dates.calendar
                let bounds = CalendarBounds(rules, calendar: calendar)
                let opening = selection.map(\.upperBound).flatMap(calendar.civilDay) ?? calendar.startOfDay(for: .now)
                month = bounds.clamp(opening)
                presented = true
            } label: {
                value
            }
            .accessibilityLabel(Text(title))
            .accessibilityValue(value)
            .popover(isPresented: $presented, arrowEdge: .bottom) {
                DateRangeCalendar(selection: $selection, month: $month, presets: presets, rules: rules, presentation: .popover) {
                    presented = false
                }
                .padding()
            }
        }
    }
}
