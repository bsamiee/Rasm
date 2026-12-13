public import Foundation
internal import OrderedCollections
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum OptionSelection<ID: Hashable & Sendable>: ~Sendable {
    case single(Binding<ID>)
    case optional(Binding<ID?>)
    case multiple(Binding<Set<ID>>, limit: Int? = nil)

    var allowsMultiple: Bool {
        switch self {
        case .multiple: true
        case .single, .optional: false
        }
    }

    var allowsEmpty: Bool {
        switch self {
        case .single: false
        case .optional, .multiple: true
        }
    }

    var selectionLimit: Int? {
        switch self {
        case .single, .optional: 1
        case .multiple(_, let limit): limit.map { max(0, $0) }
        }
    }

    var selectedIDs: Set<ID> {
        switch self {
        case .single(let binding): [binding.wrappedValue]
        case .optional(let binding): binding.wrappedValue.map { [$0] } ?? []
        case .multiple(let binding, _): binding.wrappedValue
        }
    }

    func isSelected(_ id: ID) -> Bool {
        switch self {
        case .single(let binding): binding.wrappedValue == id
        case .optional(let binding): binding.wrappedValue == id
        case .multiple(let binding, _): binding.wrappedValue.contains(id)
        }
    }

    func canSelect(_ id: ID) -> Bool {
        switch self {
        case .multiple(let binding, let limit?): binding.wrappedValue.contains(id) || binding.wrappedValue.count < max(0, limit)
        case .multiple(_, nil), .single, .optional: true
        }
    }

    func toggle(_ id: ID, transaction: Transaction = .init()) {
        switch self {
        case .single(let binding) where binding.wrappedValue != id: binding.transaction(transaction).wrappedValue = id
        case .single: break
        case .optional(let binding): binding.transaction(transaction).wrappedValue = binding.wrappedValue == id ? nil : id
        case .multiple(let binding, let limit):
            let current = binding.wrappedValue
            switch (current.firstIndex(of: id), limit) {
            case (.some, _): binding.transaction(transaction).wrappedValue = current.subtracting([id])
            case (nil, nil): binding.transaction(transaction).wrappedValue = current.union([id])
            case (nil, let limit?) where current.count < limit: binding.transaction(transaction).wrappedValue = current.union([id])
            case (nil, .some): break
            }
        }
    }

    func clear() {
        switch self {
        case .single: break
        case .optional(let binding): binding.wrappedValue = nil
        case .multiple(let binding, _): binding.wrappedValue = []
        }
    }

    fileprivate func bulkSelection(in ordered: [ID]) -> (title: LocalizedStringResource, update: Set<ID>?, clear: Bool)? {
        switch self {
        case .multiple(let binding, _) where !ordered.isEmpty:
            let current = binding.wrappedValue
            let unselected = ordered.lazy.filter { !current.contains($0) }
            let selects = !unselected.isEmpty
            let capacity = (selectionLimit ?? .max) - current.count
            let next = selects ? current.union(unselected.prefix(max(0, capacity))) : current.subtracting(ordered)
            let title = selects ? LocalizedStringResource("Select Results", bundle: .module) : LocalizedStringResource("Deselect Results", bundle: .module)
            return (title, next == current ? nil : next, !selects)
        case .single, .optional, .multiple: return nil
        }
    }

    fileprivate func applyBulkSelection(in ordered: [ID], selectOnly: Bool = false) -> Bool {
        let update = bulkSelection(in: ordered).flatMap { action in selectOnly && action.clear ? nil : action.update }
        switch (self, update) {
        case (.multiple(let binding, _), let update?):
            binding.wrappedValue = update
            return true
        default: return false
        }
    }
}

public enum OptionPresentation: Hashable, Sendable {
    case menu
    case segmented
    case radioGroup
    case inlineList(searchable: Bool = false, maxHeight: CGFloat = PanelMetrics.standard.fallbackHeight)
    case popover(searchable: Bool = true, maxHeight: CGFloat = PanelMetrics.standard.dialogMinWidth)
    case comboBox(maxHeight: CGFloat = PanelMetrics.standard.fallbackHeight)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OptionItem<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let subtitle: LocalizedStringResource?
    public let keywords: [String]
    public let systemImage: String?
    public let isDisabled: Bool
    public let children: [Self]?

    public init(
        id: ID, title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, keywords: [String] = [], systemImage: String? = nil, isDisabled: Bool = false, children: [Self]? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.systemImage = systemImage
        self.isDisabled = isDisabled
        self.children = children
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LocalizedStringResource {
    func resolved(in locale: Locale) -> String {
        var resource = self
        resource.locale = locale
        return String(localized: resource)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct OptionControl<ID: Hashable & Sendable, Accessory: View>: View {
    // --- [STATE]

    private enum Dropdown: Equatable { case closed, open, returningFocus }

    private let title: LocalizedStringResource
    private let items: [OptionItem<ID>]
    private let hierarchy: ListHierarchy<OptionItem<ID>>
    private let selection: OptionSelection<ID>
    private let presentation: OptionPresentation
    private let emptyPrompt: LocalizedStringResource
    private let accessory: (OptionItem<ID>) -> Accessory

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @State private var draft: String?
    @State private var dropdown = Dropdown.closed
    @State private var expanded: Set<ID> = []
    @State private var highlightedID: ID?
    @State private var comboFocused = false
    @State private var segmentFrames: [ID: CGRect] = [:]
    @State private var segmentPreview: ID?
    @Namespace private var segmentTrack
    @FocusState private var focusedSegment: ID?
    @FocusState private var triggerFocused: Bool

    private var dropdownPresentation: Binding<Bool> { Binding(get: { dropdown == .open }, set: { shown in dropdown = shown ? .open : dropdown == .open ? .closed : dropdown }) }

    public init(
        _ title: LocalizedStringResource, items: [OptionItem<ID>], selection: OptionSelection<ID>, presentation: OptionPresentation = .menu, emptyPrompt: LocalizedStringResource? = nil,
        @ContentBuilder accessory: @escaping (OptionItem<ID>) -> Accessory
    ) {
        self.title = title
        self.items = items
        hierarchy = ListHierarchy(items, children: \.children)
        self.selection = selection
        self.presentation = presentation
        self.emptyPrompt = emptyPrompt ?? LocalizedStringResource("Select", bundle: .module)
        self.accessory = accessory
    }

    private var leaves: [OptionItem<ID>] { hierarchy.rows.values.lazy.filter { !$0.isBranch }.map(\.item) }

    private var selectedItems: [OptionItem<ID>] {
        let selected = selection.selectedIDs
        return leaves.filter { selected.contains($0.id) }
    }

    private func selectedSummary(_ selected: [OptionItem<ID>]) -> Text {
        switch selected.first {
        case nil: Text(emptyPrompt)
        case let first? where selected.count == 1: Text(first.title)
        case let first?: Text("\(Text(first.title)) +\(selected.count - 1, format: .number)", bundle: .module)
        }
    }

    private func isEnabledInHierarchy(_ item: OptionItem<ID>) -> Bool { !item.isDisabled && !hierarchy.ancestors(of: item.id).contains { hierarchy.rows[$0]?.item.isDisabled == true } }

    private func isAvailable(_ item: OptionItem<ID>) -> Bool { item.children == nil && isEnabledInHierarchy(item) }

    private func canActivate(_ item: OptionItem<ID>) -> Bool { isEnabled && isAvailable(item) && selection.canSelect(item.id) }

    private func activate(_ id: ID, dismiss: Bool = false, transaction: Transaction = .init()) {
        switch hierarchy.rows[id] {
        case let row? where canActivate(row.item):
            selection.toggle(id, transaction: transaction)
            switch (dropdown, selection) {
            case (.open, .single) where dismiss, (.open, .optional) where dismiss: dropdown = .returningFocus
            default: break
            }
        case .some, nil: break
        }
    }

    // --- [BODY]

    public var body: some View {
        Group {
            switch presentation {
            case .menu: menu
            case .segmented: segmented
            case .radioGroup: radioGroup
            case .inlineList(let searchable, let maxHeight): list(searchable: searchable, maxHeight: maxHeight, dismiss: false)
            case .popover(let searchable, let maxHeight):
                let shape = theme.surfaceShape(.control)
                Button {
                    dropdown = .open
                } label: {
                    dropdownLabel(symbol: "chevron.down")
                }.buttonStyle(.plain).focused($triggerFocused).focusEffectDisabled().focusVisibleRing(isFocused: triggerFocused, in: shape).surface(.control(), in: shape).accessibilityLabel(
                    Text(title)
                ).accessibilityValue(selectedSummary(selectedItems)).popover(isPresented: dropdownPresentation, arrowEdge: .bottom) {
                    list(searchable: searchable, maxHeight: maxHeight, dismiss: true).frame(minWidth: theme.panels.popoverMinWidth).padding(theme.spacing.xs)
                }
            case .comboBox(let maxHeight): comboBox(maxHeight: maxHeight)
            }
        }.onChange(of: dropdown) { _, state in
            switch state {
            case .open: break
            case .closed, .returningFocus:
                draft = nil
                highlightedID = nil
                switch (state, presentation) {
                case (.returningFocus, .comboBox) where isEnabled: comboFocused = true
                case (.returningFocus, .popover) where isEnabled: triggerFocused = true
                default: break
                }
            }
        }.onChange(of: isEnabled) { _, enabled in dropdown = enabled ? dropdown : .closed }
    }

    // --- [PRESENTATIONS]

    private var menu: some View {
        Menu {
            OptionMenuRows(hierarchy: hierarchy, parent: nil, selection: selection, canActivate: canActivate) { activate($0) }
            (selection.allowsEmpty && !selection.selectedIDs.isEmpty ? LocalizedStringResource("Clear Selection", bundle: .module) : nil).map { label in
                Group {
                    Divider()
                    Button(label, action: selection.clear)
                }
            }
        } label: {
            dropdownLabel(symbol: "chevron.up.chevron.down")
        }.menuStyle(.button).buttonStyle(.borderless).surface(.control(), in: theme.surfaceShape(.control)).accessibilityLabel(Text(title)).accessibilityValue(selectedSummary(selectedItems))
    }

    private func dropdownLabel(symbol: String) -> some View {
        let selected = selectedItems
        return HStack(spacing: theme.spacing.xs) {
            selectedSummary(selected).font(theme.typography.body).foregroundStyle(selected.isEmpty ? theme.colors.secondary : theme.colors.primary).lineLimit(1)
            Spacer(minLength: theme.spacing.xs)
            Image(systemName: symbol).font(theme.typography.caption2).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
        }.padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs)
    }

    @ContentBuilder private var segmented: some View {
        let shape = theme.surfaceShape(.control)
        switch selection {
        case .single(let binding) where hierarchy.rows[binding.wrappedValue]?.isBranch == false:
            Picker(selection: Binding(get: { binding.wrappedValue }, set: { id, transaction in activate(id, transaction: transaction) })) {
                ForEach(leaves) { item in
                    HStack {
                        optionLabel(item)
                        accessory(item)
                    }.tag(item.id).disabled(!canActivate(item))
                }
            } label: {
                Text(title)
            }.pickerStyle(.segmented).labelsHidden()
        case .single, .optional, .multiple:
            let track = segmentTrack
            let items = leaves
            let eligible = items.filter(canActivate).map(\.id)
            HStack(spacing: theme.spacing.xxs) {
                ForEach(items) { item in
                    let selected = selection.isSelected(item.id)
                    let previewed = segmentPreview == item.id
                    Button {
                        activate(item.id)
                    } label: {
                        HStack(spacing: theme.spacing.xxs) {
                            optionLabel(item)
                            accessory(item)
                        }.font(theme.typography.callout).lineLimit(1).foregroundStyle(selected ? theme.colors.primary : theme.colors.secondary).padding(.horizontal, theme.spacing.sm).padding(
                            .vertical, theme.spacing.xs
                        ).surface(selected ? .selection(strength: .selected) : previewed ? .selection(strength: .highlight) : .opaque(.canvas), in: shape).focusVisibleRing(
                            isFocused: focusedSegment == item.id, in: shape)
                    }.buttonStyle(.plain).focused($focusedSegment, equals: item.id).focusEffectDisabled().disabled(!canActivate(item)).accessibilityAddTraits(selected ? .isSelected : [])
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .named(track))
                        } action: { frame in
                            segmentFrames[item.id] = frame
                        }.onDisappear { segmentFrames[item.id] = nil }
                }
            }.padding(theme.spacing.xxs).coordinateSpace(.named(track)).surface(.control(), in: shape).pointerDrag(
                Drag.Configuration(axisLock: .horizontal), coordinateSpace: .named(track), isEnabled: !eligible.isEmpty
            ) { transition in
                let target = transition.sample.flatMap { sample in
                    eligible.contains { segmentFrames[$0]?.contains(sample.startLocation) == true } ? eligible.first { segmentFrames[$0]?.contains(sample.location) == true } : nil
                }
                switch transition.phase {
                case .active: segmentPreview = target
                case .ended:
                    segmentPreview = nil
                    switch target {
                    case let id?:
                        focusedSegment = id
                        activate(id)
                    case nil: break
                    }
                case .cancelled: segmentPreview = nil
                case .idle, .pending: break
                }
            }.onRovingMoveCommand(axes: .horizontal) { delta in
                let next: ID? =
                    switch delta {
                    case .left: RovingFocus.step(in: eligible, current: focusedSegment, offset: -1)
                    case .right: RovingFocus.step(in: eligible, current: focusedSegment, offset: 1)
                    case .home: eligible.first
                    case .end: eligible.last
                    default: nil
                    }
                return next.map { id in
                    focusedSegment = id
                    return true
                } ?? false
            }.motionAnimation(.micro, value: selection.selectedIDs).accessibilityElement(children: .contain).accessibilityLabel(Text(title))
        }
    }

    @ContentBuilder private var radioGroup: some View {
        switch selection {
        case .single(let binding):
            Picker(selection: Binding(get: { binding.wrappedValue }, set: { id, transaction in activate(id, transaction: transaction) })) {
                ForEach(leaves) { item in radioRowLabel(item).tag(item.id).disabled(!canActivate(item)) }
            } label: {
                Text(title)
            }.pickerStyle(.radioGroup).labelsHidden()
        case .optional(let binding):
            Picker(
                selection: Binding<ID?>(
                    get: { binding.wrappedValue },
                    set: { id, transaction in
                        switch id {
                        case let selected?: activate(selected, transaction: transaction)
                        case nil: selection.clear()
                        }
                    })
            ) {
                ForEach(leaves) { item in radioRowLabel(item).tag(Optional(item.id)).disabled(!canActivate(item)) }
            } label: {
                Text(title)
            }.pickerStyle(.radioGroup).labelsHidden()
        case .multiple:
            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                ForEach(leaves) { item in
                    let checked = Binding<Bool>(get: { selection.isSelected(item.id) }, set: { _, transaction in activate(item.id, transaction: transaction) })
                    Toggle(isOn: checked) { radioRowLabel(item) }.toggleStyle(.checkbox).disabled(!canActivate(item))
                }
            }.accessibilityElement(children: .contain).accessibilityLabel(Text(title))
        }
    }

    private func radioRowLabel(_ item: OptionItem<ID>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                optionLabel(item).font(theme.typography.body)
                item.subtitle.map { Text($0).font(theme.typography.caption).foregroundStyle(theme.colors.secondary) }
            }
            accessory(item)
        }
    }

    private func optionLabel(_ item: OptionItem<ID>) -> some View {
        Label {
            Text(item.title)
        } icon: {
            item.systemImage.map { Image(systemName: $0).accessibilityHidden(true) }
        }
    }

    // --- [SEARCH]

    private func comboBox(maxHeight: CGFloat) -> some View {
        let text = Binding(
            get: { draft ?? (selection.allowsMultiple ? "" : selectedItems.first?.title.resolved(in: locale) ?? "") },
            set: { typed in
                draft = typed
                highlightedID = nil
                dropdown = isEnabled ? .open : .closed
            })
        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            tokenStrip
            FieldControl(title, mode: .plain(text, prompt: Text(emptyPrompt)), focus: $comboFocused) {
                Image(systemName: "magnifyingglass").foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            } trailing: {
                (draft?.isEmpty == false ? LocalizedStringResource("Clear search", bundle: .module) : nil).map { title in
                    FieldClearButton(label: title) {
                        text.wrappedValue = ""
                        comboFocused = true
                    }
                }
                Button {
                    switch dropdown {
                    case .open: dropdown = .returningFocus
                    case .closed, .returningFocus:
                        comboFocused = true
                        dropdown = .open
                    }
                } label: {
                    Image(systemName: "chevron.down").font(theme.typography.caption2).foregroundStyle(theme.colors.secondary)
                }.buttonStyle(.plain).accessibilityLabel(Text(title))
            }.onSubmit {
                let canSubmit = isEnabled && !fieldHasMarkedText
                switch dropdown {
                case .open where canSubmit: activateHighlighted(query: draft ?? "", dismiss: true)
                case .closed where canSubmit, .returningFocus where canSubmit: dropdown = .open
                default: break
                }
            }.onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { moveHighlight($0, query: draft ?? "", opens: true) }.onKeyPress(.escape, action: dismissWithEscape).onKeyPress(
                .delete
            ) { text.wrappedValue.isEmpty && !fieldHasMarkedText && removeLastToken() ? .handled : .ignored }.popover(isPresented: dropdownPresentation, arrowEdge: .bottom) {
                list(searchable: false, maxHeight: maxHeight, dismiss: true, showsTokens: false).frame(minWidth: theme.panels.popoverMinWidth).padding(theme.spacing.xs)
            }
        }
    }

    private func dismissWithEscape() -> KeyPress.Result {
        switch dropdown {
        case .open where !fieldHasMarkedText:
            dropdown = .returningFocus
            return .handled
        case .open, .closed, .returningFocus: return .ignored
        }
    }

    private func matching(_ query: String) -> [OptionItem<ID>]? {
        let matcher = SearchMatcher(query, locale: locale)
        return matcher.isEmpty
            ? nil
            : matcher.ranked(leaves) { item in
                let ancestry = hierarchy.ancestors(of: item.id).compactMap { hierarchy.rows[$0]?.item.title.resolved(in: locale) }
                return SearchableCandidate(title: item.title.resolved(in: locale), keywords: item.keywords + ancestry, subtitle: item.subtitle?.resolved(in: locale))
            }
    }

    private func eligibleIDs(query: String) -> [ID] {
        let candidates = matching(query) ?? hierarchy.visible(expanded: expanded).map(\.item)
        return candidates.compactMap { canActivate($0) ? $0.id : nil }
    }

    private func moveHighlight(_ press: KeyPress, query: String, opens: Bool) -> KeyPress.Result {
        let eligible = isEnabled && press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) && !fieldHasMarkedText ? eligibleIDs(query: query) : []
        let step = press.key == .downArrow ? 1 : -1
        return RovingFocus.step(in: eligible, current: highlightedID, offset: step).map { next in
            highlightedID = next
            dropdown = opens ? .open : dropdown
            return .handled
        } ?? .ignored
    }

    private func activateHighlighted(query: String, dismiss: Bool) {
        let eligible = eligibleIDs(query: query)
        switch highlightedID.flatMap({ eligible.contains($0) ? $0 : nil }) ?? eligible.first {
        case let target?: activate(target, dismiss: dismiss)
        case nil: break
        }
    }

    private func removeLastToken() -> Bool {
        let last = selection.allowsMultiple ? selectedItems.last(where: canActivate) : nil
        return last.map { item in
            activate(item.id)
            return true
        } ?? false
    }

    private var tokenStrip: some View {
        let selected = selection.allowsMultiple ? selectedItems : []
        return FlowLayout(spacing: theme.spacing.xs, lineSpacing: theme.spacing.xs) {
            ForEach(selected) { item in
                let remove: @MainActor () -> Void = { activate(item.id) }
                Badge(Text(item.title), tone: .accent, isSelected: true, onRemove: canActivate(item) ? remove : nil) { item.systemImage.map { Image(systemName: $0).accessibilityHidden(true) } }
            }
        }
    }

    // --- [LIST]

    private func bulkOptionIDs(matching matches: [OptionItem<ID>]?) -> [ID] {
        selection.allowsMultiple ? (matches ?? hierarchy.visible(expanded: expanded).map(\.item)).lazy.filter(isAvailable).map(\.id) : []
    }

    private func list(searchable: Bool, maxHeight: CGFloat, dismiss: Bool, showsTokens: Bool = true) -> some View {
        let query = Binding(get: { draft ?? "" }, set: { draft = $0 })
        let matches = matching(query.wrappedValue)
        let available = bulkOptionIDs(matching: matches)
        let bulk = selection.bulkSelection(in: available)
        let selected = selection.selectedIDs
        let clearLabel = selection.allowsEmpty && !selected.isEmpty ? LocalizedStringResource("Clear Selection", bundle: .module) : nil
        let search =
            searchable
            ? FieldControl(.search, mode: .search(query, onSubmit: { activateHighlighted(query: query.wrappedValue, dismiss: dismiss) }), chrome: .inset, initiallyFocused: dismiss).onKeyPress(
                keys: [.upArrow, .downArrow], phases: [.down, .repeat]
            ) { moveHighlight($0, query: query.wrappedValue, opens: false) }.onKeyPress(.delete) { query.wrappedValue.isEmpty && !fieldHasMarkedText && removeLastToken() ? .handled : .ignored } : nil

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            search
            showsTokens ? tokenStrip : nil

            SelectableList(
                matches ?? items, selection: .activation(selected: selected), selectionKey: \.id, children: matches == nil ? \.children : nil, expanded: $expanded, isSelectable: canActivate,
                isExpandable: isEnabledInHierarchy, maxFittedHeight: maxHeight, highlightedID: $highlightedID, onActivate: { activate($0.id, dismiss: dismiss) },
                onSelectAll: selection.allowsMultiple ? { @MainActor @Sendable in selection.applyBulkSelection(in: bulkOptionIDs(matching: matching(query.wrappedValue)), selectOnly: true) } : nil
            ) { item, selected, highlighted in
                CollectionRow(Text(item.title), subtitle: item.subtitle.map { Text($0) }, isSelected: selected, isHighlighted: highlighted) {
                    HStack(spacing: theme.spacing.xs) {
                        Image(systemName: "checkmark").font(theme.typography.caption).foregroundStyle(theme.colors.accent).opacity(selected ? 1 : 0).accessibilityHidden(true)
                        item.systemImage.map { Image(systemName: $0).font(theme.typography.callout).accessibilityHidden(true) }
                    }
                } accessory: {
                    accessory(item)
                }
            }

            switch (bulk, clearLabel) {
            case (nil, nil): EmptyView()
            default:
                HStack(spacing: theme.spacing.xs) {
                    bulk.map { action in Button(action.title) { _ = selection.applyBulkSelection(in: available) }.disabled(action.update == nil) }
                    Spacer(minLength: 0)
                    clearLabel.map { label in Button(label, action: selection.clear) }
                }.buttonStyle(.plain).font(theme.typography.caption).padding(.horizontal, theme.spacing.xs)
            }
        }.onKeyPress(.escape) { dismiss ? dismissWithEscape() : .ignored }
    }
}

extension OptionControl where Accessory == EmptyView {
    public init(_ title: LocalizedStringResource, items: [OptionItem<ID>], selection: OptionSelection<ID>, presentation: OptionPresentation = .menu, emptyPrompt: LocalizedStringResource? = nil) {
        self.init(title, items: items, selection: selection, presentation: presentation, emptyPrompt: emptyPrompt) { _ in EmptyView() }
    }
}

private struct OptionMenuRows<ID: Hashable & Sendable>: View {
    let hierarchy: ListHierarchy<OptionItem<ID>>
    let parent: ID?
    let selection: OptionSelection<ID>
    let canActivate: (OptionItem<ID>) -> Bool
    let activate: (ID) -> Void

    var body: some View {
        ForEach(hierarchy.children(of: parent).elements, id: \.self) { id in
            hierarchy.rows[id].map { entry in
                Group {
                    switch entry.item.children {
                    case .some:
                        Menu {
                            Self(hierarchy: hierarchy, parent: id, selection: selection, canActivate: canActivate, activate: activate)
                        } label: {
                            label(entry.item)
                        }.disabled(entry.item.isDisabled || hierarchy.children(of: id).isEmpty)
                    case nil:
                        Button {
                            activate(id)
                        } label: {
                            label(entry.item, selected: selection.isSelected(id))
                        }.disabled(!canActivate(entry.item)).accessibilityAddTraits(selection.isSelected(id) ? .isSelected : [])
                    }
                }
            }
        }
    }

    private func label(_ item: OptionItem<ID>, selected: Bool = false) -> some View {
        Label {
            Text(item.title)
        } icon: {
            (selected ? "checkmark" : item.systemImage).map { Image(systemName: $0).accessibilityHidden(true) }
        }
    }
}
