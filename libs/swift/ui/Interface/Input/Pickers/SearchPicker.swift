internal import AppKit
internal import Color
public import CoreFoundation
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
public import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct SearchPickerMetrics: Hashable, Sendable {
    public var minimumWidth: CGFloat?
    public var idealWidth: CGFloat?
    public var maximumHeight: CGFloat?
    public var spacing: CGFloat?
    public var corners: CornerRadii.Tier = .control
    public var disclosureSymbol: String = "chevron.down"
    public var selectionSymbol: String = "checkmark"
    public var arrowEdge: Edge?
    public var surface: SurfaceStyle.Tier? = .control()
}

public enum SearchPickerStyle: Hashable, Sendable {
    case inline(isSearchable: Bool = true)
    case popover(isSearchable: Bool = true)
    case comboBox
}

public struct SearchPicker<Item: Identifiable, Content: View>: View where Item.ID: Sendable {
    private let title: LocalizedStringResource
    private let prompt: LocalizedStringResource
    private let selection: OptionSelection<Item.ID>
    private let catalog: OptionCatalog<Item, Content>

    public init(
        _ title: LocalizedStringResource, _ items: [Item], children: (Item) -> [Item]? = { _ in nil }, selection: Binding<Item.ID>, prompt: LocalizedStringResource? = nil,
        option: (Item) -> PickerOption<Content>
    ) { self.init(title, items, children: children, selection: OptionSelection(selection), prompt: prompt, option: option) }

    public init(
        _ title: LocalizedStringResource, _ items: [Item], children: (Item) -> [Item]? = { _ in nil }, selection: Binding<Item.ID?>, prompt: LocalizedStringResource? = nil,
        option: (Item) -> PickerOption<Content>
    ) { self.init(title, items, children: children, selection: OptionSelection(selection), prompt: prompt, option: option) }

    public init(
        _ title: LocalizedStringResource, _ items: [Item], children: (Item) -> [Item]? = { _ in nil }, selection: Binding<Set<Item.ID>>, limit: Int? = nil, prompt: LocalizedStringResource? = nil,
        option: (Item) -> PickerOption<Content>
    ) { self.init(title, items, children: children, selection: OptionSelection(selection, limit: limit), prompt: prompt, option: option) }

    private init(
        _ title: LocalizedStringResource, _ items: [Item], children: (Item) -> [Item]?, selection: OptionSelection<Item.ID>, prompt: LocalizedStringResource?, option: (Item) -> PickerOption<Content>
    ) {
        (self.title, self.prompt, self.selection) = (title, prompt ?? .select, selection)
        catalog = OptionCatalog(items, children: children, option: option)
    }

    var optionCount: Int { catalog.entries.count { !$0.isBranch } }

    public var body: some View { SearchLocaleReader { locale in OptionListing(title: title, prompt: prompt, selection: selection, catalog: catalog, locale: locale) } }
}

private struct OptionCatalog<Item: Identifiable, Content: View> where Item.ID: Sendable {
    let outline: Outline<Item>
    let entries: [OptionSearch<Item.ID>.Entry]
    private let options: [Item.ID: PickerOption<Content>]

    init(_ items: [Item], children: (Item) -> [Item]?, option: (Item) -> PickerOption<Content>) {
        let outline = Outline(items, children: children)
        var options: [Item.ID: PickerOption<Content>] = [:]
        entries = outline.rows.map { row in
            let resolved = option(row.item).inheriting(row.parent.flatMap { options[$0] })
            options[row.id] = resolved
            return OptionSearch<Item.ID>.Entry(id: row.id, parent: row.parent, isBranch: row.isBranch, text: resolved.text)
        }
        self.outline = outline
        self.options = options
    }

    subscript(id: Item.ID) -> PickerOption<Content>? { options[id] }

    func title(of id: Item.ID?) -> String? { id.flatMap { options[$0]?.text.title } }
    func isOffered(_ id: Item.ID) -> Bool { options[id]?.isOffered == true }
    func chosen(_ ids: Set<Item.ID>) -> [Item.ID] { (ids.count > 1 ? Array(outline.ids.lazy.filter(ids.contains)) : Array(ids)).filter { outline[$0]?.isBranch == false } }
}

private struct OptionListing<Item: Identifiable, Content: View>: View where Item.ID: Sendable {
    let title: LocalizedStringResource
    let prompt: LocalizedStringResource
    let selection: OptionSelection<Item.ID>
    let catalog: OptionCatalog<Item, Content>
    let locale: Locale

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.searchMatching) private var matching
    @Environment(\.searchPickerStyle) private var style
    @Environment(\.searchPickerMetrics) private var metrics

    @State private var search = OptionSearch<Item.ID>()
    @State private var query: String?
    @State private var expanded: Set<Item.ID> = []
    @State private var highlighted: Item.ID?
    @State private var isOpen = false

    @FocusState private var isFocused: Bool
    @FocusState private var isSearching: Bool

    private var list: OptionList<Item> {
        OptionList(
            catalog.outline, matching: search.ids(matching: query, in: catalog.entries, locale: locale, using: matching), expanded: expanded, isOffered: catalog.isOffered,
            canSelect: isEnabled ? selection.canSelect : { _ in false })
    }

    private var isUnsearched: Bool { query?.isEmpty != false }
    private var chosen: [Item.ID] { catalog.chosen(selection.ids) }
    private var spacing: CGFloat { metrics.spacing ?? theme.spacing.xs }

    var body: some View {
        Group {
            switch style {
            case .inline(let isSearchable): options(isSearchable: isSearchable)
            case .popover(let isSearchable):
                let shape = theme.surfaceShape(metrics.corners)
                let selected = chosen
                let summary = summary(of: selected)
                Button {
                    open()
                } label: {
                    HStack(spacing: spacing) {
                        summary.font(theme.typography.body).foregroundStyle(.theme(selected.isEmpty ? .secondary : .primary)).lineLimit(1)
                        Spacer(minLength: spacing)
                        Image(systemName: metrics.disclosureSymbol).font(theme.typography.caption2).foregroundStyle(.theme(.secondary)).accessibilityHidden(true)
                    }.padding(.horizontal, theme.spacing.sm).padding(.vertical, spacing)
                }.buttonStyle(.plain).focused($isFocused).focusEffectDisabled().focusVisibleRing(isFocused: isFocused, in: shape).surface(metrics.surface, in: shape).accessibilityLabel(Text(title))
                    .accessibilityValue(summary).popover(isPresented: $isOpen, arrowEdge: metrics.arrowEdge) { dropdown(isSearchable: isSearchable) }
            case .comboBox: comboBox
            }
        }.onChange(of: catalog.outline.includingAncestors(of: selection.ids), initial: true) { _, ancestors in expanded = expanded.intersection(catalog.outline.ids).union(ancestors) }.onChange(
            of: isEnabled
        ) { _, enabled in isOpen = isOpen && enabled }.onChange(of: style) { (isOpen, query, highlighted) = (false, nil, nil) }.onChange(of: isOpen) { _, open in query = open ? query : nil }
            .onDisappear { (isOpen, query, highlighted) = (false, nil, nil) }
    }

    // --- [PRESENTATIONS]

    private func summary(of chosen: [Item.ID]) -> Text {
        switch catalog.title(of: chosen.first) {
        case nil: Text(prompt)
        case let title? where chosen.count == 1: Text(verbatim: title)
        case let title?: Text("\(Text(verbatim: title)) +\(chosen.count - 1, format: .number)", bundle: .module)
        }
    }

    private var comboBox: some View {
        let shown = (isOpen ? query : nil) ?? (selection.allowsSeveral ? nil : catalog.title(of: chosen.first)) ?? ""
        let text = Binding(
            get: { shown },
            set: { typed in
                let isEdited = !typed.hasSameBytes(as: shown) && (isOpen || open())
                (isEdited ? find : nil)?(typed)
            })
        let leave: (() -> Void)? = isOpen ? { _ = escape() } : nil
        return VStack(alignment: .leading, spacing: spacing) {
            badges
            HStack(spacing: spacing) {
                stepping(TextField(text: text, prompt: Text(prompt)) { Text(title) }.textFieldStyle(.plain).focused($isFocused), among: isOpen ? list.selectable : []).onListStep { _ in
                    !isOpen && open()
                }.onSubmit { _ = isOpen ? take() : open() }.onExitCommand(perform: leave).onFieldKey([.backspace], phases: .down) { press in
                    press.heldModifiers.isEmpty && (!isOpen || isUnsearched) && removeLast()
                }
                FieldClearButton(LocalizedStringResource.clearSearch, isVisible: isOpen && !isUnsearched) {
                    find("")
                    isFocused = true
                }
                IconButton(Text(title), icon: .system(metrics.disclosureSymbol)) { isFocused = isOpen ? close() : open() }.imageScale(.small).foregroundStyle(.theme(.secondary)).padding(
                    .vertical, -theme.controls.fieldVerticalInset)
            }.fieldFrame().popover(isPresented: $isOpen, arrowEdge: metrics.arrowEdge) { dropdown(isSearchable: false) }
        }
    }

    private func searchField(in list: OptionList<Item>) -> some View {
        stepping(SearchField(text: Binding(get: { query ?? "" }, set: find)).environment(\.fieldChrome, theme.field.compactChrome).focused($isSearching), among: list.selectable).onAppear {
            isSearching = isOpen
        }.onSubmit { take() }.onFieldKey([.backspace], phases: .down) { press in press.heldModifiers.isEmpty && isUnsearched && removeLast() }
    }

    private var badges: some View {
        let removable = selection.allowsSeveral ? chosen : []
        return removable.isEmpty
            ? nil
            : FlowLayout(spacing: spacing) {
                ForEach(removable, id: \.self) { id in
                    let remove: @MainActor () -> Void = { selection.toggle(id) }
                    Badge(Text(verbatim: catalog.title(of: id) ?? ""), tone: .accent, isSelected: true, onRemove: isEnabled && catalog.isOffered(id) ? remove : nil) {
                        catalog[id]?.icon.map { Glyph($0) }
                    }
                }
            }
    }

    private func dropdown(isSearchable: Bool) -> some View {
        options(isSearchable: isSearchable).frame(minWidth: metrics.minimumWidth ?? theme.panels.popoverMinWidth, idealWidth: metrics.idealWidth ?? theme.panels.popoverIdealWidth).padding(spacing)
    }

    private func options(isSearchable: Bool) -> some View {
        let (list, selected) = (list, selection.ids)
        let bulk = selection.bulk(over: list.offered.elements)
        let selectsAll: () -> Void = { selectOffered(only: true) }
        let clears = !selection.isRequired && !selected.isEmpty
        return VStack(alignment: .leading, spacing: spacing) {
            isSearchable ? searchField(in: list) : nil
            style == .comboBox ? nil : badges
            list.isMatched && list.shown.rows.isEmpty ? ContentUnavailableView.search(text: query ?? "") : nil
            ListBox(
                list.shown, highlighted: $highlighted, expanded: $expanded, title: { item in "\(catalog.title(of: item.id) ?? "")" }, canActivate: { item in list.selectable.contains(item.id) },
                isLocked: { item in isEnabled && catalog[item.id]?.isLocked == true }, confirm: { take() },
                activate: { item in
                    catalog[item.id]?.activate {
                        selection.toggle(item.id)
                        close(when: !selection.allowsSeveral)
                    }
                }
            ) { item, isHighlighted in catalog[item.id].map { option in row(option, isSelected: selected.contains(item.id), isHighlighted: isHighlighted).disabled(option.isDisabled) } }
            .fittedScrollHeight(maxHeight: metrics.maximumHeight ?? theme.panels.choiceMaxHeight).speaksMatches(list.isMatched ? list.selectable.count : 0, of: query ?? "").onCommand(
                #selector(NSResponder.selectAll(_:)), perform: selection.allowsSeveral ? selectsAll : nil)
            bulk != nil || clears ? footer(bulk?.selects, isMatched: list.isMatched, isUnchanged: bulk?.ids == selected, clears: clears) : nil
        }.onFieldKey([.escape]) { _ in escape() }
    }

    private func stepping(_ field: some View, among ids: OrderedSet<Item.ID>) -> some View {
        field.onListStep(in: ids, from: highlighted, highlighting: $highlighted, locale: locale) { id in "\(catalog.title(of: id) ?? "")" }
    }

    private func footer(_ selects: Bool?, isMatched: Bool, isUnchanged: Bool, clears: Bool) -> some View {
        HStack(spacing: spacing) {
            selects.map { selects in
                let title: LocalizedStringResource = isMatched ? selects ? .selectResults : .deselectResults : selects ? .selectAll : .deselectAll
                return Button(title) { selectOffered() }.disabled(isUnchanged)
            }
            Spacer(minLength: 0)
            clears ? Button(LocalizedStringResource.clearSelection) { selection.select([]) } : nil
        }.buttonStyle(.borderless).font(theme.typography.caption).padding(.horizontal, spacing)
    }

    private func row(_ option: PickerOption<Content>, isSelected: Bool, isHighlighted: Bool) -> some View {
        HStack(spacing: theme.spacing.item) {
            Image(systemName: metrics.selectionSymbol).font(theme.typography.caption).foregroundStyle(.theme(.accent)).opacity(isSelected ? 1 : 0).accessibilityHidden(true)
            option.view.frame(maxWidth: .infinity, alignment: .leading)
        }.font(theme.typography.body).foregroundStyle(.theme(isEnabled && option.isOffered ? .primary : .disabled)).rowSurface(isSelected: isSelected, isHighlighted: isHighlighted)
            .accessibilityAddTraits(isSelected ? .isSelected : []).accessibilityValue(Text(.unavailable), isEnabled: option.isLocked)
    }

    // --- [OPENING]

    private func reveal() { expanded = expanded.intersection(catalog.outline.ids).union(catalog.outline.includingAncestors(of: selection.ids)) }

    @discardableResult private func open() -> Bool {
        (query, isOpen) = (nil, isEnabled)
        reveal()
        highlighted = list.start(from: selection.ids)
        return isEnabled
    }

    @discardableResult private func close(when isDone: Bool = true) -> Bool {
        let closes = isOpen && isDone
        (isOpen, isFocused) = (isOpen && !closes, isFocused || closes)
        return closes
    }

    @discardableResult private func escape() -> Bool {
        let isTyped = !isUnsearched
        (isTyped ? find : nil)?("")
        return isTyped || close()
    }

    private func find(_ text: String) {
        let preferred = query?.hasSameBytes(as: text) == true ? highlighted : nil
        query = text
        highlighted = list.start(from: selection.ids, preferring: preferred)
    }

    // --- [CHOOSING]

    @discardableResult private func take() -> Bool {
        let target = list.start(from: selection.ids, preferring: highlighted)
        selection.choose(target)
        close(when: target != nil && !selection.allowsSeveral)
        return target != nil
    }

    private func selectOffered(only selects: Bool = false) { selection.bulk(over: list.offered.elements).flatMap { bulk in selects && !bulk.selects ? nil : bulk.ids }.map(selection.select) }

    private func removeLast() -> Bool {
        let last = isEnabled && selection.allowsSeveral ? chosen.last(where: catalog.isOffered) : nil
        selection.toggle(last)
        return last != nil
    }
}

@MainActor final class OptionSearch<ID: Hashable & Sendable> {
    struct Entry: Equatable {
        let id: ID
        let parent: ID?
        let isBranch: Bool
        let text: SearchableCandidate

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.parent == rhs.parent && lhs.isBranch == rhs.isBranch && lhs.text.title.hasSameBytes(as: rhs.text.title)
                && lhs.text.subtitle.map(UTF8Key.init) == rhs.text.subtitle.map(UTF8Key.init) && lhs.text.keywords.elementsEqual(rhs.text.keywords) { left, right in left.hasSameBytes(as: right) }
        }
    }

    private var source: (entries: [Entry], locale: Locale, index: SearchIndex<ID>?, query: UTF8Key, matching: SearchMatcher.Matching, ids: [ID]?)?

    func ids(matching query: String?, in entries: [Entry], locale: Locale, using matching: SearchMatcher.Matching = .fuzzy) -> [ID]? {
        let cached = source.flatMap { $0.locale == locale && $0.entries == entries ? $0 : nil }
        let text = query ?? ""
        let key = UTF8Key(text)
        switch cached {
        case let cached? where cached.matching == matching && cached.query == key: return cached.ids
        default:
            let matcher = SearchMatcher(text, locale: locale, matching: matching, folding: .localizedSearch)
            let index = cached?.index ?? (matcher.isEmpty ? nil : Self.index(entries, locale: locale))
            let hits = matcher.isEmpty ? nil : index?.ranked(matcher)
            source = (entries, locale, index, key, matching, hits)
            return hits
        }
    }

    private static func index(_ entries: [Entry], locale: Locale) -> SearchIndex<ID> {
        let rows = Dictionary(uniqueKeysWithValues: entries.lazy.map { ($0.id, $0) })
        return SearchIndex(entries.lazy.filter { !$0.isBranch }.map(\.id), locale: locale, folding: .localizedSearch) { id in
            rows[id].map { leaf in
                let branches = sequence(first: leaf) { row in row.parent.flatMap { rows[$0] } }.dropFirst()
                return SearchableCandidate(title: leaf.text.title, keywords: leaf.text.keywords + branches.map(\.text.title), subtitle: leaf.text.subtitle)
            }
        }
    }
}

struct OptionList<Item: Identifiable> where Item.ID: Sendable {
    let shown: Outline<Item>
    let isMatched: Bool
    let offered: OrderedSet<Item.ID>
    let selectable: OrderedSet<Item.ID>

    init(_ outline: Outline<Item>, matching ids: [Item.ID]?, expanded: Set<Item.ID> = [], isOffered: (Item.ID) -> Bool, canSelect: (Item.ID) -> Bool = { _ in true }) {
        shown = ids.map { ids in Outline(ids.compactMap { outline[$0]?.item }) } ?? outline
        isMatched = ids != nil
        offered = OrderedSet(uncheckedUniqueElements: shown.visible(expanded: expanded).compactMap { row in !row.isBranch && isOffered(row.id) ? row.id : nil })
        selectable = offered.filter(canSelect)
    }

    func start(from selected: Set<Item.ID>, preferring highlight: Item.ID? = nil) -> Item.ID? {
        highlight.flatMap { id in selectable.contains(id) ? id : nil } ?? (isMatched ? nil : selectable.first(where: selected.contains)) ?? selectable.first
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var searchMatching: SearchMatcher.Matching = .fuzzy
    @Entry public var searchPickerStyle: SearchPickerStyle = .popover()
    @Entry public var searchPickerMetrics = SearchPickerMetrics()
}

extension View { public func searchPickerStyle(_ style: SearchPickerStyle) -> some View { environment(\.searchPickerStyle, style) } }
