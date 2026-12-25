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
}

public struct FilterBar<Record, FieldID: Hashable & Sendable>: View {
    @Binding private var query: FilterQuery<FieldID>
    private let fields: IdentifiedArrayOf<FilterField<Record, FieldID>>
    private let isSearchable: Bool
    private let prompt: LocalizedStringResource?
    private let today: () -> Date

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @State private var editing: FilterQuery<FieldID>.Criterion.ID?

    public init(query: Binding<FilterQuery<FieldID>>, fields: [FilterField<Record, FieldID>], isSearchable: Bool = true, prompt: LocalizedStringResource? = nil, today: @escaping () -> Date = { .now })
    {
        (_query, self.isSearchable, self.prompt, self.today) = (query, isSearchable, prompt, today)
        self.fields = IdentifiedArray(fields, uniquingIDsWith: { first, _ in first })
    }

    public var body: some View {
        let spacing = theme.filterBar.spacing ?? theme.spacing.xs
        VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: spacing) {
                isSearchable ? SearchField(prompt, text: $query.searchText).environment(\.fieldChrome, .inset) : nil
                fields.isEmpty ? nil : addMenu
                query.criteria.count > 1
                    ? Picker(selection: $query.conjunction) {
                        Text("Match All", bundle: .module).tag(FilterQuery<FieldID>.Conjunction.all)
                        Text("Match Any", bundle: .module).tag(FilterQuery<FieldID>.Conjunction.any)
                    } label: {
                        Text("Conditions", bundle: .module)
                    }.pickerStyle(.menu).labelsHidden().fixedSize() : nil
                query.isEmpty ? nil : Button(LocalizedStringResource("Clear", bundle: .module)) { query.clear() }.buttonStyle(.borderless)
            }
            query.criteria.isEmpty ? nil : FlowLayout(spacing: spacing, lineSpacing: spacing) { ForEach($query.criteria) { $criterion in pill($criterion, in: fields[id: criterion.fieldID]) } }
        }.onChange(of: editing) { closed, _ in query.criteria.removeAll { $0.id == closed && $0.condition.admitsAll && !$0.isLocked } }.motionAnimation(.micro, value: query.criteria.ids)
    }

    private var addMenu: some View {
        Menu {
            ForEach(fields) { field in
                Button {
                    let held = query.criteria.first { $0.fieldID == field.id && $0.condition.choice != nil }
                    let criterion = held ?? FilterQuery<FieldID>.Criterion(fieldID: field.id, condition: field.kind.condition(on: today()))
                    query.criteria.updateOrAppend(criterion)
                    editing = criterion.id
                } label: {
                    Label {
                        Text(field.title)
                    } icon: {
                        field.systemImage.map { Image(systemName: $0) }
                    }
                }
            }
        } label: {
            Label(LocalizedStringResource("Add Filter", bundle: .module), systemImage: "line.3.horizontal.decrease.circle")
        }.menuStyle(.button).buttonStyle(.surface).fixedSize()
    }

    private func pill(_ criterion: Binding<FilterQuery<FieldID>.Criterion>, in field: FilterField<Record, FieldID>?) -> some View {
        let value = criterion.wrappedValue
        let summary = value.condition.summary(of: field.map { Text($0.title) } ?? Text("Unavailable filter", bundle: .module), options: field?.kind.options(in: locale) ?? [])
        let (tone, appearance): (SolvedColorScheme.Role, BadgeAppearance) = value.isEnabled ? (.accent, .subtle) : (.secondary, .outline)
        let isPresented = Binding(get: { editing == value.id }, set: { editing = $0 ? value.id : nil })
        return HStack(spacing: theme.spacing.xxs) {
            Button {
                editing = value.id
            } label: {
                Badge(summary, tone: tone, appearance: appearance, isSelected: value.isEnabled, leading: { field?.systemImage.map { Image(systemName: $0).accessibilityHidden(true) } })
            }.buttonStyle(.plain).contentShape(.focusEffect, theme.surfaceShape(.pill)).accessibilityHint(Text("Edit filter", bundle: .module)).disabled(field == nil)
            Group {
                switch value.isLocked {
                case true: Image(systemName: "lock.fill").help(Text("This filter cannot be removed.", bundle: .module))
                case false: IconButton(Text("Remove \(summary)", bundle: .module), systemImage: "xmark") { query.criteria.remove(id: value.id) }
                }
            }.imageScale(.small).foregroundStyle(.theme(.muted))
        }.popover(isPresented: isPresented, arrowEdge: .bottom) {
            field.map { field in FilterEditor(criterion: criterion, title: field.title, kind: field.kind, today: today).frame(minWidth: theme.filterBar.editorMinWidth).padding(theme.spacing.sm) }
        }
    }
}

private struct FilterEditor<FieldID: Hashable & Sendable>: View {
    @Binding var criterion: FilterQuery<FieldID>.Criterion
    let title: LocalizedStringResource
    let kind: FilterCondition.Kind
    let today: () -> Date

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Toggle(isOn: $criterion.isEnabled) { Text(title).font(theme.typography.headline).frame(maxWidth: .infinity, alignment: .leading) }.toggleStyle(.switch).disabled(criterion.isLocked)
            controls
        }.environment(\.fieldChrome, .inset)
    }

    @ContentBuilder private var controls: some View {
        switch kind {
        case .text: $criterion.condition[case: \.text].map { text($0) }
        case .number(let bounds): $criterion.condition[case: \.number].map { number($0, in: bounds) }
        case .date(let bounds):
            Picker(selection: Binding(get: { criterion.condition.period != nil }, set: { criterion.condition = $0 ? .period(.trailing(7, .day)) : kind.condition(on: today()) })) {
                Text("On a calendar", bundle: .module).tag(false)
                Text("Relative to today", bundle: .module).tag(true)
            } label: {
                Text("Dates", bundle: .module)
            }.pickerStyle(.segmented).labelsHidden().disabled(criterion.isLocked)
            $criterion.condition[case: \.date].map { date($0, in: bounds) }
            $criterion.condition[case: \.period].map { period($0) }
        case .choice(let options): $criterion.condition[case: \.choice].map { choice($0, among: options) }
        case .flag: $criterion.condition[case: \.flag].map { expected in Toggle(isOn: expected) { Text(expected.wrappedValue ? "True" : "False", bundle: .module) }.toggleStyle(.switch) }
        }
    }

    private func relation<Relation: Hashable>(_ selection: Binding<Relation>, among relations: [Relation], label: @escaping (Relation) -> LocalizedStringResource) -> some View {
        Picker(selection: selection) {
            ForEach(relations, id: \.self) { Text(label($0)) }
        } label: {
            Text("Comparison", bundle: .module)
        }.labelsHidden().disabled(criterion.isLocked)
    }

    @ContentBuilder private func text(_ condition: Binding<FilterCondition.Match>) -> some View {
        relation(condition.relation, among: FilterCondition.Match.Relation.allCases, label: \.label)
        condition.wrappedValue.relation == .isEmpty ? nil : TextField(LocalizedStringResource("Value", bundle: .module), text: condition.text).textFieldStyle(.framed)
    }

    @ContentBuilder private func number(_ condition: Binding<FilterCondition.Comparison<Double>>, in bounds: ClosedRange<Double>?) -> some View {
        relation(condition.relation, among: FilterRelation.allCases, label: \.label)
        let admitted = bounds.flatMap { NumericScale(in: $0) } ?? NumericScale()
        admitted.map { scale in
            HStack {
                NumberField(LocalizedStringResource("Value", bundle: .module), value: condition.value, scale: scale, format: .number.locale(locale))
                condition.wrappedValue.relation == .between
                    ? NumberField(LocalizedStringResource("Upper bound", bundle: .module), value: condition.upperValue, scale: scale, format: .number.locale(locale)) : nil
            }
        }
    }

    @ContentBuilder private func date(_ condition: Binding<FilterCondition.Comparison<Date>>, in bounds: ClosedRange<Date>?) -> some View {
        let bounds = bounds ?? Date.distantPast...Date.distantFuture
        relation(condition.relation, among: FilterRelation.allCases, label: \.dateLabel)
        DatePicker(LocalizedStringResource("Date", bundle: .module), selection: condition.value, in: bounds, displayedComponents: .date)
        condition.wrappedValue.relation == .between ? DatePicker(LocalizedStringResource("End Date", bundle: .module), selection: condition.upperValue, in: bounds, displayedComponents: .date) : nil
    }

    @ContentBuilder private func period(_ condition: Binding<DatePeriod>) -> some View {
        let fixed = DatePeriod.Unit.allCases.flatMap { [DatePeriod.current($0), .previous($0)] }
        let trailing = condition.wrappedValue.trailing ?? (count: 7, unit: .day)
        Picker(selection: condition) {
            ForEach(fixed, id: \.self) { Text($0.label) }
            Text("The last", bundle: .module).tag(DatePeriod.trailing(trailing.count, trailing.unit))
        } label: {
            Text("Dates", bundle: .module)
        }.labelsHidden()
        condition.wrappedValue.trailing == nil
            ? nil
            : HStack {
                TextField(
                    LocalizedStringResource("Value", bundle: .module), value: Binding(get: { trailing.count }, set: { condition.wrappedValue = .trailing(max(1, $0), trailing.unit) }), format: .number
                ).textFieldStyle(.framed)
                Picker(selection: Binding(get: { trailing.unit }, set: { condition.wrappedValue = .trailing(trailing.count, $0) })) {
                    ForEach(DatePeriod.Unit.allCases, id: \.self) { Text($0.label(count: trailing.count)) }
                } label: {
                    Text("Unit", bundle: .module)
                }.labelsHidden()
            }
    }

    @ContentBuilder private func choice(_ condition: Binding<FilterCondition.Choice>, among options: [OptionItem<String>]) -> some View {
        relation(condition.excludes, among: [false, true], label: \.exclusionLabel)
        OptionControl(
            LocalizedStringResource("Options", bundle: .module), items: options, selection: .multiple(condition.options),
            presentation: .inlineList(searchable: options.count >= theme.filterBar.searchableOptionCount))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CasePathable {
    fileprivate subscript<Member: Hashable>(case path: CaseKeyPath<Self, Member>, absent absent: Member) -> Member {
        get { self[case: path] ?? absent }
        set { self = self[case: path] == nil ? self : path(newValue) }
    }
}

extension Binding where Value: CasePathable {
    fileprivate subscript<Member: Hashable>(case path: CaseKeyPath<Value, Member>) -> Binding<Member>? { wrappedValue[case: path].map { self[dynamicMember: \.[case: path, absent: $0]] } }
}

extension FilterCondition {
    fileprivate func summary(of title: Text, options: [(id: String, title: String)]) -> Text {
        let (relation, value): (LocalizedStringResource, Text?) =
            switch self {
            case .text(let text): (text.relation.label, text.relation == .isEmpty || text.text.isEmpty ? nil : Text(verbatim: text.text))
            case .number(let number): (number.relation.label, number.summary { Text($0, format: .number) })
            case .date(let date): (date.relation.dateLabel, date.summary { Text($0, format: .dateTime.day().month().year()) })
            case .period(let period): (period.label, period.trailing.map { Text($0.unit.label(count: $0.count)) })
            case .choice(let choice): (choice.excludes.exclusionLabel, choice.options.isEmpty ? nil : Text(options.filter { choice.options.contains($0.id) }.map(\.title), format: .list(type: .or)))
            case .flag(let expected): (false.exclusionLabel, Text(expected ? "True" : "False", bundle: .module))
            }
        return value.map { Text("\(title) \(Text(relation)) \($0)", bundle: .module) } ?? Text("\(title) \(Text(relation))", bundle: .module)
    }
}

extension FilterCondition.Comparison { fileprivate func summary(_ text: (Value) -> Text) -> Text { relation == .between ? Text("\(text(value))–\(text(upperValue))", bundle: .module) : text(value) } }

extension Bool { fileprivate var exclusionLabel: LocalizedStringResource { self ? LocalizedStringResource("is not", bundle: .module) : LocalizedStringResource("is", bundle: .module) } }

extension FilterCondition.Kind {
    fileprivate func options(in locale: Locale) -> [(id: String, title: String)] {
        switch self {
        case .choice(let options): options.map { ($0.id, $0.title.resolved(in: locale)) }
        case .text, .number, .date, .flag: []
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
