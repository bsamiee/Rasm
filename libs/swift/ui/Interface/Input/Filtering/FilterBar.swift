internal import Appearance
public import Foundation
internal import Interaction
internal import Motion
internal import OrderedCollections
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FilterBar<FieldID: Hashable & Sendable>: View {
    // --- [STATE]

    @Binding private var query: FilterQuery<FieldID>
    private let fields: OrderedDictionary<FieldID, FilterFieldDescriptor<FieldID>>
    private let showsSearchField: Bool
    private let searchPrompt: LocalizedStringResource

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @FocusState private var focusedCriterionID: FilterCriterion<FieldID>.ID?
    @State private var editingCriterionID: FilterCriterion<FieldID>.ID?

    public init(
        query: Binding<FilterQuery<FieldID>>,
        fields: [FilterFieldDescriptor<FieldID>],
        showsSearchField: Bool = true,
        searchPrompt: LocalizedStringResource? = nil,
    ) {
        _query = query
        self.fields = OrderedDictionary(fields.map { field in (field.id, field) }, uniquingKeysWith: { first, _ in first })
        self.showsSearchField = showsSearchField
        self.searchPrompt = searchPrompt ?? LocalizedStringResource("Search", bundle: .module)
    }

    // --- [BODY]

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                if showsSearchField {
                    FieldControl(
                        searchPrompt,
                        text: $query.searchText,
                        mode: .search(prompt: Text(searchPrompt), showsClearButton: true),
                        chrome: .inset,
                    )
                }

                if !fields.isEmpty {
                    addFilterMenu
                }

                if query.criteria.count > 1 {
                    conjunctionButton
                }

                if !query.isEmpty {
                    Button {
                        query.clear()
                    } label: {
                        Text("Clear", bundle: .module)
                            .font(theme.typography.caption)
                            .foregroundStyle(theme.colors.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!isEnabled)
                }
            }

            if !query.criteria.isEmpty {
                FlowLayout(spacing: theme.spacing.xs, lineSpacing: theme.spacing.xs) {
                    ForEach($query.criteria) { $criterion in
                        if let descriptor = fields[criterion.fieldID] {
                            criterionPill(criterion: $criterion, descriptor: descriptor)
                        }
                    }
                }
            }
        }
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: query.criteria.map(\.id))
        .trackFocusModality()
    }

    // --- [TOOLBAR_ITEMS]

    private var addFilterMenu: some View {
        Menu {
            ForEach(fields.values) { field in
                Button {
                    let created = FilterCriterion(
                        fieldID: field.id,
                        condition: field.kind.defaultCondition(),
                    )
                    query.add(created)
                    editingCriterionID = created.id
                } label: {
                    HStack {
                        if let icon = field.systemImage {
                            Image(systemName: icon)
                                .accessibilityHidden(true)
                        }
                        Text(verbatim: field.title)
                    }
                }
            }
        } label: {
            Label {
                Text("Add Filter", bundle: .module)
            } icon: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
            .font(theme.typography.callout)
            .padding(.horizontal, theme.spacing.sm)
            .padding(.vertical, theme.spacing.xs)
        }
        .menuStyle(.borderlessButton)
        .surface(.control(), in: theme.radii.concentricShape(tier: .control))
        .disabled(!isEnabled)
    }

    private var conjunctionButton: some View {
        Button {
            query.conjunction = query.conjunction == .all ? .any : .all
        } label: {
            Text(query.conjunction.label)
                .font(theme.typography.caption)
                .foregroundStyle(theme.colors.secondary)
                .padding(.horizontal, theme.spacing.sm)
                .padding(.vertical, theme.spacing.xs)
        }
        .buttonStyle(.plain)
        .surface(.control(), in: theme.radii.concentricShape(tier: .pill))
        .disabled(!isEnabled)
    }

    // --- [CRITERION_PILL]

    private func criterionPill(
        criterion: Binding<FilterCriterion<FieldID>>,
        descriptor: FilterFieldDescriptor<FieldID>,
    ) -> some View {
        let value = criterion.wrappedValue
        let isPopoverPresented = Binding<Bool>(
            get: { editingCriterionID == value.id },
            set: { presented in
                editingCriterionID = presented ? value.id : (editingCriterionID == value.id ? nil : editingCriterionID)
            },
        )
        let summaryValue = value.condition.valueSummary(choiceTitles: descriptor.choiceTitles)
        let title = Text(verbatim: descriptor.title)
        let comparison = Text(value.condition.operatorLabel)
        let summaryLabel =
            if summaryValue.isEmpty {
                Text("\(title): \(comparison)", bundle: .module)
            } else {
                Text("\(title) \(comparison) \(Text(verbatim: summaryValue))", bundle: .module)
            }

        return HStack(spacing: theme.spacing.xxs) {
            Button {
                editingCriterionID = value.id
            } label: {
                Badge(
                    summaryLabel,
                    tone: value.isEnabled ? .accent : .neutral,
                    appearance: value.isEnabled ? .subtle : .outline,
                    isSelected: value.isEnabled,
                    leading: {
                        if let icon = descriptor.systemImage {
                            Image(systemName: icon)
                                .font(theme.typography.caption2)
                                .accessibilityHidden(true)
                        }
                    },
                )
            }
            .buttonStyle(.plain)
            .focused($focusedCriterionID, equals: value.id)
            .focusEffectDisabled()
            .focusVisibleRing(isFocused: focusedCriterionID == value.id, tier: .pill)
            .accessibilityHint(Text("Edit filter", bundle: .module))

            Button {
                query.remove(id: value.id)
                if editingCriterionID == value.id { editingCriterionID = nil }
            } label: {
                Image(systemName: "xmark")
                    .font(theme.typography.caption2)
                    .foregroundStyle(theme.colors.muted)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove \(summaryLabel)", bundle: .module))
        }
        .disabled(!isEnabled)
        .popover(isPresented: isPopoverPresented, arrowEdge: .bottom) {
            FilterCriterionEditor(
                criterion: criterion,
                descriptor: descriptor,
            )
            .frame(minWidth: 260)
            .padding(theme.spacing.sm)
        }
    }
}

private struct FilterCriterionEditor<FieldID: Hashable & Sendable>: View {
    @Binding var criterion: FilterCriterion<FieldID>
    let descriptor: FilterFieldDescriptor<FieldID>

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            HStack(spacing: theme.spacing.xs) {
                Text(verbatim: descriptor.title)
                    .font(theme.typography.headline)
                Spacer(minLength: 0)
                Toggle(isOn: $criterion.isEnabled) {
                    Text("Enabled", bundle: .module)
                }
                .labelsHidden()
                .toggleStyle(.control(.switch))
            }

            conditionControls
        }
    }

    @ContentBuilder
    private var conditionControls: some View {
        switch (descriptor.kind, criterion.condition) {
            case (.text, .text(let op, let needle)):
                textEditor(operator: op, needle: needle)

            case (.number(let bounds), .number(let op, let value)):
                numberEditor(operator: op, range: value.isFinite ? value...value : 0...0, bounds: bounds)

            case (.number(let bounds), .numberRange(let range)):
                numberEditor(operator: nil, range: range, bounds: bounds)

            case (.date(let bounds), .date(let op, let date)):
                dateEditor(operator: op, range: date...date, bounds: bounds)

            case (.date(let bounds), .dateRange(let range)):
                dateEditor(operator: nil, range: range, bounds: bounds)

            case (.choice(let options), .choice(let op, let selected)):
                choiceEditor(operator: op, selected: selected, options: options)

            case (.flag, .flag(let expected)):
                Toggle(
                    isOn: Binding(
                        get: { expected },
                        set: { updated in criterion.condition = .flag(updated) },
                    )
                ) {
                    Text(expected ? "True" : "False", bundle: .module)
                }
                .toggleStyle(.control(.switch))

            default:
                EmptyView()
        }
    }

    private func operatorPicker<Op: Hashable>(
        _ selection: Op,
        among choices: some RandomAccessCollection<Op>,
        label: @escaping (Op) -> LocalizedStringResource,
        update: @escaping (Op) -> FilterCondition,
    ) -> some View {
        Picker(
            selection: Binding(
                get: { selection },
                set: { value, transaction in
                    $criterion.condition.transaction(transaction).wrappedValue = update(value)
                },
            )
        ) {
            ForEach(choices, id: \.self) { candidate in
                Text(label(candidate)).tag(candidate)
            }
        } label: {
            Text("Comparison", bundle: .module)
        }
        .labelsHidden()
    }

    @ContentBuilder
    private func textEditor(operator op: TextFilterOperator, needle: String) -> some View {
        operatorPicker(op, among: TextFilterOperator.allCases, label: \.label) { .text($0, needle) }

        if op != .isEmpty {
            FieldControl(
                LocalizedStringResource("Value", bundle: .module),
                text: Binding(
                    get: { needle },
                    set: { updated in criterion.condition = .text(op, updated) },
                ),
                mode: .plain(prompt: Text("Value", bundle: .module)),
                chrome: .inset,
            )
        }
    }

    @ContentBuilder
    private func numberEditor(operator op: NumericFilterOperator?, range: ClosedRange<Double>, bounds: ClosedRange<Double>?) -> some View {
        let scale = bounds.flatMap { NumericScale(in: $0) } ?? NumericScale(bounds: .unbounded)
        operatorPicker(op, among: NumericFilterOperator.allCases.map(Optional.some) + [nil]) { candidate in
            candidate?.label ?? LocalizedStringResource("is between", bundle: .module)
        } update: { updated in
            updated.map { .number($0, range.lowerBound) } ?? .numberRange(range)
        }

        if let scale {
            let endpoints: [KeyPath<ClosedRange<Double>, Double>] = op == nil ? [\.lowerBound, \.upperBound] : [\.lowerBound]
            ForEach(endpoints, id: \.self) { endpoint in
                let isLower = endpoint == \.lowerBound
                let title: LocalizedStringResource =
                    if op != nil { LocalizedStringResource("Value", bundle: .module) } else if isLower { LocalizedStringResource("Lower bound", bundle: .module) } else {
                        LocalizedStringResource("Upper bound", bundle: .module)
                    }
                FieldControl(
                    title,
                    value: Binding(
                        get: { range[keyPath: endpoint] },
                        set: { updated in
                            let value = bounds.map { limits in min(max(updated, limits.lowerBound), limits.upperBound) } ?? updated
                            switch criterion.condition {
                                case .number(let current, _):
                                    criterion.condition = .number(current, value)
                                case .numberRange(let current):
                                    criterion.condition = .numberRange(
                                        isLower ? value...max(value, current.upperBound) : min(value, current.lowerBound)...value
                                    )
                                default:
                                    break
                            }
                        },
                    ),
                    scale: scale,
                    chrome: .inset,
                )
                .disabled(bounds.map { limits in limits.lowerBound == limits.upperBound } ?? false)
            }
        }
    }

    @ContentBuilder
    private func dateEditor(operator op: DateFilterOperator?, range: ClosedRange<Date>, bounds: ClosedRange<Date>?) -> some View {
        operatorPicker(
            op,
            among: DateFilterOperator.allCases.map(Optional.some) + [nil],
        ) { candidate in
            candidate?.label ?? LocalizedStringResource("is between", bundle: .module)
        } update: { updated in
            updated.map { .date($0, range.lowerBound) } ?? .dateRange(range)
        }
        if let op {
            DateControl(
                LocalizedStringResource("Date", bundle: .module),
                selection: .single(
                    Binding(
                        get: { range.lowerBound },
                        set: { updated in criterion.condition = .date(op, updated) },
                    )
                ),
                in: bounds,
            )
        } else {
            DateControl(
                LocalizedStringResource("Date Range", bundle: .module),
                selection: .range(
                    Binding(
                        get: { range },
                        set: { updated in criterion.condition = .dateRange(updated) },
                    )
                ),
                in: bounds,
            )
        }
    }

    @ContentBuilder
    private func choiceEditor(operator op: ChoiceFilterOperator, selected: Set<String>, options: [OptionItem<String>]) -> some View {
        operatorPicker(op, among: ChoiceFilterOperator.allCases, label: \.label) { .choice($0, selected) }

        OptionControl(
            LocalizedStringResource("Options", bundle: .module),
            items: options,
            selection: .multiple(
                Binding(
                    get: { selected },
                    set: { updated in criterion.condition = .choice(op, updated) },
                )
            ),
            presentation: .inlineList(searchable: options.count > 6, maxHeight: 200),
        )
    }
}
