internal import CasePaths
internal import CasePathsCore
internal import Color
public import CoreFoundation
public import Foundation
public import IdentifiedCollections
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FilterBarMetrics: Equatable, Sendable {
    public var spacing: CGFloat? = nil
    public var editorMinWidth: CGFloat = 260
    public var searchableOptionCount: Int = 7
    public var arrowEdge: Edge? = nil
    public var relativePeriod: DatePeriod = .trailing(7, .day)
}

public struct FilterBar<Record, FieldID: Hashable & Sendable>: View {
    @Binding private var query: FilterQuery<FieldID>

    private let fields: IdentifiedArrayOf<FilterField<Record, FieldID>>
    private let isSearchable: Bool
    private let prompt: LocalizedStringResource?
    private let recents: Binding<RecentSearches>?

    @Environment(\.theme) private var theme
    @Environment(\.today) private var today
    @Environment(\.locale) private var locale
    @Environment(\.displayedCalendar) private var calendar

    @State private var editing: FilterQuery<FieldID>.Criterion.ID?

    public init(
        query: Binding<FilterQuery<FieldID>>, fields: [FilterField<Record, FieldID>], isSearchable: Bool = true, prompt: LocalizedStringResource? = nil, recents: Binding<RecentSearches>? = nil
    ) {
        (_query, self.isSearchable, self.prompt, self.recents) = (query, isSearchable, prompt, recents)
        self.fields = IdentifiedArray(fields, uniquingIDsWith: { first, _ in first })
    }

    public var body: some View {
        let spacing = theme.filterBar.spacing ?? theme.spacing.xs
        VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: spacing) {
                isSearchable ? SearchField(prompt, text: $query.searchText, recents: recents).environment(\.fieldChrome, theme.field.compactChrome) : nil
                fields.isEmpty ? nil : addMenu
                query.criteria.count > 1
                    ? Picker(selection: $query.conjunction) {
                        Text(.matchAll).tag(FilterQuery<FieldID>.Conjunction.all)
                        Text(.matchAny).tag(FilterQuery<FieldID>.Conjunction.any)
                    } label: {
                        Text(.conditions)
                    }.pickerStyle(.menu).labelsHidden().fixedSize() : nil
                query.isEmpty ? nil : Button(LocalizedStringResource.clear) { query.clear() }.buttonStyle(.borderless)
            }
            query.criteria.isEmpty ? nil : FlowLayout(spacing: spacing, lineSpacing: spacing) { ForEach(query.criteria) { criterion in pill($query[criterion], in: fields[id: criterion.fieldID]) } }
        }.onChange(of: editing) { closed, _ in query.criteria.removeAll { $0.id == closed && $0.condition.admitsAll && !$0.isLocked && fields.ids.contains($0.fieldID) } }.onChange(of: fields.ids) {
            _, offered in editing = editing.flatMap { id in query.criteria[id: id].map { offered.contains($0.fieldID) } == true ? id : nil }
        }.motionAnimation(.micro, value: query.criteria.ids)
    }

    private var addMenu: some View {
        Menu {
            ForEach(fields) { field in
                Button {
                    let held = query.criteria.first { $0.fieldID == field.id && $0.condition.choice != nil }
                    let criterion = held ?? FilterQuery<FieldID>.Criterion(fieldID: field.id, condition: field.kind.condition(on: today ?? .now))
                    query.criteria.updateOrAppend(criterion)
                    editing = criterion.id
                } label: {
                    Label {
                        Text(field.title)
                    } icon: {
                        field.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
                    }
                }
            }
        } label: {
            Label(LocalizedStringResource.addFilter, systemImage: "line.3.horizontal.decrease.circle")
        }.menuStyle(.button).buttonStyle(.surface).fixedSize()
    }

    private func pill(_ criterion: Binding<FilterQuery<FieldID>.Criterion>, in field: FilterField<Record, FieldID>?) -> some View {
        let value = criterion.wrappedValue
        let summary = value.condition.summary(of: field.map { Text($0.title) } ?? Text(.unavailableFilter), options: field?.kind.options(in: locale) ?? [], calendar: calendar)
        let (tone, appearance): (SolvedColorScheme.Role, BadgeAppearance) = value.isEnabled ? (.accent, .subtle) : (.secondary, .outline)
        let locked = Text("This filter cannot be removed.", bundle: .module)
        return HStack(spacing: theme.spacing.xxs) {
            Button {
                editing = value.id
            } label: {
                Badge(summary, tone: tone, appearance: appearance, isSelected: value.isEnabled, leading: { field?.systemImage.map { Image(systemName: $0).accessibilityHidden(true) } })
            }.buttonStyle(.plain).contentShape(.focusEffect, theme.surfaceShape(.pill)).accessibilityHint(Text(.editFilter)).disabled(field == nil)
            Group {
                if value.isLocked {
                    Image(systemName: "lock.fill").accessibilityLabel(locked).help(locked)
                } else {
                    IconButton(Text("Remove \(summary)", bundle: .module), systemImage: "xmark") { query.criteria.remove(id: value.id) }
                }
            }.imageScale(.small).foregroundStyle(.theme(.muted))
        }.popover(isPresented: $editing[equals: value.id], arrowEdge: theme.filterBar.arrowEdge) {
            field.map { field in
                VStack(alignment: .leading, spacing: theme.spacing.sm) {
                    Toggle(isOn: criterion.isEnabled) { Text(field.title).textRole(.headline).frame(maxWidth: .infinity, alignment: .leading) }.toggleStyle(.switch).disabled(value.isLocked)
                    FilterEditor(field.title, condition: criterion.condition, kind: field.kind, isLocked: value.isLocked)
                }.frame(minWidth: theme.filterBar.editorMinWidth).padding(theme.spacing.sm)
            }
        }
    }
}

public struct FilterEditor: View {
    private let title: LocalizedStringResource

    @Binding private var condition: FilterCondition

    private let kind: FilterCondition.Kind
    private let isLocked: Bool

    @Environment(\.theme) private var theme
    @Environment(\.today) private var today
    @Environment(\.locale) private var locale
    @Environment(\.displayedCalendar) private var calendar

    public init(_ title: LocalizedStringResource, condition: Binding<FilterCondition>, kind: FilterCondition.Kind, isLocked: Bool = false) {
        (self.title, _condition, self.kind, self.isLocked) = (title, condition, kind, isLocked)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) { controls }.environment(\.fieldChrome, theme.field.compactChrome).environment(\.calendar, calendar).accessibilityElement(
            children: .contain
        ).accessibilityLabel(Text(title))
    }

    @ContentBuilder private var controls: some View {
        switch kind {
        case .text: $condition[case: \.text].map { text($0) }
        case .number(let bounds): $condition[case: \.number].map { number($0, in: bounds) }
        case .date(let bounds):
            Picker(selection: Binding(get: { condition.period != nil }, set: relate)) {
                Text(.onACalendar).tag(false)
                Text(.relativeToToday).tag(true)
            } label: {
                Text(.dates)
            }.pickerStyle(.segmented).labelsHidden().disabled(isLocked)
            $condition[case: \.date].map { date($0, in: bounds) }
            $condition[case: \.period].map { period($0) }
        case .choice(let options): $condition[case: \.choice].map { choice($0, among: options) }
        case .flag:
            $condition[case: \.flag].map { expected in Toggle(isOn: expected) { Text(expected.wrappedValue ? "True" : "False", bundle: .module) }.toggleStyle(.switch).accessibilityLabel(Text(title)) }
        }
    }

    private func relate(isRelative: Bool) {
        let isDated = condition.date != nil || condition.period != nil
        $condition.commit(!isDated ? condition : isRelative ? .period(theme.filterBar.relativePeriod) : kind.condition(on: today ?? .now))
    }

    private func relation<Relation: Hashable>(_ selection: Binding<Relation>, among relations: [Relation], label: @escaping (Relation) -> LocalizedStringResource) -> some View {
        Picker(selection: selection) {
            ForEach(relations, id: \.self) { Text(label($0)) }
        } label: {
            Text(.comparison)
        }.labelsHidden().disabled(isLocked)
    }

    @ContentBuilder private func text(_ condition: Binding<FilterCondition.Match>) -> some View {
        relation(condition.relation, among: FilterCondition.Match.Relation.allCases, label: \.label)
        condition.wrappedValue.relation == .isEmpty ? nil : TextField(text: condition.text, prompt: Text(.value)) { Text(title) }.textFieldStyle(.framed)
    }

    @ContentBuilder private func number(_ condition: Binding<FilterCondition.Comparison<Double>>, in bounds: ClosedRange<Double>?) -> some View {
        relation(condition.relation, among: FilterRelation.allCases, label: \.label)
        let scale = bounds.map { NumericScale(in: $0) } ?? NumericScale()
        HStack {
            NumberField(title, value: condition.value, scale: scale)
            condition.wrappedValue.relation == .between ? NumberField(LocalizedStringResource.upperBound, value: condition.upperValue, scale: scale) : nil
        }
    }

    @ContentBuilder private func date(_ condition: Binding<FilterCondition.Comparison<Date>>, in bounds: ClosedRange<Date>?) -> some View {
        let bounds = bounds ?? Date.distantPast...Date.distantFuture
        relation(condition.relation, among: FilterRelation.allCases, label: \.dateLabel)
        DatePicker(title, selection: condition.value, in: bounds, displayedComponents: .date)
        condition.wrappedValue.relation == .between ? DatePicker(LocalizedStringResource.endDate, selection: condition.upperValue, in: bounds, displayedComponents: .date) : nil
    }

    @ContentBuilder private func period(_ condition: Binding<DatePeriod>) -> some View {
        let fixed = DatePeriod.Unit.allCases.flatMap { [DatePeriod.current($0), .previous($0)] }
        let period = condition.wrappedValue
        Picker(selection: condition) {
            ForEach(fixed, id: \.self) { Text($0.label) }
            let fallback = theme.filterBar.relativePeriod
            Text(.theLast).tag(DatePeriod.trailing(period.trailing?.count ?? fallback.count, period.trailing?.unit ?? fallback.unit))
        } label: {
            Text(title)
        }.labelsHidden()
        period.trailing == nil
            ? nil
            : HStack {
                NumberField(LocalizedStringResource.value, value: condition.count.real, scale: NumericScale(in: 1 ... .infinity, step: 1))
                Picker(selection: condition.unit) {
                    ForEach(DatePeriod.Unit.allCases, id: \.self) { Text($0.label(count: period.count)) }
                } label: {
                    Text(.unit)
                }.labelsHidden()
            }
    }

    @ContentBuilder private func choice(_ condition: Binding<FilterCondition.Choice>, among options: [FilterCondition.Choice.Option]) -> some View {
        relation(condition.excludes, among: [false, true], label: \.exclusionLabel)
        SearchPicker(title, options, children: \.children, selection: condition.options) { option in
            PickerOption(option.title.resolved(in: locale), subtitle: option.subtitle?.resolved(in: locale), keywords: option.keywords, icon: option.icon, isDisabled: option.isDisabled)
        }.searchPickerStyle(.inline(isSearchable: options.count >= theme.filterBar.searchableOptionCount))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilterCondition {
    fileprivate func summary(of title: Text, options: [(id: String, title: String)], calendar: Calendar) -> Text {
        let day = Date.FormatStyle(locale: calendar.locale ?? .current, calendar: calendar, timeZone: calendar.timeZone).day().month().year()
        let (relation, value): (LocalizedStringResource, Text?) =
            switch self {
            case .text(let text): (text.relation.label, text.relation == .isEmpty || text.text.isEmpty ? nil : Text(verbatim: text.text))
            case .number(let number): (number.relation.label, number.summary { Text($0, format: .number) })
            case .date(let date): (date.relation.dateLabel, date.summary { Text($0, format: day) })
            case .period(let period): (period.label, period.trailing.map { Text($0.unit.label(count: $0.count)) })
            case .choice(let choice): (choice.excludes.exclusionLabel, choice.options.isEmpty ? nil : Text(options.filter { choice.options.contains($0.id) }.map(\.title), format: .list(type: .or)))
            case .flag(let expected): (false.exclusionLabel, Text(expected ? "True" : "False", bundle: .module))
            }
        return value.map { Text("\(title) \(Text(relation)) \($0)", bundle: .module) } ?? Text("\(title) \(Text(relation))", bundle: .module)
    }
}

extension FilterCondition.Comparison { fileprivate func summary(_ text: (Value) -> Text) -> Text { relation == .between ? Text("\(text(value))–\(text(upperValue))", bundle: .module) : text(value) } }

extension FilterCondition.Kind {
    fileprivate func options(in locale: Locale) -> [(id: String, title: String)] {
        switch self {
        case .choice(let options): Outline(options, children: \.children).rows.filter { !$0.isBranch }.map { ($0.id, $0.item.title.resolved(in: locale)) }
        case .text, .number, .date, .flag: []
        }
    }
}

extension FilterCondition.Match.Relation {
    fileprivate var label: LocalizedStringResource {
        switch self {
        case .contains: LocalizedStringResource("contains", bundle: .module)
        case .doesNotContain: LocalizedStringResource("does not contain", bundle: .module)
        case .equals: LocalizedStringResource("is", bundle: .module)
        case .startsWith: LocalizedStringResource("starts with", bundle: .module)
        case .endsWith: LocalizedStringResource("ends with", bundle: .module)
        case .isEmpty: LocalizedStringResource("is empty", bundle: .module)
        }
    }
}

extension FilterRelation {
    fileprivate var label: LocalizedStringResource {
        switch self {
        case .equal: LocalizedStringResource("is", bundle: .module)
        case .notEqual: LocalizedStringResource("is not", bundle: .module)
        case .less: LocalizedStringResource("is less than", bundle: .module)
        case .atMost: LocalizedStringResource("is at most", bundle: .module)
        case .greater: LocalizedStringResource("is greater than", bundle: .module)
        case .atLeast: LocalizedStringResource("is at least", bundle: .module)
        case .between: LocalizedStringResource("is between", bundle: .module)
        }
    }

    fileprivate var dateLabel: LocalizedStringResource {
        switch self {
        case .equal: LocalizedStringResource("is on", bundle: .module)
        case .notEqual: LocalizedStringResource("is not on", bundle: .module)
        case .less: LocalizedStringResource("is before", bundle: .module)
        case .atMost: LocalizedStringResource("is on or before", bundle: .module)
        case .greater: LocalizedStringResource("is after", bundle: .module)
        case .atLeast: LocalizedStringResource("is on or after", bundle: .module)
        case .between: LocalizedStringResource("is between", bundle: .module)
        }
    }
}

extension DatePeriod {
    fileprivate var trailing: (count: Int, unit: Unit)? {
        switch self {
        case .trailing(let count, let unit): (count, unit)
        case .current, .previous: nil
        }
    }

    fileprivate var count: Int {
        get { trailing?.count ?? 7 }
        set { self = trailing.map { .trailing(max(1, newValue), $0.unit) } ?? self }
    }

    fileprivate var unit: Unit {
        get { trailing?.unit ?? .day }
        set { self = trailing.map { .trailing($0.count, newValue) } ?? self }
    }

    fileprivate var label: LocalizedStringResource {
        switch self {
        case .current(.day): LocalizedStringResource("is today", bundle: .module)
        case .current(.week): LocalizedStringResource("is this week", bundle: .module)
        case .current(.month): LocalizedStringResource("is this month", bundle: .module)
        case .current(.year): LocalizedStringResource("is this year", bundle: .module)
        case .previous(.day): LocalizedStringResource("was yesterday", bundle: .module)
        case .previous(.week): LocalizedStringResource("was last week", bundle: .module)
        case .previous(.month): LocalizedStringResource("was last month", bundle: .module)
        case .previous(.year): LocalizedStringResource("was last year", bundle: .module)
        case .trailing: LocalizedStringResource("is in the last", bundle: .module)
        }
    }
}

extension DatePeriod.Unit {
    fileprivate func label(count: Int) -> LocalizedStringResource {
        switch self {
        case .day: LocalizedStringResource("^[\(count) day](inflect: true)", bundle: .module)
        case .week: LocalizedStringResource("^[\(count) week](inflect: true)", bundle: .module)
        case .month: LocalizedStringResource("^[\(count) month](inflect: true)", bundle: .module)
        case .year: LocalizedStringResource("^[\(count) year](inflect: true)", bundle: .module)
        }
    }
}

extension Bool { fileprivate var exclusionLabel: LocalizedStringResource { self ? LocalizedStringResource("is not", bundle: .module) : LocalizedStringResource("is", bundle: .module) } }
