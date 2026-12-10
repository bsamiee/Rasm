internal import Appearance
public import Foundation
internal import Interaction
internal import Motion
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FilterBar<FieldID: Hashable & Sendable>: View {
    // --- [STATE]

    @Binding private var query: FilterQuery<FieldID>
    private let fields: [FilterFieldDescriptor<FieldID>]
    private let showsSearchField: Bool
    private let searchPrompt: LocalizedStringResource

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var editingCriterionID: FilterCriterion<FieldID>.ID?

    public init(
        query: Binding<FilterQuery<FieldID>>,
        fields: [FilterFieldDescriptor<FieldID>],
        showsSearchField: Bool = true,
        searchPrompt: LocalizedStringResource? = nil,
    ) {
        _query = query
        self.fields = fields
        self.showsSearchField = showsSearchField
        self.searchPrompt = searchPrompt ?? LocalizedStringResource("Search", bundle: #bundle)
    }

    private var fieldsByID: [FieldID: FilterFieldDescriptor<FieldID>] {
        Dictionary(fields.map { field in (field.id, field) }, uniquingKeysWith: { first, _ in first })
    }

    // --- [BODY]

    public var body: some View {
        let lookup = fieldsByID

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
                        if let descriptor = lookup[criterion.fieldID] {
                            criterionPill(criterion: $criterion, descriptor: descriptor)
                        }
                    }
                }
            }
        }
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: query.criteria.map(\.id))
    }

    // --- [TOOLBAR_ITEMS]

    private var addFilterMenu: some View {
        Menu {
            ForEach(fields) { field in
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
        let summaryLabel = Text(
            "\(Text(verbatim: descriptor.title)) \(Text(value.condition.operatorLabel)) \(Text(verbatim: summaryValue))",
            bundle: .module,
        )

        return Badge(
            summaryLabel,
            tone: value.isEnabled ? .accent : .neutral,
            appearance: value.isEnabled ? .subtle : .outline,
            isSelected: value.isEnabled,
            onRemove: {
                query.remove(id: value.id)
                if editingCriterionID == value.id {
                    editingCriterionID = nil
                }
            },
        ) {
            if let icon = descriptor.systemImage {
                Image(systemName: icon)
                    .font(theme.typography.caption2)
                    .accessibilityHidden(true)
            }
        }
        .onTapGesture {
            if isEnabled { editingCriterionID = value.id }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text("Edit filter", bundle: .module)) {
            if isEnabled { editingCriterionID = value.id }
        }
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

    @ViewBuilder
    private var conditionControls: some View {
        switch (descriptor.kind, criterion.condition) {
            case (.text, .text(let op, let needle)):
                textEditor(operator: op, needle: needle)

            case (.number(let bounds), .number(let op, let value)):
                numberEditor(operator: op, value: value, bounds: bounds)

            case (.date(let bounds), .date(let op, let date)):
                dateEditor(operator: op, date: date, bounds: bounds)

            case (.date(let bounds), .dateRange(let range)):
                DateControl(
                    LocalizedStringResource("Date Range", bundle: #bundle),
                    selection: .range(
                        Binding(
                            get: { range },
                            set: { updated in criterion.condition = .dateRange(updated) },
                        )
                    ),
                    in: bounds,
                )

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

    private func operatorPicker<Op: CaseIterable & Hashable>(
        _ selection: Binding<Op>,
        label: @escaping (Op) -> LocalizedStringResource,
    ) -> some View where Op.AllCases: RandomAccessCollection {
        Picker(selection: selection) {
            ForEach(Op.allCases, id: \.self) { candidate in
                Text(label(candidate)).tag(candidate)
            }
        } label: {
            Text("Comparison", bundle: .module)
        }
        .labelsHidden()
    }

    @ViewBuilder
    private func textEditor(operator op: TextFilterOperator, needle: String) -> some View {
        let opBinding = Binding<TextFilterOperator>(
            get: { op },
            set: { updated in criterion.condition = .text(updated, needle) },
        )
        let needleBinding = Binding<String>(
            get: { needle },
            set: { updated in criterion.condition = .text(op, updated) },
        )
        operatorPicker(opBinding, label: \.label)

        if op != .isEmpty {
            FieldControl(
                LocalizedStringResource("Value", bundle: #bundle),
                text: needleBinding,
                mode: .plain(prompt: Text("Value", bundle: .module)),
                chrome: .inset,
            )
        }
    }

    @ViewBuilder
    private func numberEditor(operator op: NumericFilterOperator, value: Double, bounds: ClosedRange<Double>?) -> some View {
        let opBinding = Binding<NumericFilterOperator>(
            get: { op },
            set: { updated in criterion.condition = .number(updated, value) },
        )
        let valueBinding = Binding<Double>(
            get: { value },
            set: { updated in criterion.condition = .number(op, updated) },
        )
        let scale = bounds.flatMap { range in NumericScale(in: range) } ?? NumericScale(bounds: .unbounded)

        operatorPicker(opBinding, label: \.label)

        if let scale {
            FieldControl(
                LocalizedStringResource("Value", bundle: #bundle),
                value: valueBinding,
                scale: scale,
                chrome: .inset,
            )
        }
    }

    @ViewBuilder
    private func dateEditor(operator op: DateFilterOperator, date: Date, bounds: ClosedRange<Date>?) -> some View {
        let opBinding = Binding<DateFilterOperator>(
            get: { op },
            set: { updated in criterion.condition = .date(updated, date) },
        )
        let dateBinding = Binding<Date>(
            get: { date },
            set: { updated in criterion.condition = .date(op, updated) },
        )
        operatorPicker(opBinding, label: \.label)

        DateControl(
            LocalizedStringResource("Date", bundle: #bundle),
            selection: .single(dateBinding),
            in: bounds,
        )
    }

    @ViewBuilder
    private func choiceEditor(operator op: ChoiceFilterOperator, selected: Set<String>, options: [OptionItem<String>]) -> some View {
        let opBinding = Binding<ChoiceFilterOperator>(
            get: { op },
            set: { updated in criterion.condition = .choice(updated, selected) },
        )
        let selectionBinding = Binding<Set<String>>(
            get: { selected },
            set: { updated in criterion.condition = .choice(op, updated) },
        )
        operatorPicker(opBinding, label: \.label)

        OptionControl(
            LocalizedStringResource("Options", bundle: #bundle),
            items: options,
            selection: .multiple(selectionBinding),
            presentation: .inlineList(searchable: options.count > 6, maxHeight: 200),
        )
    }
}
