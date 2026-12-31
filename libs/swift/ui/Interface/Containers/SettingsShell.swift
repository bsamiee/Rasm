internal import Algorithms
private import AppKit
internal import Color
internal import ConcurrencyExtras
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import Observation
internal import OrderedCollections
internal import Search
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MODELS]

@MemberwiseInit(.public) public struct SettingsSearchEntry: Identifiable, Sendable {
    public let id: String
    public let title: LocalizedStringResource
    public var keywords: [String] = []
}

private struct SettingsPane: Identifiable, Sendable {
    enum Presentation { case scrolling, native }

    let id: ConcurrencyExtras.AnyHashableSendable
    let title: LocalizedStringResource
    let systemImage: String
    let subtitle: LocalizedStringResource?
    let keywords: [String]
    let searchEntries: [SettingsSearchEntry]
    let badge: Text?
    let presentation: Presentation

    static func identifier<ID: Hashable & Sendable>(_ id: ID) -> ConcurrencyExtras.AnyHashableSendable { ConcurrencyExtras.AnyHashableSendable(Tagged<SettingsPane, ID>(rawValue: id)) }
}

private struct SettingsLocation: Hashable, Sendable {
    let pane: SettingsPane.ID
    var row: String?
}

private struct SettingsResult: Identifiable, Equatable, Sendable {
    let id: SettingsLocation
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource?
    let keywords: [String]

    init(_ pane: SettingsPane, row: SettingsSearchEntry? = nil) {
        id = SettingsLocation(pane: pane.id, row: row?.id)
        title = row?.title ?? pane.title
        subtitle = row == nil ? pane.subtitle : pane.title
        keywords = row?.keywords ?? pane.keywords
    }

    func candidate(in locale: Locale) -> SearchableCandidate { SearchableCandidate(title: title.resolved(in: locale), keywords: keywords, subtitle: subtitle?.resolved(in: locale)) }
}

private struct SettingsSelection: Equatable {
    let catalog: OrderedSet<SettingsPane.ID>
    let requested: SettingsPane.ID?
    let active: SettingsPane.ID?
    let page: ObjectIdentifier
    let activeTargets: Set<String>
}

// --- [SEARCH]

@MainActor @Observable public final class SettingsSearch {
    @ObservationIgnored private var catalog: (metadata: [SettingsResult], locale: Locale, index: SearchIndex<(result: SettingsResult, candidate: SearchableCandidate)>)?

    public internal(set) var query = ""
    fileprivate var reveal: SettingsReveal?
    fileprivate private(set) var isPending = false
    fileprivate private(set) var focusRequests = 0

    public var target: String? { reveal?.target.row }

    fileprivate func focus() { focusRequests += 1 }
    fileprivate func keep(while isCurrent: Bool) { (reveal, isPending) = isCurrent ? (reveal, isPending) : (nil, false) }
    fileprivate func start(_ next: SettingsReveal?) { (reveal, isPending) = (next, next != nil) }
    fileprivate func finish(_ current: SettingsReveal) -> Bool { reveal === current && current.page.isCurrent && exchange(&isPending, with: false) }

    fileprivate func ranked(_ metadata: [SettingsResult], by matcher: SearchMatcher, in locale: Locale) -> [(result: SettingsResult, title: Text, subtitle: Text?)] {
        let reuse = catalog.flatMap { $0.locale == locale && $0.metadata == metadata ? $0.index.ranked(matcher) : nil }
        let ranked =
            reuse
            ?? {
                let index = SearchIndex(metadata.map { (result: $0, candidate: $0.candidate(in: locale)) }, locale: locale) { $0.candidate }
                catalog = (metadata, locale, index)
                return index.ranked(matcher) ?? []
            }()
        return matcher.withMatching { _, match in
            ranked.map { result, candidate in
                let (title, subtitle) = candidate.emphasized(match(candidate))
                return (result, title, subtitle)
            }
        }
    }
}

@MainActor private final class SettingsReveal {
    let page: NavigationPage
    let target: SettingsLocation
    private weak var anchor: NSView?
    private var attempt: Task<Void, Never>?

    init(_ target: SettingsLocation, on page: NavigationPage) { (self.target, self.page) = (target, page) }

    func reveal(_ view: NSView, in window: NSWindow?, for search: SettingsSearch?, then revealed: @escaping @MainActor () -> Void) {
        switch window {
        case nil where anchor === view:
            anchor = nil
            attempt.take()?.cancel()
        case let window?:
            anchor = view
            attempt?.cancel()
            attempt = Task { [weak self, weak view, weak window, weak search] in
                switch (self, view, window, search) {
                case (let request?, let view?, let window?, let search?)
                where !Task.isCancelled && request === search.reveal && search.isPending && request.page.isCurrent && (unsafe view.window) === window && !view.isHiddenOrHasHiddenAncestor
                    && !view.bounds.isEmpty && view.revealInViewport() && !Task.isCancelled && search.finish(request):
                    revealed()
                default: ()
                }
            }
        case nil: ()
        }
    }
}

// --- [VIEWS]

public struct SettingsShell<Selection: Hashable & Sendable, Content: View>: View {
    private let selection: Binding<Selection>?
    private let sidebarWidth: CGFloat?
    private let isSearchable: Bool
    private let content: Content

    @Environment(\.theme.panels.sidebarWidth) private var defaultWidth

    @State private var search = SettingsSearch()
    @State private var base: SettingsPane.ID?
    @State private var routes = NavigationRoutes<SettingsPane.ID>()

    public init(selection: Binding<Selection>?, sidebarWidth: CGFloat? = nil, isSearchable: Bool = true, @ContentBuilder content: () -> Content) {
        self.selection = selection
        self.sidebarWidth = sidebarWidth
        self.isSearchable = isSearchable
        self.content = content()
    }

    public init(sidebarWidth: CGFloat? = nil, isSearchable: Bool = true, @ContentBuilder content: () -> Content) where Selection == String {
        self.init(selection: nil, sidebarWidth: sidebarWidth, isSearchable: isSearchable, content: content)
    }

    public var body: some View {
        let requestedID = selection.map { binding in SettingsPane.identifier(binding.wrappedValue) }
        let find: @MainActor () -> Void = { [search] in search.focus() }

        Group(sections: content.environment(\.settingsSearch, search)) { sections in
            let entries = OrderedDictionary(
                sections.flatMap { section in section.content.compactMap { subview in subview.containerValues.settingsPane.map { pane in (pane.id, (pane: pane, subview: subview, section: section)) } }
                }.filter { key, _ in selection == nil || key.base is Tagged<SettingsPane, Selection> }, uniquingKeysWith: { first, _ in first })

            let catalog = entries.keys
            let requested = requestedID.flatMap { catalog.contains($0) ? $0 : nil }
            let path = routes.plan.path
            let root = base.flatMap { catalog.contains($0) ? $0 : nil } ?? path.first(where: catalog.contains) ?? requested ?? catalog.first
            let activeID = path.last(where: catalog.contains) ?? root
            let selectionState = SettingsSelection(
                catalog: catalog, requested: requestedID, active: activeID, page: ObjectIdentifier(routes.top), activeTargets: Set(activeID.flatMap { entries[$0]?.pane.searchEntries.map(\.id) } ?? [])
            )

            NavigationSplitView {
                SettingsNavigator(entries: entries, activeID: activeID, isSearchable: isSearchable, search: search) { visit($0, from: activeID) }.navigationSplitViewColumnWidth(
                    sidebarWidth ?? defaultWidth
                ).toolbar(removing: .sidebarToggle)
            } detail: {
                RoutedStack(routes, showsNativeBackButton: false) {
                    SettingsPage(item: root.flatMap { entries[$0] }.map { entry in (entry.pane, entry.subview) }, search: search)
                } destination: { id in
                    SettingsPage(item: entries[id].map { entry in (entry.pane, entry.subview) }, search: search)
                }.toolbar {
                    ToolbarItemGroup(placement: .navigation) {
                        historyButton(.back, key: "[", symbol: "chevron.backward", title: LocalizedStringResource.back)
                        historyButton(.forward, key: "]", symbol: "chevron.forward", title: LocalizedStringResource.forward)
                    }
                }
            }.onChange(of: selectionState, initial: true) { previous, current in
                base = root
                routes.retainRoutes(above: root, admitting: catalog.contains)
                let isRequest = current.requested != previous.requested && current.requested != previous.active
                visit(isRequest ? requested.map { SettingsLocation(pane: $0) } : nil, from: activeID)
                let shown = routes.plan.path.last ?? root
                let isRevealed =
                    search.reveal.map { shown == $0.target.pane && routes.top === $0.page && entries[$0.target.pane]?.pane.searchEntries.contains { $0.id == search.target } == true } == true
                search.keep(while: isRevealed)
                switch (selection, shown?.base as? Tagged<SettingsPane, Selection>) {
                case (let binding?, let pane?): binding.commit(pane.rawValue)
                case (_, _): ()
                }
            }.onFindCommand(perform: isSearchable ? find : nil)
        }
    }

    private func historyButton(_ direction: NavigationDirection, key: KeyEquivalent, symbol: String, title: LocalizedStringResource) -> some View {
        Button(title, systemImage: symbol) { routes.step(direction) }.keyboardShortcut(key, modifiers: .command).disabled(!routes.canStep(direction)).help(Text(title))
    }

    private func visit(_ location: SettingsLocation?, from active: SettingsPane.ID?) {
        let current = routes.plan.path.last ?? base ?? active
        let opened: Result<Void, NavigationError>? = location.map { destination in current == destination.pane ? .success(()) : routes.push(destination.pane) }
        switch (location, opened) {
        case (let destination?, .success?): search.start(destination.row.map { _ in SettingsReveal(destination, on: routes.top) })
        case (_, _): ()
        }
    }
}

private struct SettingsNavigator: View {
    let entries: OrderedDictionary<SettingsPane.ID, (pane: SettingsPane, subview: Subview, section: SectionConfiguration)>
    let activeID: SettingsPane.ID?
    let isSearchable: Bool
    @Bindable var search: SettingsSearch
    let visit: @MainActor (SettingsLocation?) -> Void

    var body: some View {
        SearchLocaleReader { locale in
            let query = isSearchable ? $search.query : nil
            let matcher = SearchMatcher(query?.wrappedValue ?? "", locale: locale)
            let currentPane = activeID.map { SettingsLocation(pane: $0) }
            let target = search.reveal?.target
            let selected = target?.pane == activeID ? target : currentPane
            SettingsSidebar(
                groups: matcher.isEmpty ? browsed : [nil: (nil, ranked(matcher, locale: locale))], pane: { entries[$0]?.pane }, current: matcher.isEmpty ? currentPane : selected,
                isSearching: !matcher.isEmpty, search: search, query: query, visit: visit)
        }
    }

    private var browsed: OrderedDictionary<SectionConfiguration.ID?, (header: SubviewsCollection?, results: [(result: SettingsResult, title: Text, subtitle: Text?)])> {
        OrderedDictionary(grouping: entries.values) { Optional($0.section.id) }.mapValues { group in
            (group.first?.section.header, group.map { (SettingsResult($0.pane), Text($0.pane.title), $0.pane.subtitle.map { Text($0) }) })
        }
    }

    private func ranked(_ matcher: SearchMatcher, locale: Locale) -> [(result: SettingsResult, title: Text, subtitle: Text?)] {
        let metadata = entries.values.flatMap { entry in [SettingsResult(entry.pane)] + entry.pane.searchEntries.uniqued(on: \.id).map { SettingsResult(entry.pane, row: $0) } }
        return search.ranked(metadata, by: matcher, in: locale)
    }
}

private struct SettingsSidebar: View {
    let groups: OrderedDictionary<SectionConfiguration.ID?, (header: SubviewsCollection?, results: [(result: SettingsResult, title: Text, subtitle: Text?)])>
    let pane: (SettingsPane.ID) -> SettingsPane?
    let current: SettingsLocation?
    let isSearching: Bool
    let search: SettingsSearch
    let query: Binding<String>?
    let visit: @MainActor (SettingsLocation?) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme

    @State private var highlighted: SettingsLocation?

    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let results = IdentifiedArray(uniqueElements: groups.values.lazy.flatMap(\.results).map(\.result))
        let ids = results.ids
        let text = query?.wrappedValue ?? ""
        let fallback = isSearching ? ids.first : current.flatMap { results[id: $0]?.id } ?? ids.first
        let target = { highlighted.flatMap { results[id: $0]?.id } ?? fallback }
        let visibleHighlight = query != nil && (isSearchFocused || isSearching) ? target() : nil

        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            query.map { query in
                SearchField(text: query).focused($isSearchFocused).onSubmit { visit(target()) }.onListStep(in: ids, from: target(), highlighting: $highlighted, locale: locale) { id in
                    results[id: id]?.title
                }.padding([.horizontal, .top], theme.spacing.sm)
            }

            ScrollViewReader { viewport in
                List(selection: Binding(get: { current }, set: { visit($0) })) {
                    ForEach(groups.elements, id: \.key) { group in
                        Section {
                            ForEach(group.value.results, id: \.result.id) { result, title, subtitle in
                                let metadata = pane(result.id.pane)
                                CollectionRow(title, subtitle: subtitle, isHighlighted: visibleHighlight == result.id) {
                                    metadata.map { SystemSymbol($0.systemImage).resolved.image.foregroundStyle(theme.colors.secondary).frame(minWidth: theme.spacing.lg).accessibilityHidden(true) }
                                }.badge(result.id.row == nil ? metadata?.badge : nil).tag(result.id)
                            }
                        } header: {
                            switch (isSearching, group.value.header) {
                            case (true, _): Text("^[\(results.count) result](inflect: true)", bundle: .module)
                            case (false, let header?) where !header.isEmpty: VStack(alignment: .leading) { header }
                            case (false, _): EmptyView()
                            }
                        }
                    }
                }.listStyle(.sidebar).overlay { ids.isEmpty ? ContentUnavailableView.search(text: text) : nil }.onChange(of: visibleHighlight, initial: true) { _, highlight in
                    switch highlight {
                    case let id?: viewport.scrollTo(id)
                    case nil: ()
                    }
                }
            }
        }.speaksMatches(results.count, of: text).onExitCommand(perform: text.isEmpty ? nil : { query?.wrappedValue = "" }).onChange(of: ids) { highlighted = target() }.onChange(of: text) {
            highlighted = fallback
        }.onChange(of: current, initial: true) { highlighted = isSearching ? target() : fallback }.onChange(of: search.focusRequests) { isSearchFocused = true }
    }

}

private struct SettingsPage: View {
    let item: (SettingsPane, Subview)?
    let search: SettingsSearch

    @Environment(\.theme.spacing.contentPadding) private var defaultPadding
    @Environment(\.navigationPage) private var navigation
    @Environment(\.settingsPagePadding) private var padding
    @Environment(\.settingsPageSurface) private var surface
    @State private var position = ScrollPosition(idType: SettingsLocation.self)

    var body: some View {
        let metadata = item?.0
        let page = item?.1
        let target = search.reveal.flatMap { reveal in search.isPending && navigation?.isCurrent == true && navigation === reveal.page && metadata?.id == reveal.target.pane ? reveal : nil }

        return ScrollViewReader { viewport in
            Group {
                switch metadata?.presentation {
                case .scrolling:
                    ScrollView { page.padding(padding ?? defaultPadding).frame(maxWidth: .infinity, alignment: .topLeading).scrollTargetLayout() }.scrollPosition($position).scrollBounceBehavior(
                        .basedOnSize
                    ).scrollEdgeEffectStyle(.soft, for: .vertical)
                case .native, nil: page
                }
            }.onChange(of: target.map(ObjectIdentifier.init), initial: true) {
                switch (target, metadata?.presentation) {
                case (let pending?, .scrolling?): position.scrollTo(id: pending.target, anchor: .center)
                case (let pending?, .native?): viewport.scrollTo(pending.target, anchor: .center)
                default: ()
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).surface(surface, in: Rectangle()).navigationTitle(metadata.map { pane in Text(pane.title) } ?? Text(""))
            .navigationSubtitle(metadata?.subtitle.map { Text($0) } ?? Text(""))
    }
}

private struct SettingsTargetModifier: ViewModifier {
    let id: String

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.settingsSearch) private var search
    @Environment(\.settingsPaneID) private var pane
    @Environment(\.navigationPage) private var navigation

    @FocusState private var isFocused: Bool

    @AccessibilityFocusState private var hasAccessibilityFocus: Bool

    @State private var reveals = 0

    func body(content: Content) -> some View {
        let location = SettingsLocation(pane: pane ?? SettingsPane.identifier(id), row: id)
        let request = search?.reveal.flatMap { $0.target == location && search?.isPending == true && navigation === $0.page && navigation?.isCurrent == true ? $0 : nil }

        return content.id(location).focused($isFocused).accessibilityFocused($hasAccessibilityFocus).background {
            theme.surfaceShape(.control).fill(theme.colors.selected).padding(-theme.spacing.xs).phaseAnimator([0.0, 1.0], trigger: reveals) { tint, opacity in
                tint.opacity(opacity)
            } animation: { opacity in
                let motion = theme.motion
                let delay = motionPolicy.permitsMotion ? motion.gentle.duration : motion.reducedDuration
                return opacity > 0 ? motion.animation(.micro, policy: motionPolicy) : motion.animation(.gentle, policy: motionPolicy)?.delay(delay)
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.background {
            request.map { request in
                Color.clear.windowAnchor { view, window in
                    request.reveal(view, in: window, for: search) {
                        isFocused = true
                        hasAccessibilityFocus = true
                        reveals += 1
                    }
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSView {
    fileprivate func revealInViewport() -> Bool {
        sequence(first: self as NSView, next: \.enclosingScrollView).forEach { source in
            let shown = visibleRect.isEmpty || source === self ? source.convert(bounds, from: self).intersection(source.bounds) : source.visibleRect
            source.scrollToVisible(shown)
        }
        return !visibleRect.isEmpty
    }
}

extension ContainerValues { @Entry fileprivate var settingsPane: SettingsPane? }

extension EnvironmentValues {
    @Entry public var settingsSearch: SettingsSearch?
    @Entry public var settingsPagePadding: CGFloat?
    @Entry public var settingsPageSurface: SurfaceStyle.Tier? = .opaque(.canvas)
    @Entry fileprivate var settingsPaneID: SettingsPane.ID?
}

extension View {
    public func settingsPane(
        _ title: LocalizedStringResource, systemImage: String, id: (any Hashable & Sendable)? = nil, subtitle: LocalizedStringResource? = nil, keywords: [String] = [],
        searchEntries: [SettingsSearchEntry] = [], badge: Text? = nil, scrolls: Bool = true
    ) -> some View {
        let key: any Hashable & Sendable = id ?? title.key
        let paneID = SettingsPane.identifier(key)
        return environment(\.settingsPaneID, paneID).containerValue(
            \.settingsPane,
            SettingsPane(
                id: paneID, title: title, systemImage: systemImage, subtitle: subtitle, keywords: keywords, searchEntries: searchEntries, badge: badge, presentation: scrolls ? .scrolling : .native))
    }

    public func settingsSearchTarget(_ id: String) -> some View { modifier(SettingsTargetModifier(id: id)) }
}
