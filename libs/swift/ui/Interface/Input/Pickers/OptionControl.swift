internal import Appearance
public import CasePaths
internal import CasePathsCore
public import Foundation
internal import Interaction
internal import Motion
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable
public enum OptionSelection<ID: Hashable & Sendable>: ~Sendable {
    case single(Binding<ID>)
    case optional(Binding<ID?>)
    case multiple(Binding<Set<ID>>, limit: Int? = nil)

    public var allowsMultiple: Bool {
        self.is(\.multiple)
    }

    public var allowsEmpty: Bool {
        switch self {
            case .single: false
            case .optional, .multiple: true
        }
    }

    public var selectionLimit: Int? {
        switch self {
            case .single, .optional: 1
            case .multiple(_, let limit): limit
        }
    }

    public var selectedIDs: Set<ID> {
        switch self {
            case .single(let binding): [binding.wrappedValue]
            case .optional(let binding): binding.wrappedValue.map { id in [id] } ?? []
            case .multiple(let binding, _): binding.wrappedValue
        }
    }

    public func isSelected(_ id: ID) -> Bool {
        selectedIDs.contains(id)
    }

    public func canSelect(_ id: ID) -> Bool {
        if isSelected(id) { return true }
        guard case .multiple(let binding, let limit?) = self else { return true }
        return binding.wrappedValue.count < limit
    }

    public func toggle(_ id: ID) {
        switch self {
            case .single(let binding):
                binding.wrappedValue = id
            case .optional(let binding):
                binding.wrappedValue = binding.wrappedValue == id ? nil : id
            case .multiple(let binding, let limit):
                var next = binding.wrappedValue
                if next.contains(id) {
                    next.remove(id)
                } else if limit.map({ maxCount in next.count < maxCount }) ?? true {
                    next.insert(id)
                }
                binding.wrappedValue = next
        }
    }

    public func replaceAll(with ids: Set<ID>) {
        switch self {
            case .single(let binding):
                if let first = ids.first { binding.wrappedValue = first }
            case .optional(let binding):
                binding.wrappedValue = ids.first
            case .multiple(let binding, let limit):
                let bounded = limit.map { maxCount in Set(ids.prefix(maxCount)) } ?? ids
                binding.wrappedValue = bounded
        }
    }

    public func clear() {
        switch self {
            case .single:
                break
            case .optional(let binding):
                binding.wrappedValue = nil
            case .multiple(let binding, _):
                binding.wrappedValue = []
        }
    }
}

public enum OptionPresentation: Hashable, Sendable {
    case menu
    case segmented
    case radioGroup
    case inlineList(searchable: Bool = false, maxHeight: CGFloat = 240)
    case popover(searchable: Bool = true, maxHeight: CGFloat = 280)
    case comboBox(maxHeight: CGFloat = 240)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OptionItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: String
    public let subtitle: String?
    public let keywords: [String]
    public let systemImage: String?
    public let isDisabled: Bool

    public init(
        id: ID,
        title: String,
        subtitle: String? = nil,
        keywords: [String] = [],
        systemImage: String? = nil,
        isDisabled: Bool = false,
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.systemImage = systemImage
        self.isDisabled = isDisabled
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct OptionControl<ID: Hashable & Sendable>: View {
    // --- [STATE]

    private let title: LocalizedStringResource
    private let items: [OptionItem<ID>]
    private let selection: OptionSelection<ID>
    private let presentation: OptionPresentation
    private let emptyPrompt: LocalizedStringResource

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var searchText = ""
    @State private var isPopoverPresented = false
    @State private var selectionModel: SelectionModel<ID>

    public init(
        _ title: LocalizedStringResource,
        items: [OptionItem<ID>],
        selection: OptionSelection<ID>,
        presentation: OptionPresentation = .menu,
        emptyPrompt: LocalizedStringResource? = nil,
    ) {
        self.title = title
        self.items = items
        self.selection = selection
        self.presentation = presentation
        self.emptyPrompt = emptyPrompt ?? LocalizedStringResource("Select", bundle: #bundle)
        _selectionModel = State(
            initialValue: SelectionModel<ID>(
                selectedIDs: selection.selectedIDs,
                selectionLimit: selection.selectionLimit,
                allowsMultipleSelection: selection.allowsMultiple,
                allowsEmptySelection: selection.allowsEmpty,
            )
        )
    }

    private var filteredItems: [OptionItem<ID>] {
        let matcher = SearchMatcher(searchText, locale: locale)
        guard !matcher.isEmpty else { return items }
        return matcher.ranked(items) { item in
            (title: item.title, keywords: item.keywords, subtitle: item.subtitle)
        }
    }

    private var eligibleIDs: [ID] {
        filteredItems.compactMap { item in !item.isDisabled && selection.canSelect(item.id) ? item.id : nil }
    }

    private var selectedSummary: Text {
        let selected = items.filter { item in selection.isSelected(item.id) }
        return switch selected.count {
            case 0:
                Text(emptyPrompt)
            case 1:
                Text(verbatim: selected[0].title)
            default:
                Text(verbatim: "\(selected[0].title) +\(selected.count - 1)")
        }
    }

    // --- [BODY]

    public var body: some View {
        switch presentation {
            case .menu:
                menuBody
            case .segmented:
                segmentedBody
            case .radioGroup:
                radioGroupBody
            case .inlineList(let searchable, let maxHeight):
                listPanel(searchable: searchable, maxHeight: maxHeight, dismissOnSingleSelect: false)
            case .popover(let searchable, let maxHeight):
                popoverTrigger(searchable: searchable, maxHeight: maxHeight)
            case .comboBox(let maxHeight):
                comboBoxBody(maxHeight: maxHeight)
        }
    }

    // --- [PRESENTATIONS]

    private var menuBody: some View {
        Menu {
            ForEach(items) { item in
                Button {
                    selection.toggle(item.id)
                } label: {
                    HStack {
                        if selection.isSelected(item.id) {
                            Image(systemName: "checkmark")
                                .accessibilityHidden(true)
                        }
                        if let icon = item.systemImage {
                            Image(systemName: icon)
                                .accessibilityHidden(true)
                        }
                        Text(verbatim: item.title)
                    }
                }
                .disabled(item.isDisabled || !selection.canSelect(item.id))
            }

            if selection.allowsEmpty, !selection.selectedIDs.isEmpty {
                Divider()
                Button(LocalizedStringResource("Clear Selection", bundle: #bundle)) {
                    selection.clear()
                }
            }
        } label: {
            HStack(spacing: theme.spacing.xs) {
                selectedSummary
                    .lineLimit(1)
                    .foregroundStyle(selection.selectedIDs.isEmpty ? theme.colors.secondary : theme.colors.primary)
                Spacer(minLength: theme.spacing.xs)
                Image(systemName: "chevron.up.chevron.down")
                    .font(theme.typography.caption2)
                    .foregroundStyle(theme.colors.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, theme.spacing.sm)
            .padding(.vertical, theme.spacing.xs)
        }
        .menuStyle(.borderlessButton)
        .surface(.control(), in: theme.radii.concentricShape(tier: .control))
        .accessibilityLabel(Text(title))
    }

    private var segmentedBody: some View {
        let shape = theme.radii.concentricShape(tier: .control)
        return HStack(spacing: 2) {
            ForEach(items) { item in
                let isSelected = selection.isSelected(item.id)
                Button {
                    selection.toggle(item.id)
                } label: {
                    HStack(spacing: theme.spacing.xxs) {
                        if let icon = item.systemImage {
                            Image(systemName: icon)
                                .font(theme.typography.caption)
                                .accessibilityHidden(true)
                        }
                        Text(verbatim: item.title)
                            .font(theme.typography.callout)
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? theme.colors.primary : theme.colors.secondary)
                    .padding(.horizontal, theme.spacing.sm)
                    .padding(.vertical, theme.spacing.xs)
                    .surface(isSelected ? .selection(strength: .selected) : .opaque(.canvas), in: shape)
                }
                .buttonStyle(.plain)
                .disabled(item.isDisabled || !selection.canSelect(item.id))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .surface(.control(), in: shape)
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: selection.selectedIDs)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    private var radioGroupBody: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            ForEach(items) { item in
                let isSelected = selection.isSelected(item.id)
                let binding = Binding<SelectionState>(
                    get: { isSelected ? .selected : .unselected },
                    set: { _ in selection.toggle(item.id) },
                )
                TriStateToggle(state: binding, presentation: selection.allowsMultiple ? .checkbox : .radio) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.title)
                            .font(theme.typography.body)
                        if let subtitle = item.subtitle {
                            Text(verbatim: subtitle)
                                .font(theme.typography.caption)
                                .foregroundStyle(theme.colors.secondary)
                        }
                    }
                }
                .disabled(item.isDisabled || !selection.canSelect(item.id))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    private func popoverTrigger(searchable: Bool, maxHeight: CGFloat) -> some View {
        let shape = theme.radii.concentricShape(tier: .control)
        return Button {
            isPopoverPresented.toggle()
        } label: {
            HStack(spacing: theme.spacing.xs) {
                selectedSummary
                    .font(theme.typography.body)
                    .foregroundStyle(selection.selectedIDs.isEmpty ? theme.colors.secondary : theme.colors.primary)
                    .lineLimit(1)
                Spacer(minLength: theme.spacing.xs)
                Image(systemName: "chevron.down")
                    .font(theme.typography.caption2)
                    .foregroundStyle(theme.colors.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, theme.spacing.sm)
            .padding(.vertical, theme.spacing.xs + 1)
        }
        .buttonStyle(.plain)
        .surface(.control(), in: shape)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            listPanel(searchable: searchable, maxHeight: maxHeight, dismissOnSingleSelect: !selection.allowsMultiple)
                .frame(minWidth: 220)
                .padding(theme.spacing.xs)
        }
        .accessibilityLabel(Text(title))
    }

    private func comboBoxBody(maxHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            FieldControl(
                title,
                text: $searchText,
                mode: .search(prompt: Text(emptyPrompt), showsClearButton: true) {
                    if let target = selectionModel.focusID ?? eligibleIDs.first {
                        selection.toggle(target)
                        isPopoverPresented = false
                    }
                },
            ) {
                EmptyView()
            } trailing: {
                Button {
                    isPopoverPresented.toggle()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(theme.typography.caption2)
                        .foregroundStyle(theme.colors.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(title))
            }
            .onChange(of: searchText) { _, updated in
                if !updated.isEmpty, !isPopoverPresented {
                    isPopoverPresented = true
                }
            }
            .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
                listPanel(searchable: false, maxHeight: maxHeight, dismissOnSingleSelect: !selection.allowsMultiple)
                    .frame(minWidth: 220)
                    .padding(theme.spacing.xs)
            }
        }
    }

    // --- [LIST_PANEL]

    private func listPanel(searchable: Bool, maxHeight: CGFloat, dismissOnSingleSelect: Bool) -> some View {
        let visible = filteredItems
        let allVisibleSelected = !visible.isEmpty && visible.allSatisfy { item in item.isDisabled || selection.isSelected(item.id) }

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            if searchable {
                FieldControl(
                    .search,
                    text: $searchText,
                    mode: .search(prompt: Text(.search), showsClearButton: true),
                    chrome: .inset,
                )
            }

            SelectableList(
                items,
                selectionModel: selectionModel,
                query: searchText,
                candidate: { item in
                    SearchableCandidate(title: item.title, keywords: item.keywords, subtitle: item.subtitle)
                },
                isSelectable: { item in !item.isDisabled },
                scrollStyle: .fitted(maxHeight: maxHeight),
                onActivate: { item in
                    if selection.allowsMultiple {
                        selection.toggle(item.id)
                    } else {
                        selection.replaceAll(with: [item.id])
                        if dismissOnSingleSelect { isPopoverPresented = false }
                    }
                },
                onSelectionChange: { selected in
                    if selection.selectedIDs != selected {
                        selection.replaceAll(with: selected)
                    }
                },
            ) { item, isSelected, isHighlighted in
                CollectionRow(
                    Text(verbatim: item.title),
                    subtitle: item.subtitle.map { subtitle in Text(verbatim: subtitle) },
                    isSelected: isSelected,
                    isHighlighted: isHighlighted,
                    isEnabled: !item.isDisabled && selection.canSelect(item.id),
                ) {
                    HStack(spacing: theme.spacing.xs) {
                        Image(systemName: isSelected ? "checkmark" : "circle")
                            .font(theme.typography.caption)
                            .foregroundStyle(isSelected ? theme.colors.accent : theme.colors.muted)
                            .opacity(isSelected ? 1 : 0)
                            .frame(width: 14)
                            .accessibilityHidden(true)

                        if let icon = item.systemImage {
                            Image(systemName: icon)
                                .font(theme.typography.callout)
                                .foregroundStyle(!item.isDisabled ? theme.colors.secondary : theme.colors.disabled)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .frame(maxHeight: maxHeight)
            .onChange(of: selection.selectedIDs, initial: true) { _, external in
                if selectionModel.selectedIDs != external {
                    selectionModel.replaceSelection(with: external)
                }
            }

            if selection.allowsMultiple, !visible.isEmpty {
                HStack(spacing: theme.spacing.xs) {
                    Button {
                        let visibleIDs = Set(visible.compactMap { item in item.isDisabled ? nil : item.id })
                        selection.replaceAll(
                            with: allVisibleSelected
                                ? selection.selectedIDs.subtracting(visibleIDs)
                                : selection.selectedIDs.union(visibleIDs)
                        )
                    } label: {
                        Text(allVisibleSelected ? "Deselect Results" : "Select Results", bundle: .module)
                            .font(theme.typography.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.colors.accent)

                    Spacer(minLength: 0)

                    if !selection.selectedIDs.isEmpty {
                        Button {
                            selection.clear()
                        } label: {
                            Text("Clear Selection", bundle: .module)
                                .font(theme.typography.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.colors.secondary)
                    }
                }
                .padding(.horizontal, theme.spacing.xs)
                .padding(.top, theme.spacing.xxs)
            }
        }
    }
}
