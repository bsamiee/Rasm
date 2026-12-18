public import Foundation
internal import IdentifiedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FilterBarMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var editorPopoverMinWidth: CGFloat
    public var choiceSearchThreshold: Int
    public var controlSpacing: CGFloat?
    public var pillSpacing: CGFloat?
    public var editorPadding: CGFloat?

    public init(editorPopoverMinWidth: CGFloat = 260, choiceSearchThreshold: Int = 6, controlSpacing: CGFloat? = nil, pillSpacing: CGFloat? = nil, editorPadding: CGFloat? = nil) {
        self.editorPopoverMinWidth = editorPopoverMinWidth.isFinite && editorPopoverMinWidth > 0 ? editorPopoverMinWidth : 260
        self.choiceSearchThreshold = max(0, choiceSearchThreshold)
        self.controlSpacing = controlSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.pillSpacing = pillSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.editorPadding = editorPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var filterBarMetrics = FilterBarMetrics.standard }

extension View { public func filterBarMetrics(_ metrics: FilterBarMetrics) -> some View { environment(\.filterBarMetrics, metrics) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FilterBar<FieldID: Hashable & Sendable>: View {
    // --- [STATE]

    private enum ToolbarFocus: Hashable {
        case conjunction
        case clear
    }

    @Binding private var query: FilterQuery<FieldID>
    private let fields: IdentifiedArrayOf<FilterFieldDescriptor<FieldID>>
    private let showsSearchField: Bool
    private let searchPrompt: LocalizedStringResource
    private let now: (@Sendable () -> Date)?

    @Environment(\.theme) private var theme
    @Environment(\.filterBarMetrics) private var metrics
    @Environment(\.dateClock) private var dateClock
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @FocusState private var focusedCriterionID: FilterCriterion<FieldID>.ID?
    @FocusState private var focusedRemoveID: FilterCriterion<FieldID>.ID?
    @FocusState private var focusedToolbar: ToolbarFocus?
    @State private var editingCriterionID: FilterCriterion<FieldID>.ID?

    public init(
        query: Binding<FilterQuery<FieldID>>, fields: [FilterFieldDescriptor<FieldID>], showsSearchField: Bool = true, searchPrompt: LocalizedStringResource? = nil,
        now: (@Sendable () -> Date)? = nil
    ) {
        _query = query
        self.fields = IdentifiedArray(fields, uniquingIDsWith: { first, _ in first })
        self.showsSearchField = showsSearchField
        self.searchPrompt = searchPrompt ?? LocalizedStringResource("Search", bundle: .module)
        self.now = now
    }

    // --- [BODY]

    public var body: some View {
        let spacing = metrics.controlSpacing ?? theme.spacing.xs
        VStack(alignment: .leading, spacing: spacing) {
            HStack(spacing: spacing) {
                (showsSearchField ? searchPrompt : nil).map { prompt in FieldControl(prompt, mode: .search($query.searchText, prompt: Text(prompt)), chrome: .inset) }

                fields.isEmpty ? nil : addFilterMenu

                query.criteria.count > 1 ? conjunctionButton : nil

                (query.isEmpty ? nil : $query).map { query in
                    Button {
                        query.wrappedValue.clear()
                    } label: {
                        Text("Clear", bundle: .module).font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
                    }.buttonStyle(.plain).focused($focusedToolbar, equals: .clear).focusEffectDisabled().focusVisibleRing(isFocused: focusedToolbar == .clear)
                }
            }

            switch query.criteria.first {
            case .some: FlowLayout(spacing: spacing, lineSpacing: spacing) { ForEach(query.criteria) { criterion in criterionPill(criterion: criterion, descriptor: fields[id: criterion.fieldID]) } }
            case nil: EmptyView()
            }
        }.onChange(of: query.criteria.map(\.id)) { _, ids in editingCriterionID = editingCriterionID.flatMap { ids.contains($0) ? $0 : nil } }.motionAnimation(.micro, value: query.criteria.map(\.id))
    }

    // --- [TOOLBAR_ITEMS]

    private var addFilterMenu: some View {
        Menu {
            ForEach(fields) { field in
                Button {
                    let created = FilterCriterion(fieldID: field.id, condition: field.kind.defaultCondition(referenceDate: (now ?? dateClock)()))
                    query.add(created)
                    editingCriterionID = created.id
                } label: {
                    HStack {
                        field.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
                        Text(field.title)
                    }
                }
            }
        } label: {
            Label {
                Text("Add Filter", bundle: .module)
            } icon: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }.font(theme.typography.callout).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs)
        }.menuStyle(.button).buttonStyle(.borderless).surface(.control(), in: theme.surfaceShape(.control)).disabled(!isEnabled)
    }

    private var conjunctionButton: some View {
        Button {
            query.conjunction = query.conjunction == .all ? .any : .all
        } label: {
            Text(query.conjunction.label).font(theme.typography.caption).foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs)
        }.buttonStyle(.plain).focused($focusedToolbar, equals: .conjunction).focusEffectDisabled().focusVisibleRing(isFocused: focusedToolbar == .conjunction, tier: .pill).surface(
            .control(), in: theme.surfaceShape(.pill)
        ).disabled(!isEnabled)
    }

    // --- [CRITERION_PILL]

    private func criterionPill(criterion value: FilterCriterion<FieldID>, descriptor: FilterFieldDescriptor<FieldID>?) -> some View {
        let criterion = Binding(
            get: { query.criteria.first { $0.id == value.id } ?? value },
            set: { updated, transaction in
                var current = query
                switch current.criteria.firstIndex(where: { $0.id == value.id && $0.fieldID == value.fieldID }) {
                case let index?:
                    current.criteria[index] = updated
                    $query.transaction(transaction).wrappedValue = current
                case nil: ()
                }
            })
        let isPopoverPresented = Binding<Bool>(
            get: { editingCriterionID == value.id }, set: { presented in editingCriterionID = presented ? value.id : (editingCriterionID == value.id ? nil : editingCriterionID) })
        let choiceTitles: [String: String] =
            switch descriptor?.kind {
            case .choice(let options): Dictionary(options.map { option in (option.id, option.title.resolved(in: locale)) }, uniquingKeysWith: { first, _ in first })
            default: [:]
            }
        let summaryValue = value.condition.valueSummary(choiceTitles: choiceTitles, locale: locale, calendar: calendar)
        let title = descriptor.map { Text($0.title) } ?? Text("Unavailable filter", bundle: .module)
        let comparison = Text(value.condition.operatorLabel)
        let summaryLabel = summaryValue.isEmpty ? Text("\(title): \(comparison)", bundle: .module) : Text("\(title) \(comparison) \(Text(verbatim: summaryValue))", bundle: .module)

        return HStack(spacing: metrics.pillSpacing ?? theme.spacing.xxs) {
            Button {
                editingCriterionID = value.id
            } label: {
                Badge(
                    summaryLabel, tone: value.isEnabled ? .accent : .secondary, appearance: value.isEnabled ? .subtle : .outline, isSelected: value.isEnabled,
                    leading: { descriptor?.systemImage.map { Image(systemName: $0).font(theme.typography.caption2).accessibilityHidden(true) } })
            }.buttonStyle(.plain).focused($focusedCriterionID, equals: value.id).focusEffectDisabled().focusVisibleRing(isFocused: focusedCriterionID == value.id, tier: .pill).accessibilityHint(
                Text("Edit filter", bundle: .module)
            ).disabled(descriptor == nil)

            Button {
                query.remove(id: value.id)
                editingCriterionID = editingCriterionID == value.id ? nil : editingCriterionID
            } label: {
                Image(systemName: "xmark").font(theme.typography.caption2).foregroundStyle(theme.colors.muted)
            }.buttonStyle(.plain).focused($focusedRemoveID, equals: value.id).focusEffectDisabled().focusVisibleRing(isFocused: focusedRemoveID == value.id, tier: .pill).accessibilityLabel(
                Text("Remove \(summaryLabel)", bundle: .module))
        }.disabled(!isEnabled).popover(isPresented: isPopoverPresented, arrowEdge: .bottom) {
            descriptor.map { field in
                FilterCriterionEditor(criterion: criterion, descriptor: field, clock: now).frame(minWidth: metrics.editorPopoverMinWidth).padding(metrics.editorPadding ?? theme.spacing.sm)
            }
        }
    }
}

private struct FilterCriterionEditor<FieldID: Hashable & Sendable>: View {
    @Binding var criterion: FilterCriterion<FieldID>
    let descriptor: FilterFieldDescriptor<FieldID>
    let clock: (@Sendable () -> Date)?

    @Environment(\.theme) private var theme
    @Environment(\.filterBarMetrics) private var metrics
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            HStack(spacing: metrics.controlSpacing ?? theme.spacing.xs) {
                Text(descriptor.title).font(theme.typography.headline)
                Spacer(minLength: 0)
                Toggle(isOn: $criterion.isEnabled) { Text("Enabled", bundle: .module) }.labelsHidden().toggleStyle(.control(.switch))
            }

            conditionControls
        }
    }

    @ContentBuilder private var conditionControls: some View {
        switch (descriptor.kind, criterion.condition) {
        case (.text, .text(let op, let needle)): textEditor(operator: op, needle: needle)

        case (.number(let bounds), .number(let op, let value)): numberEditor(operator: op, range: value.isFinite ? value...value : 0...0, bounds: bounds)

        case (.number(let bounds), .numberRange(let range)): numberEditor(operator: nil, range: range, bounds: bounds)

        case (.date(let bounds), .date(let op, let date)): dateEditor(operator: op, range: date...date, bounds: bounds)

        case (.date(let bounds), .dateRange(let range)): dateEditor(operator: nil, range: range, bounds: bounds)

        case (.choice(let options), .choice(let op, let selected)): choiceEditor(operator: op, selected: selected, options: options)

        case (.flag, .flag(let expected)):
            Toggle(isOn: Binding(get: { expected }, set: { updated in criterion.condition = .flag(updated) })) { Text(expected ? "True" : "False", bundle: .module) }.toggleStyle(.control(.switch))

        default: EmptyView()
        }
    }

    private func operatorPicker<Op: Hashable>(
        _ selection: Op, among choices: some RandomAccessCollection<Op>, label: @escaping (Op) -> LocalizedStringResource, update: @escaping (Op) -> FilterCondition
    ) -> some View {
        Picker(selection: Binding(get: { selection }, set: { value, transaction in $criterion.condition.transaction(transaction).wrappedValue = update(value) })) {
            ForEach(choices, id: \.self) { candidate in Text(label(candidate)).tag(candidate) }
        } label: {
            Text("Comparison", bundle: .module)
        }.labelsHidden()
    }

    @ContentBuilder private func textEditor(operator op: TextFilterOperator, needle: String) -> some View {
        operatorPicker(op, among: TextFilterOperator.allCases, label: \.label) { .text($0, needle) }

        switch op {
        case .isEmpty: EmptyView()
        default:
            let text = Binding(
                get: {
                    switch criterion.condition {
                    case .text(_, let value): value
                    default: needle
                    }
                },
                set: { updated, transaction in
                    switch criterion.condition {
                    case .text(let current, _): $criterion.condition.transaction(transaction).wrappedValue = .text(current, updated)
                    default: ()
                    }
                })
            FieldControl(LocalizedStringResource("Value", bundle: .module), mode: .plain(text, prompt: Text("Value", bundle: .module)), chrome: .inset)
        }
    }

    @ContentBuilder private func numberEditor(operator op: NumericFilterOperator?, range: ClosedRange<Double>, bounds: ClosedRange<Double>?) -> some View {
        let scale = bounds.flatMap { NumericScale(in: $0) } ?? NumericScale(bounds: .unbounded)
        operatorPicker(op, among: NumericFilterOperator.allCases.map(Optional.some) + [nil]) { candidate in
            candidate?.label ?? LocalizedStringResource("is between", bundle: .module)
        } update: { updated in
            updated.map { .number($0, range.lowerBound) } ?? .numberRange(range)
        }

        scale.map { scale in
            let endpoints: [KeyPath<ClosedRange<Double>, Double>] = op == nil ? [\.lowerBound, \.upperBound] : [\.lowerBound]
            return ForEach(endpoints, id: \.self) { endpoint in
                let isLower = endpoint == \.lowerBound
                let title: LocalizedStringResource =
                    switch op {
                    case .some: LocalizedStringResource("Value", bundle: .module)
                    case nil: isLower ? LocalizedStringResource("Lower bound", bundle: .module) : LocalizedStringResource("Upper bound", bundle: .module)
                    }
                let binding = Binding(
                    get: {
                        switch criterion.condition {
                        case .numberRange(let current): current[keyPath: endpoint]
                        case .number(_, let value): value
                        default: range[keyPath: endpoint]
                        }
                    },
                    set: { updated, transaction in
                        let value = bounds.map { limits in min(max(updated, limits.lowerBound), limits.upperBound) } ?? updated
                        let condition = $criterion.condition.transaction(transaction)
                        switch condition.wrappedValue {
                        case .number(let current, _): condition.wrappedValue = .number(current, value)
                        case .numberRange(let current): condition.wrappedValue = .numberRange(isLower ? value...max(value, current.upperBound) : min(value, current.lowerBound)...value)
                        default: ()
                        }
                    })
                return FieldControl(title, mode: .numeric(binding, scale: scale, format: .number.locale(locale)), chrome: .inset).disabled(
                    bounds.map { limits in limits.lowerBound == limits.upperBound } ?? false)
            }
        }
    }

    @ContentBuilder private func dateEditor(operator op: DateFilterOperator?, range: ClosedRange<Date>, bounds: ClosedRange<Date>?) -> some View {
        operatorPicker(op, among: DateFilterOperator.allCases.map(Optional.some) + [nil]) { candidate in
            candidate?.label ?? LocalizedStringResource("is between", bundle: .module)
        } update: { updated in
            updated.map { .date($0, range.lowerBound) } ?? .dateRange(range)
        }
        switch op {
        case .some:
            let selection = Binding(
                get: {
                    switch criterion.condition {
                    case .date(_, let date): date
                    default: range.lowerBound
                    }
                },
                set: { updated, transaction in
                    switch criterion.condition {
                    case .date(let current, _): $criterion.condition.transaction(transaction).wrappedValue = .date(current, updated)
                    default: ()
                    }
                })
            DateControl(LocalizedStringResource("Date", bundle: .module), selection: .single(selection), in: bounds, clock: clock, presentation: .compact())
        case nil:
            let selection = Binding(
                get: {
                    switch criterion.condition {
                    case .dateRange(let current): current
                    default: range
                    }
                },
                set: { updated, transaction in
                    switch criterion.condition {
                    case .dateRange: $criterion.condition.transaction(transaction).wrappedValue = .dateRange(updated)
                    default: ()
                    }
                })
            DateControl(LocalizedStringResource("Date Range", bundle: .module), selection: .range(selection), in: bounds, clock: clock)
        }
    }

    @ContentBuilder private func choiceEditor(operator op: ChoiceFilterOperator, selected: Set<String>, options: [OptionItem<String>]) -> some View {
        operatorPicker(op, among: ChoiceFilterOperator.allCases, label: \.label) { .choice($0, selected) }

        let selection = Binding(
            get: {
                switch criterion.condition {
                case .choice(_, let current): current
                default: selected
                }
            },
            set: { updated, transaction in
                switch criterion.condition {
                case .choice(let current, _): $criterion.condition.transaction(transaction).wrappedValue = .choice(current, updated)
                default: ()
                }
            })
        OptionControl(
            LocalizedStringResource("Options", bundle: .module), items: options, selection: .multiple(selection), presentation: .inlineList(searchable: options.count > metrics.choiceSearchThreshold))
    }
}
