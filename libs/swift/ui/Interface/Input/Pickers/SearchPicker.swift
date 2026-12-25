internal import Accessibility
internal import AppKit
internal import Color
public import Foundation
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SearchPickerStyle: Hashable, Sendable {
    case inline(isSearchable: Bool = true)
    case popover(isSearchable: Bool = true)
    case comboBox
}

public struct SearchPicker<Item: Identifiable & Equatable, Content: View>: View where Item.ID: Sendable {
    private let title: LocalizedStringResource
    private let items: [Item]
    private let children: (Item) -> [Item]?
    private let selection: OptionSelection<Item.ID>
    private let prompt: LocalizedStringResource
    private let option: (Item) -> PickerOption<Content>

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.searchPickerStyle) private var style
    @State private var list = OptionList<Item>()
    @State private var isOpen = false
    @FocusState private var isFocused: Bool
    @FocusState private var isSearching: Bool

    private init(
        _ title: LocalizedStringResource, _ items: [Item], children: @escaping (Item) -> [Item]?, selection: OptionSelection<Item.ID>, prompt: LocalizedStringResource?,
        option: @escaping (Item) -> PickerOption<Content>
    ) {
        (self.title, self.items, self.children, self.selection, self.option) = (title, items, children, selection, option)
        self.prompt = prompt ?? LocalizedStringResource("Select", bundle: .module)
    }

    public init(
        _ title: LocalizedStringResource, _ items: [Item], children: @escaping (Item) -> [Item]? = { _ in nil }, selection: Binding<Item.ID>, prompt: LocalizedStringResource? = nil,
        option: @escaping (Item) -> PickerOption<Content>
    ) { self.init(title, items, children: children, selection: OptionSelection(selection), prompt: prompt, option: option) }

    public init(
        _ title: LocalizedStringResource, _ items: [Item], children: @escaping (Item) -> [Item]? = { _ in nil }, selection: Binding<Item.ID?>, prompt: LocalizedStringResource? = nil,
        option: @escaping (Item) -> PickerOption<Content>
    ) { self.init(title, items, children: children, selection: OptionSelection(selection), prompt: prompt, option: option) }

    public init(
        _ title: LocalizedStringResource, _ items: [Item], children: @escaping (Item) -> [Item]? = { _ in nil }, selection: Binding<Set<Item.ID>>, limit: Int? = nil,
        prompt: LocalizedStringResource? = nil, option: @escaping (Item) -> PickerOption<Content>
    ) { self.init(title, items, children: children, selection: OptionSelection(selection, limit: limit), prompt: prompt, option: option) }

    public var body: some View {
        Group {
            switch style {
            case .inline(let isSearchable): options(isSearchable: isSearchable)
            case .popover(let isSearchable):
                let shape = theme.surfaceShape(.control)
                Button {
                    open()
                } label: {
                    HStack(spacing: theme.spacing.xs) {
                        summary.font(theme.typography.body).foregroundStyle(.theme(chosen.isEmpty ? .secondary : .primary)).lineLimit(1)
                        Spacer(minLength: theme.spacing.xs)
                        Image(systemName: "chevron.down").font(theme.typography.caption2).foregroundStyle(.theme(.secondary)).accessibilityHidden(true)
                    }.padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs)
                }.buttonStyle(.plain).focused($isFocused).focusEffectDisabled().focusVisibleRing(isFocused: isFocused, in: shape).surface(.control(), in: shape).accessibilityLabel(Text(title))
                    .accessibilityValue(summary).popover(isPresented: $isOpen, arrowEdge: .bottom) { dropdown(isSearchable: isSearchable) }
            case .comboBox: comboBox
            }
        }.onChange(of: items, initial: true) { fill(for: isListed ? list.query : nil) }.onChange(of: locale) { fill(for: isListed ? list.query : nil) }.onChange(of: isEnabled) { _, isEnabled in
            isOpen = isOpen && isEnabled
        }
    }

    // --- [PRESENTATIONS]

    private var isListed: Bool {
        switch style {
        case .inline: true
        case .popover, .comboBox: isOpen
        }
    }

    private var chosen: [Item] { list.leaves(in: selection.ids) }

    private var summary: Text {
        let titles = chosen.map { option($0).text.title }
        return switch titles.first {
        case nil: Text(prompt)
        case let title? where titles.count == 1: Text(verbatim: title)
        case let title?: Text("\(Text(verbatim: title)) +\(titles.count - 1, format: .number)", bundle: .module)
        }
    }

    private var comboBox: some View {
        let shown = (isOpen ? list.query : nil) ?? (selection.allowsSeveral ? nil : chosen.first).map { option($0).text.title } ?? ""
        let text = Binding(
            get: { shown },
            set: { typed in
                switch (typed == shown, isOpen) {
                case (true, _): break
                case (false, true): search(typed)
                case (false, false):
                    open()
                    search(typed)
                }
            })
        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            badges
            HStack(spacing: theme.spacing.xs) {
                TextField(text: text, prompt: Text(prompt)) { Text(title) }.textFieldStyle(.plain).focused($isFocused).onSubmit {
                    switch isOpen {
                    case true: take()
                    case false: open()
                    }
                }.onExitCommand(perform: isOpen ? { close() } : nil).onListStep { offset in isOpen ? step(by: offset) : open() }.onFieldKey([.backspace]) { _ in
                    (!isOpen || list.isUnsearched) && removeLast()
                }
                FieldClearButton(LocalizedStringResource("Clear search", bundle: .module), isVisible: isOpen && !list.isUnsearched) {
                    search("")
                    isFocused = true
                }
                IconButton(title, systemImage: "chevron.down") { isFocused = isOpen ? close() : open() }.imageScale(.small).foregroundStyle(.theme(.secondary)).padding(
                    .vertical, -theme.controls.fieldVerticalInset)
            }.fieldFrame().popover(isPresented: $isOpen, arrowEdge: .bottom) { dropdown(isSearchable: false) }
        }
    }

    private func dropdown(isSearchable: Bool) -> some View {
        options(isSearchable: isSearchable).frame(minWidth: theme.panels.popoverMinWidth, idealWidth: theme.panels.popoverIdealWidth).padding(theme.spacing.xs)
    }

    private func options(isSearchable: Bool) -> some View {
        let selected = selection.ids
        let bulk = selection.bulk(over: list.offered(where: isOffered))
        let selectsAll: () -> Void = { selection.select(bulk.flatMap { $0.selects ? $0.ids : nil } ?? selection.ids) }
        let clears = !selection.isRequired && !selected.isEmpty
        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            isSearchable ? searchField : nil
            style == .comboBox ? nil : badges
            list.matches?.rows.isEmpty == true ? ContentUnavailableView.search(text: list.query ?? "") : nil
            ListBox(
                list.shown, highlighted: $list.highlighted, expanded: $list.expanded, title: { item in "\(option(item).text.title)" }, canActivate: canChoose, isLocked: isLocked,
                activate: { item in answer(item) }
            ) { item, isHighlighted in row(option(item), isSelected: selected.contains(item.id), isHighlighted: isHighlighted).disabled(!isOffered(item) && !isLocked(item)) }.fittedScrollHeight(
                maxHeight: theme.panels.choiceMaxHeight
            ).speaksMatches(list.matches?.rows.count ?? 0, of: list.query ?? "").onCommand(#selector(NSResponder.selectAll(_:)), perform: selection.allowsSeveral ? selectsAll : nil)
            bulk != nil || clears ? footer(bulk, clears: clears) : nil
        }.onFieldKey([.escape]) { _ in close() }
    }

    private var searchField: some View {
        let query = Binding(get: { list.query ?? "" }, set: { typed in search(typed) })
        return SearchField(text: query).environment(\.fieldChrome, .inset).focused($isSearching).onAppear { isSearching = isOpen }.onSubmit { take() }.onListStep { offset in step(by: offset) }
            .onFieldKey([.backspace]) { _ in list.isUnsearched && removeLast() }
    }

    private func footer(_ bulk: (selects: Bool, ids: Set<Item.ID>)?, clears: Bool) -> some View {
        HStack(spacing: theme.spacing.xs) {
            bulk.map { bulk in Button(bulkTitle(selects: bulk.selects)) { selection.select(bulk.ids) }.disabled(bulk.ids == selection.ids) }
            Spacer(minLength: 0)
            clears ? Button(LocalizedStringResource("Clear Selection", bundle: .module)) { selection.select([]) } : nil
        }.buttonStyle(.borderless).font(theme.typography.caption).padding(.horizontal, theme.spacing.xs)
    }

    private func row(_ option: PickerOption<Content>, isSelected: Bool, isHighlighted: Bool) -> some View {
        let shape = theme.surfaceShape(.control)
        let wash: SolvedColorScheme.Role? = isSelected ? .selected : isHighlighted && isEnabled ? .hover : nil
        return HStack(spacing: theme.spacing.item) {
            Image(systemName: "checkmark").font(theme.typography.caption).foregroundStyle(.theme(.accent)).opacity(isSelected ? 1 : 0).accessibilityHidden(true)
            option.view.frame(maxWidth: .infinity, alignment: .leading)
        }.font(theme.typography.body).foregroundStyle(.theme(isEnabled && option.isOffered ? .primary : .disabled)).lineLimit(1).padding(.vertical, theme.spacing.xs).padding(
            .horizontal, theme.spacing.sm
        ).background { wash.map { wash in shape.fill(.theme(wash)).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity) } }.selectionCue(isSelected, in: shape).accessibilityElement(
            children: .contain
        ).accessibilityValue(Text("Unavailable", bundle: .module), isEnabled: option.isLocked)
    }

    private var badges: some View {
        let removable = selection.allowsSeveral ? chosen : []
        return removable.isEmpty
            ? nil
            : FlowLayout(spacing: theme.spacing.xs, lineSpacing: theme.spacing.xs) {
                ForEach(removable) { item in
                    let option = option(item)
                    let remove: @MainActor () -> Void = { selection.toggle(item.id) }
                    Badge(Text(verbatim: option.text.title), tone: .accent, isSelected: true, onRemove: canChoose(item) ? remove : nil) { option.icon.map { Glyph($0) } }
                }
            }
    }

    private func bulkTitle(selects: Bool) -> LocalizedStringResource {
        switch (selects, list.matches != nil) {
        case (true, true): LocalizedStringResource("Select Results", bundle: .module)
        case (false, true): LocalizedStringResource("Deselect Results", bundle: .module)
        case (true, false): LocalizedStringResource("Select All", bundle: .module)
        case (false, false): LocalizedStringResource("Deselect All", bundle: .module)
        }
    }

    // --- [OPENING]

    @discardableResult private func open() -> Bool {
        fill(for: nil)
        list.highlighted = start
        isOpen = isEnabled
        return isEnabled
    }

    @discardableResult private func close(when isDone: Bool = true) -> Bool {
        let closes = isOpen && isDone
        (isOpen, isFocused) = (isOpen && !closes, isFocused || closes)
        return closes
    }

    private func fill(for query: String?) {
        list.fill(items, children: children, revealing: selection.ids)
        list.search(query, locale: locale) { item in option(item).text }
    }

    private func search(_ text: String) {
        list.search(text, locale: locale) { item in option(item).text }
        list.highlighted = start
    }

    // --- [CHOOSING]

    private var start: Item.ID? { list.start(from: selection.ids, where: canChoose) }

    private func isShut(_ item: Item) -> Bool { list.outline.ancestors(of: item.id).contains { id in list.outline[id].map { option($0.item).isDisabled } == true } }

    private func isOffered(_ item: Item) -> Bool { option(item).isOffered && !isShut(item) }

    private func isLocked(_ item: Item) -> Bool { isEnabled && option(item).isLocked && !isShut(item) }

    private func canChoose(_ item: Item) -> Bool { isEnabled && isOffered(item) && selection.canSelect(item.id) }

    private func step(by offset: Int) -> Bool {
        let next = list.step(by: offset, where: canChoose)
        let announcement = next.flatMap { next in list.outline[next.id].map { AccessibilityNotification.Announcement(highlighting: "\(option($0.item).text.title)", at: next.index, of: next.count) } }
        list.highlighted = next?.id ?? list.highlighted
        announcement?.post()
        return next != nil
    }

    private func take() {
        let target = list.target(from: selection.ids, where: canChoose)
        selection.choose(target)
        close(when: target != nil && !selection.allowsSeveral)
    }

    private func answer(_ item: Item) {
        switch option(item).explain {
        case let explain?: explain()
        case nil:
            selection.toggle(item.id)
            close(when: !selection.allowsSeveral)
        }
    }

    private func removeLast() -> Bool {
        let last = selection.allowsSeveral ? chosen.last(where: canChoose) : nil
        selection.toggle(last?.id)
        return last != nil
    }
}

struct OptionList<Item: Identifiable> where Item.ID: Sendable {
    var highlighted: Item.ID?
    var expanded: Set<Item.ID> = []
    private(set) var outline = Outline<Item>([])
    private(set) var query: String?
    private(set) var matches: Outline<Item>?
    private var index: SearchIndex<Item>?

    var shown: Outline<Item> { matches ?? outline }

    var isUnsearched: Bool { query?.isEmpty != false }

    func leaves(in ids: Set<Item.ID>) -> [Item] {
        let rows = ids.count > 1 ? outline.rows.filter { ids.contains($0.id) } : ids.compactMap { outline[$0] }
        return rows.filter { !$0.isBranch }.map(\.item)
    }

    // --- [CONTENTS]

    mutating func fill(_ items: [Item], children: @escaping (Item) -> [Item]? = { _ in nil }, revealing selected: Set<Item.ID> = []) {
        (outline, index) = (Outline(items, children: children), nil)
        expanded.formUnion(outline.includingAncestors(of: selected))
    }

    mutating func search(_ text: String?, locale: Locale, text describe: (Item) -> SearchableCandidate) {
        let wanted = text.flatMap { SearchMatcher($0, locale: locale).isEmpty ? nil : $0 }
        index = wanted == nil ? index : index ?? Self.index(of: outline, locale: locale, text: describe)
        (query, matches) = (text, wanted.flatMap { wanted in index.map { Outline($0.ranked(wanted)) } })
    }

    private static func index(of outline: Outline<Item>, locale: Locale, text describe: (Item) -> SearchableCandidate) -> SearchIndex<Item> {
        SearchIndex(outline.rows.filter { !$0.isBranch }.map(\.item), locale: locale) { item in
            let (text, branches) = (describe(item), outline.ancestors(of: item.id).compactMap { outline[$0]?.item })
            return SearchableCandidate(title: text.title, keywords: text.keywords + branches.map { describe($0).title }, subtitle: text.subtitle)
        }
    }

    // --- [HIGHLIGHT]

    func offered(where canChoose: (Item) -> Bool) -> [Item.ID] { shown.visible(expanded: expanded).filter { !$0.isBranch && canChoose($0.item) }.map(\.id) }

    func start(from selected: Set<Item.ID>, where canChoose: (Item) -> Bool) -> Item.ID? {
        let offered = offered(where: canChoose)
        return (matches == nil ? offered.first(where: selected.contains) : nil) ?? offered.first
    }

    func target(from selected: Set<Item.ID>, where canChoose: (Item) -> Bool) -> Item.ID? {
        highlighted.flatMap { offered(where: canChoose).contains($0) ? $0 : nil } ?? start(from: selected, where: canChoose)
    }

    func step(by offset: Int, where canChoose: (Item) -> Bool) -> (id: Item.ID, index: Int, count: Int)? {
        let offered = offered(where: canChoose)
        return RovingFocus.step(in: offered, current: highlighted, offset: offset).flatMap { next in offered.firstIndex(of: next).map { index in (next, index, offered.count) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var searchPickerStyle: SearchPickerStyle = .popover() }

extension View { public func searchPickerStyle(_ style: SearchPickerStyle) -> some View { environment(\.searchPickerStyle, style) } }
