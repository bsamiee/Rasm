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
        let selected = selectedIDs
        guard canSelect(id) else { return }
        let updated: Set<ID> =
            switch (self, selected.contains(id)) {
                case (.single, _), (.optional, false): [id]
                case (.optional, true): []
                case (.multiple, true): selected.subtracting([id])
                case (.multiple, false): selected.union([id])
            }
        replaceAll(with: updated)
    }

    public func replaceAll(with ids: Set<ID>) {
        switch self {
            case .single(let binding):
                if let first = ids.first { binding.wrappedValue = first }
            case .optional(let binding):
                binding.wrappedValue = ids.first
            case .multiple(let binding, let limit):
                let bounded = limit.map { maxCount in Set(ids.prefix(max(0, maxCount))) } ?? ids
                binding.wrappedValue = bounded
        }
    }

    public func clear() {
        replaceAll(with: [])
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
    @State private var highlightedID: ID?
    @FocusState private var focusedSegment: ID?
    @FocusState private var triggerFocused: Bool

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
        self.emptyPrompt = emptyPrompt ?? LocalizedStringResource("Select", bundle: .module)
        _selectionModel = State(
            initialValue: SelectionModel<ID>(
                selectedIDs: selection.selectedIDs,
                selectionLimit: selection.allowsMultiple ? selection.selectionLimit : nil,
                allowsMultipleSelection: selection.allowsMultiple,
                allowsEmptySelection: selection.allowsEmpty,
            )
        )
    }

    private var searchQuery: String {
        if case .comboBox = presentation, !selection.allowsMultiple,
            items.contains(where: { item in item.title == searchText && selection.isSelected(item.id) })
        {
            return ""
        }
        return searchText
    }

    private var filteredItems: [OptionItem<ID>] {
        let matcher = SearchMatcher(searchQuery, locale: locale)
        guard !matcher.isEmpty else { return items }
        return matcher.ranked(items) { item in
            (title: item.title, keywords: item.keywords, subtitle: item.subtitle)
        }
    }

    private func eligibleIDs(in items: [OptionItem<ID>]) -> [ID] {
        items.compactMap { item in !item.isDisabled && selection.canSelect(item.id) ? item.id : nil }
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
        Group {
            switch presentation {
                case .menu:
                    menuBody
                case .segmented:
                    segmentedBody
                case .radioGroup:
                    radioGroupBody
                case .inlineList(let searchable, let maxHeight):
                    listPanel(visible: filteredItems, searchable: searchable, maxHeight: maxHeight, dismissOnSingleSelect: false)
                case .popover(let searchable, let maxHeight):
                    popoverTrigger(visible: filteredItems, searchable: searchable, maxHeight: maxHeight)
                case .comboBox(let maxHeight):
                    comboBoxBody(visible: filteredItems, maxHeight: maxHeight)
            }
        }
        .trackFocusModality()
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
                Button(LocalizedStringResource("Clear Selection", bundle: .module)) {
                    selection.clear()
                }
            }
        } label: {
            dropdownLabel(symbol: "chevron.up.chevron.down")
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
                    .focusVisibleRing(isFocused: focusedSegment == item.id)
                }
                .buttonStyle(.plain)
                .focused($focusedSegment, equals: item.id)
                .focusEffectDisabled()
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
                let binding = Binding<SelectionState>(
                    get: { selection.isSelected(item.id) ? .selected : .unselected },
                    set: { state in
                        if selection.isSelected(item.id) != (state == .selected) { selection.toggle(item.id) }
                    },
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

    private func popoverTrigger(visible: [OptionItem<ID>], searchable: Bool, maxHeight: CGFloat) -> some View {
        let shape = theme.radii.concentricShape(tier: .control)
        return Button {
            isPopoverPresented.toggle()
        } label: {
            dropdownLabel(symbol: "chevron.down")
                .focusVisibleRing(isFocused: triggerFocused)
        }
        .buttonStyle(.plain)
        .focused($triggerFocused)
        .focusEffectDisabled()
        .surface(.control(), in: shape)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            listPanel(visible: visible, searchable: searchable, maxHeight: maxHeight, dismissOnSingleSelect: !selection.allowsMultiple)
                .frame(minWidth: 220)
                .padding(theme.spacing.xs)
        }
        .accessibilityLabel(Text(title))
    }

    private func dropdownLabel(symbol: String) -> some View {
        HStack(spacing: theme.spacing.xs) {
            selectedSummary
                .font(theme.typography.body)
                .foregroundStyle(selection.selectedIDs.isEmpty ? theme.colors.secondary : theme.colors.primary)
                .lineLimit(1)
            Spacer(minLength: theme.spacing.xs)
            Image(systemName: symbol)
                .font(theme.typography.caption2)
                .foregroundStyle(theme.colors.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, theme.spacing.sm)
        .padding(.vertical, theme.spacing.xs)
    }

    private func comboBoxBody(visible: [OptionItem<ID>], maxHeight: CGFloat) -> some View {
        FieldControl(
            title,
            text: $searchText,
            mode: .search(prompt: Text(emptyPrompt), showsClearButton: true) {
                activateHighlighted(in: visible, dismissOnSingleSelect: !selection.allowsMultiple)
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
        .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
            moveHighlight(press, in: visible)
        }
        .onChange(of: searchText) { _, updated in
            if !updated.isEmpty, !isPopoverPresented, !items.contains(where: { item in item.title == updated && selection.isSelected(item.id) }) {
                isPopoverPresented = true
            }
        }
        .onChange(of: selection.selectedIDs, initial: true) { _, ids in
            if !selection.allowsMultiple {
                searchText = items.first(where: { item in ids.contains(item.id) })?.title ?? ""
            }
        }
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            listPanel(visible: visible, searchable: false, maxHeight: maxHeight, dismissOnSingleSelect: !selection.allowsMultiple)
                .frame(minWidth: 220)
                .padding(theme.spacing.xs)
        }
    }

    private func moveHighlight(_ press: KeyPress, in visible: [OptionItem<ID>]) -> KeyPress.Result {
        guard isEnabled, press.modifiers.isDisjoint(with: [.command, .control]) else { return .ignored }
        let ids = eligibleIDs(in: visible)
        guard let next = RovingFocus.step(in: ids, current: highlightedID, offset: press.key == .downArrow ? 1 : -1) else { return .ignored }
        highlightedID = next
        if case .comboBox = presentation { isPopoverPresented = true }
        return .handled
    }

    private func activateHighlighted(in visible: [OptionItem<ID>], dismissOnSingleSelect: Bool) {
        let eligible = eligibleIDs(in: visible)
        guard let target = highlightedID.flatMap({ eligible.contains($0) ? $0 : nil }) ?? eligible.first else { return }
        selection.toggle(target)
        if dismissOnSingleSelect { isPopoverPresented = false }
    }

    // --- [LIST_PANEL]

    private func listPanel(visible: [OptionItem<ID>], searchable: Bool, maxHeight: CGFloat, dismissOnSingleSelect: Bool) -> some View {
        let selectable = visible.filter { item in !item.isDisabled }
        let allVisibleSelected = !selectable.isEmpty && selectable.allSatisfy { item in selection.isSelected(item.id) }

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            if searchable {
                FieldControl(
                    .search,
                    text: $searchText,
                    mode: .search(prompt: Text(.search), showsClearButton: true) {
                        activateHighlighted(in: visible, dismissOnSingleSelect: dismissOnSingleSelect)
                    },
                    chrome: .inset,
                )
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                    moveHighlight(press, in: visible)
                }
            }

            SelectableList(
                items,
                selectionModel: selectionModel,
                visibleItems: visible,
                isSelectable: { item in !item.isDisabled && selection.canSelect(item.id) },
                maxFittedHeight: maxHeight,
                highlightedID: $highlightedID,
                onActivate: { item in
                    if selection.allowsMultiple {
                        if !selection.isSelected(item.id) { selection.toggle(item.id) }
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
            .onChange(of: selection.selectedIDs, initial: true) { _, external in
                if selectionModel.selectedIDs != external {
                    selectionModel.replaceSelection(with: external)
                }
            }

            if selection.allowsMultiple, !selectable.isEmpty {
                HStack(spacing: theme.spacing.xs) {
                    Button {
                        if allVisibleSelected {
                            selection.replaceAll(with: selection.selectedIDs.subtracting(selectable.map(\.id)))
                        } else {
                            let remaining = selectable.filter { item in !selection.isSelected(item.id) }.map(\.id)
                            let capacity = selection.selectionLimit.map { max(0, $0 - selection.selectedIDs.count) } ?? remaining.count
                            selection.replaceAll(with: selection.selectedIDs.union(remaining.prefix(capacity)))
                        }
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
