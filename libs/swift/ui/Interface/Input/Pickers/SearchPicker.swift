internal import AppKit
private import CasePathsCore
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
    public var arrowEdge: Edge?
    public var surface: SurfaceStyle.Tier? = .control()
}

public enum SearchPickerStyle: Hashable, Sendable {
    case inline(isSearchable: Bool = true, isExpanded: Bool = false)
    case popover(isSearchable: Bool = true)
    case comboBox

    var traits: (isExpanded: Bool, showsInlineBadges: Bool) {
        switch self {
        case .inline(_, let isExpanded): (isExpanded, true)
        case .popover: (false, true)
        case .comboBox: (false, false)
        }
    }
}

public struct SearchPicker<Item: Identifiable, Content: View>: View where Item.ID: Sendable {
    private let title: LocalizedStringResource
    private let prompt: LocalizedStringResource
    private let selection: OptionSelection<Item.ID>
    private let catalog: OptionCatalog<Item, Content>

    public init(
        _ title: LocalizedStringResource, _ items: [Item], children: (Item) -> [Item]? = { _ in nil }, selection: OptionSelection<Item.ID>, prompt: LocalizedStringResource? = nil,
        option: (Item) -> PickerOption<Content>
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
    @State private var expanded: Set<Item.ID>?
    @State private var highlighted: Item.ID?
    @State private var isOpen = false

    @FocusState private var isFocused: Bool
    @FocusState private var isSearching: Bool

    private var list: OptionList<Item> {
        OptionList(
            catalog.outline, matching: search.ids(matching: query, in: catalog.entries, locale: locale, using: matching), expanded: expansion.wrappedValue, isOffered: catalog.isOffered,
            canSelect: isEnabled ? selection.canSelect : { _ in false })
    }

    private var openBranches: Set<Item.ID> { style.traits.isExpanded ? Set(catalog.entries.lazy.filter(\.isBranch).map(\.id)) : [] }

    private var expansion: Binding<Set<Item.ID>> { Binding(get: { expanded ?? openBranches }, set: { expanded = $0 }) }

    private var isUnsearched: Bool { query?.isEmpty != false }
    private var chosen: [Item.ID] { catalog.chosen(selection.ids) }
    private var spacing: CGFloat { metrics.spacing ?? theme.spacing.xs }

    var body: some View {
        Group {
            switch style {
            case .inline(let isSearchable, _): options(isSearchable: isSearchable)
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
                        theme.symbols.down.resolved.image.font(theme.typography.caption2).foregroundStyle(.theme(.secondary)).accessibilityHidden(true)
                    }.padding(.horizontal, theme.spacing.sm).padding(.vertical, spacing)
                }.buttonStyle(.plain).focused($isFocused).focusEffectDisabled().focusVisibleRing(isFocused: isFocused, in: shape).surface(metrics.surface, in: shape).accessibilityLabel(Text(title))
                    .accessibilityValue(summary).popover(isPresented: $isOpen, arrowEdge: metrics.arrowEdge) { dropdown(isSearchable: isSearchable) }
            case .comboBox: comboBox
            }
        }.onChange(of: openBranches) { before, after in
            expanded = (expanded ?? before).subtracting(before.subtracting(after)).union(after.subtracting(before))
            reveal()
        }.onChange(of: catalog.outline.includingAncestors(of: selection.ids), initial: true) { reveal() }.onChange(of: isEnabled) { _, enabled in isOpen = isOpen && enabled }.onChange(of: style) {
            (isOpen, query, highlighted) = (false, nil, nil)
        }.onChange(of: isOpen) { _, open in query = open ? query : nil }.onDisappear { (isOpen, query, highlighted) = (false, nil, nil) }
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
        let current = selection.allowsSeveral ? nil : catalog.title(of: chosen.first)
        let displayed = (isOpen ? query : nil) ?? current ?? ""
        let selectable = isOpen ? list.selectable : []
        let leave: (() -> Void)? = isOpen ? { _ = escape() } : nil
        let text = Binding(
            get: { displayed },
            set: { typed in
                let changed = !typed.hasSameBytes(as: displayed)
                let accepted = changed && (isOpen || open())
                find(accepted ? typed : nil)
            })
        return VStack(alignment: .leading, spacing: spacing) {
            badges
            HStack(spacing: spacing) {
                stepping(TextField(text: text, prompt: Text(prompt)) { Text(title) }.textFieldStyle(.plain).focused($isFocused), among: selectable).onListStep { _ in !isOpen && open() }.onSubmit {
                    _ = isOpen ? take() : open()
                }.onExitCommand(perform: leave).onFieldKey([.backspace], phases: .down) { press in press.heldModifiers.isEmpty && (!isOpen || isUnsearched) && removeLast() }
                FieldClearButton(LocalizedStringResource.clearSearch, isVisible: isOpen && !isUnsearched) {
                    find("")
                    isFocused = true
                }
                IconButton(Text(title), icon: .artwork(.symbol(theme.symbols.down))) { isFocused = isOpen ? close() : open() }.imageScale(.small).foregroundStyle(.theme(.secondary)).padding(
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
            style.traits.showsInlineBadges ? badges : nil
            list.isMatched && list.shown.rows.isEmpty ? ContentUnavailableView.search(text: query ?? "") : nil
            ListBox(
                list.shown, highlighted: $highlighted, expanded: expansion, title: { item in "\(catalog.title(of: item.id) ?? "")" }, canActivate: { item in list.selectable.contains(item.id) },
                isLocked: { item in isEnabled && catalog[item.id]?.isLocked == true }, confirm: { take() },
                activate: { item in catalog[item.id]?.activate { close(when: selection.toggle(item.id) && !selection.allowsSeveral) } }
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
                let title: LocalizedStringResource =
                    switch (isMatched, selects) {
                    case (true, true): .selectResults
                    case (true, false): .deselectResults
                    case (false, true): .selectAll
                    case (false, false): .deselectAll
                    }
                return Button(title) { selectOffered() }.disabled(isUnchanged)
            }
            Spacer(minLength: 0)
            clears ? Button(LocalizedStringResource.clearSelection) { selection.select([]) } : nil
        }.buttonStyle(.borderless).font(theme.typography.caption).padding(.horizontal, spacing)
    }

    private func row(_ option: PickerOption<Content>, isSelected: Bool, isHighlighted: Bool) -> some View {
        HStack(spacing: theme.spacing.item) {
            theme.symbols.selected.resolved.image.font(theme.typography.caption).foregroundStyle(.theme(.accent)).opacity(isSelected ? 1 : 0).accessibilityHidden(true)
            option.view.frame(maxWidth: .infinity, alignment: .leading)
        }.font(theme.typography.body).foregroundStyle(.theme(isEnabled && option.isOffered ? .primary : .disabled)).rowSurface(isSelected: isSelected, isHighlighted: isHighlighted)
            .accessibilityAddTraits(isSelected ? .isSelected : []).accessibilityValue(Text(.unavailable), isEnabled: option.isLocked)
    }

    // --- [OPENING]

    private func reveal() { expanded = expansion.wrappedValue.intersection(catalog.outline.ids).union(catalog.outline.includingAncestors(of: selection.ids)) }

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
        find(isTyped ? "" : nil)
        return isTyped || close()
    }

    private func find(_ text: String?) {
        let preferred = text.flatMap { query?.hasSameBytes(as: $0) == true ? highlighted : nil }
        query = text ?? query
        highlighted = text.map { _ in list.start(from: selection.ids, preferring: preferred) } ?? highlighted
    }

    // --- [CHOOSING]

    @discardableResult private func take() -> Bool {
        let chosen = selection.choose(list.start(from: selection.ids, preferring: highlighted))
        close(when: chosen && !selection.allowsSeveral)
        return chosen
    }

    private func selectOffered(only selects: Bool = false) { selection.select(selection.bulk(over: list.offered.elements).flatMap { bulk in selects && !bulk.selects ? nil : bulk.ids }) }

    private func removeLast() -> Bool { selection.toggle(isEnabled && selection.allowsSeveral ? chosen.last(where: catalog.isOffered) : nil) }
}

public struct SearchResults<Item: Identifiable, Content: View>: View where Item.ID: Sendable {
    private let items: [Item]
    private let query: String
    private let candidate: (Item) -> SearchableCandidate
    private let content: ([Item]) -> Content

    @Environment(\.searchMatching) private var matching

    @State private var search = OptionSearch<Item.ID>()

    public init(_ items: some Sequence<Item>, matching query: String, candidate: @escaping (Item) -> SearchableCandidate, @ContentBuilder content: @escaping (_ matches: [Item]) -> Content) {
        (self.items, self.query, self.candidate, self.content) = (Array(items), query, candidate, content)
    }

    public var body: some View { SearchLocaleReader { locale in content(search.results(in: items, matching: query, locale: locale, using: matching, candidate: candidate)) } }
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

    func results<Item: Identifiable>(in items: [Item], matching query: String, locale: Locale, using matching: SearchMatcher.Matching, candidate: (Item) -> SearchableCandidate) -> [Item]
    where Item.ID == ID {
        let rows = OrderedDictionary(items.lazy.map { (key: $0.id, value: $0) }, uniquingKeysWith: { first, _ in first })
        let entries = rows.values.map { item in Entry(id: item.id, parent: nil, isBranch: false, text: candidate(item)) }
        return ids(matching: query, in: entries, locale: locale, using: matching)?.compactMap { rows[$0] } ?? rows.values.elements
    }

    func ids(matching query: String?, in entries: [Entry], locale: Locale, using matching: SearchMatcher.Matching = .fuzzy) -> [ID]? {
        let cached = source.flatMap { $0.locale == locale && $0.entries == entries ? $0 : nil }
        let text = query ?? ""
        let key = UTF8Key(text)
        switch cached {
        case let cached? where cached.matching == matching && cached.query == key: return cached.ids
        case .some, nil:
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
