import OrderedCollections
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

private struct SettingsNavigation<ID: Hashable>: Equatable {
    // --- [ROUTE]

    struct Input: Equatable {
        let path: [ID]
        let available: OrderedSet<ID>
    }

    enum Move {
        case stack([ID])
        case forward
    }

    private(set) var path: [ID] = []
    private(set) var forward: [ID] = []

    static func validIDs(_ route: some Sequence<ID>, in available: OrderedSet<ID>, after previous: ID? = nil) -> [ID] {
        route.reduce(into: [ID]()) { valid, id in
            if available.contains(id), id != (valid.last ?? previous) { valid.append(id) }
        }
    }

    // --- [HISTORY]

    func resolving(_ proposed: [ID], in available: OrderedSet<ID>) -> Self {
        let current = Self.validIDs(proposed, in: available)
        let previous = Self.validIDs(path, in: available)
        let upcoming = current == previous ? Self.validIDs(forward.reversed(), in: available, after: current.last) : []
        return Self(path: current, forward: Array(upcoming.reversed()))
    }

    mutating func move(_ move: Move, in available: OrderedSet<ID>) {
        switch move {
            case .stack(let proposed):
                let updated = Self.validIDs(proposed, in: available)
                guard updated != path else { return }
                if path.starts(with: updated) {
                    forward.append(contentsOf: path.dropFirst(updated.count).reversed())
                } else {
                    forward.removeAll()
                }
                path = updated
            case .forward:
                if let next = forward.popLast() { path.append(next) }
        }
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct SettingsDirectory<Entry: Identifiable, Rows: View, Detail: View>: View {
    // --- [CONTENT]

    private let entries: OrderedDictionary<Entry.ID, Entry>
    private let title: KeyPath<Entry, String>
    private let keywords: (Entry) -> [String]
    private let showsInSidebar: (Entry) -> Bool
    private let sidebarRows: ([Entry]) -> Rows
    private let detail: (Entry?, String) -> Detail

    public init(
        _ entries: [Entry],
        path: Binding<[Entry.ID]>,
        title: KeyPath<Entry, String>,
        keywords: @escaping (Entry) -> [String] = { _ in [] },
        showsInSidebar: @escaping (Entry) -> Bool = { _ in true },
        @ViewBuilder sidebarRows: @escaping ([Entry]) -> Rows,
        @ViewBuilder detail: @escaping (Entry?, String) -> Detail,
    ) {
        self.entries = OrderedDictionary(entries.lazy.map { entry in (entry.id, entry) }, uniquingKeysWith: { first, _ in first })
        _path = path
        self.title = title
        self.keywords = keywords
        self.showsInSidebar = showsInSidebar
        self.sidebarRows = sidebarRows
        self.detail = detail
    }

    public init(
        _ entries: [Entry],
        path: Binding<[Entry.ID]>,
        title: KeyPath<Entry, String>,
        keywords: @escaping (Entry) -> [String] = { _ in [] },
        showsInSidebar: @escaping (Entry) -> Bool = { _ in true },
        @ViewBuilder detail: @escaping (Entry?, String) -> Detail,
    ) where Rows == ForEach<[Entry], Entry.ID, Text> {
        self.init(
            entries,
            path: path,
            title: title,
            keywords: keywords,
            showsInSidebar: showsInSidebar,
            sidebarRows: { results in
                ForEach(results) { entry in
                    Text(entry[keyPath: title])
                }
            },
            detail: detail,
        )
    }

    public var body: some View {
        let input = SettingsNavigation.Input(path: path, available: entries.keys)
        let search = matcher
        let results = results(matching: search)
        NavigationSplitView {
            List(selection: sidebarSelection) {
                sidebarRows(results)
            }
            .listStyle(.sidebar)
            .overlay {
                if !search.isEmpty, results.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, placement: .sidebar)
        } detail: {
            NavigationStack(path: stack) {
                detail(nil, query)
                    .navigationDestination(for: Entry.ID.self) { id in
                        if let entry = entries[id] {
                            detail(entry, query)
                                .navigationTitle(entry[keyPath: title])
                        }
                    }
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    let title = Text("Forward", bundle: .module)
                    Button {
                        navigate(.forward, transaction: $path.transaction)
                    } label: {
                        Label {
                            title
                        } icon: {
                            Image(systemName: "chevron.forward")
                        }
                        .labelStyle(.iconOnly)
                    }
                    .help(title)
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(resolvedNavigation.forward.isEmpty)
                }
            }
        }
        .onChange(of: input, initial: true) { _, current in
            let binding = $path
            guard current.path == binding.wrappedValue else { return }
            let updated = navigation.resolving(current.path, in: current.available)
            synchronize(updated, through: binding)
        }
    }

    // --- [SEARCH]

    @State private var query = ""
    @Environment(\.locale) private var locale

    private var matcher: SearchRanking.Matcher { SearchRanking.Matcher(query, locale: locale) }

    private func results(matching matcher: SearchRanking.Matcher) -> [Entry] {
        if matcher.isEmpty { return entries.values.filter(showsInSidebar) }
        return matcher.ranked(entries.values, limit: nil) { entry in
            (entry[keyPath: title], keywords(entry), nil)
        }
    }

    private func isListed(_ id: Entry.ID, matching matcher: SearchRanking.Matcher) -> Bool {
        guard let entry = entries[id] else { return false }
        return matcher.isEmpty ? showsInSidebar(entry) : matcher.score(title: entry[keyPath: title], keywords: keywords(entry)) != nil
    }

    // --- [NAVIGATION]

    @Binding private var path: [Entry.ID]
    @State private var navigation = SettingsNavigation<Entry.ID>()

    private var resolvedNavigation: SettingsNavigation<Entry.ID> { navigation.resolving(path, in: entries.keys) }
    private var validPath: [Entry.ID] { SettingsNavigation.validIDs(path, in: entries.keys) }

    private var sidebarSelection: Binding<Entry.ID?> {
        Binding(
            get: {
                guard let active = validPath.last, isListed(active, matching: matcher) else { return nil }
                return active
            },
            set: { id, transaction in
                let current = validPath
                guard let id, id != current.last, isListed(id, matching: matcher) else { return }
                navigate(.stack(current + [id]), transaction: transaction)
            },
        )
    }

    private var stack: Binding<[Entry.ID]> {
        Binding(
            get: { validPath },
            set: { route, transaction in navigate(.stack(route), transaction: transaction) },
        )
    }

    private func navigate(_ move: SettingsNavigation<Entry.ID>.Move, transaction: Transaction) {
        let previous = resolvedNavigation
        var updated = previous
        updated.move(move, in: entries.keys)
        guard updated != previous else { return }
        synchronize(updated, through: $path.transaction(transaction))
    }

    private func synchronize(_ proposed: SettingsNavigation<Entry.ID>, through binding: Binding<[Entry.ID]>) {
        if proposed.path != binding.wrappedValue { binding.wrappedValue = proposed.path }
        let accepted = binding.wrappedValue
        let updated =
            accepted == proposed.path || SettingsNavigation.validIDs(accepted, in: entries.keys) == proposed.path
            ? proposed : navigation.resolving(accepted, in: entries.keys)

        if let id = updated.path.last, id != navigation.path.last {
            let search = matcher
            if !search.isEmpty, !isListed(id, matching: search) {
                $query.transaction(binding.transaction).wrappedValue = ""
            }
        }
        if updated != navigation { navigation = updated }
    }
}

public struct SettingsContents<Page: Identifiable, Content: View>: View where Page.ID: Sendable {
    private let pages: OrderedDictionary<Page.ID, Page>
    private let title: KeyPath<Page, String>
    private let menuLabel: Text
    private let jumpTo: Page.ID?
    private let content: (Page) -> Content

    @State private var position = ScrollPosition(idType: Page.ID.self)
    @State private var isScrolledToBottom = false
    @Environment(\.interfaceTheme) private var theme
    @Environment(\.pixelLength) private var pixelLength

    public init(
        _ pages: [Page],
        title: KeyPath<Page, String>,
        menuLabel: Text,
        jumpTo: Page.ID? = nil,
        @ViewBuilder content: @escaping (Page) -> Content,
    ) {
        self.pages = OrderedDictionary(pages.lazy.map { page in (page.id, page) }, uniquingKeysWith: { first, _ in first })
        self.title = title
        self.menuLabel = menuLabel
        self.jumpTo = jumpTo
        self.content = content
    }

    public var body: some View {
        let requestedPage = jumpTo.flatMap { target in pages[target]?.id }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
                ForEach(pages.values) { page in
                    Section {
                        content(page)
                    } header: {
                        Text(page[keyPath: title])
                            .font(theme.typography.heading)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .id(page.id)
                }
            }
            .scrollTargetLayout()
            .padding(.all, theme.metrics.contentPadding)
        }
        .scrollPosition($position, anchor: .top)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            let extent = geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
            return extent > geometry.containerSize.height + pixelLength
                && geometry.visibleRect.minY > pixelLength
                && geometry.visibleRect.maxY >= geometry.contentSize.height - pixelLength
        } action: { _, isAtBottom in
            isScrolledToBottom = isAtBottom
        }
        .onChange(of: requestedPage, initial: true) {
            if let requestedPage {
                position.scrollTo(id: requestedPage, anchor: .top)
            }
        }
        .safeAreaBar(edge: .top, alignment: .trailing) {
            if let first = pages.keys.first, let last = pages.keys.last, first != last {
                Picker(
                    selection: Binding(
                        get: {
                            if position.isPositionedByUser, isScrolledToBottom { return last }
                            return position.viewID(type: Page.ID.self).flatMap { pages[$0]?.id } ?? first
                        },
                        set: { id in
                            if pages[id] != nil { position.scrollTo(id: id, anchor: .top) }
                        },
                    )
                ) {
                    ForEach(pages.values) { page in
                        Text(page[keyPath: title]).tag(page.id)
                    }
                } label: {
                    menuLabel
                }
                .pickerStyle(.menu)
                .padding(.all, theme.metrics.contentPadding)
            }
        }
    }
}
