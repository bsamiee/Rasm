internal import Accessibility
internal import Algorithms
private import AppKit
internal import ConcurrencyExtras
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import Observation
internal import OrderedCollections
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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
}

private struct SettingsLocation: Hashable, Sendable {
    let pane: SettingsPane.ID
    var row: String?
}

private struct SettingsResult: Identifiable, Sendable {
    let pane: SettingsPane
    var row: SettingsSearchEntry?

    var id: SettingsLocation { SettingsLocation(pane: pane.id, row: row?.id) }
    var title: LocalizedStringResource { row?.title ?? pane.title }
    var subtitle: LocalizedStringResource? { row == nil ? pane.subtitle : pane.title }
    var keywords: [String] { row?.keywords ?? pane.keywords }

    func candidate(in locale: Locale) -> SearchableCandidate { SearchableCandidate(title: title.resolved(in: locale), keywords: keywords, subtitle: subtitle?.resolved(in: locale)) }
}

private struct SettingsSelection: Equatable {
    let catalog: OrderedSet<SettingsPane.ID>
    let requested: SettingsPane.ID?
    let active: SettingsPane.ID?
    let page: ObjectIdentifier
    let activeTargets: Set<String>
}

@MainActor private final class SettingsReveal {
    let page: NavigationPage
    let target: SettingsLocation
    fileprivate(set) var isPending = true
    private var attempt: Task<Void, Never>?

    init(_ target: SettingsLocation, on page: NavigationPage) { (self.target, self.page) = (target, page) }

    func reveal(_ view: NSView, while isCurrent: @escaping @MainActor () -> Bool, then revealed: @escaping @MainActor () -> Void) {
        attempt =
            attempt
            ?? Task { [weak view] in
                attempt = nil
                switch view {
                case let view? where isPending && isCurrent() && (unsafe view.window) != nil && !view.isHiddenOrHasHiddenAncestor && !view.bounds.isEmpty && view.revealInViewport():
                    isPending = false
                    revealed()
                default: break
                }
            }
    }
}

@MainActor @Observable public final class SettingsSearch {
    public internal(set) var query = ""
    fileprivate var reveal: SettingsReveal?

    public var target: String? { reveal?.target.row }

    fileprivate func finish() { reveal.take()?.isPending = false }
}

public struct SettingsShell<Selection: Hashable & Sendable, Content: View>: View {
    private let selection: Binding<Selection>?
    private let sidebarWidth: CGFloat?
    private let isSearchable: Bool
    private let content: Content

    @Environment(\.theme) private var theme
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
        let requestedID = selection.map { binding in ConcurrencyExtras.AnyHashableSendable(binding.wrappedValue) }

        Group(sections: content.environment(\.settingsSearch, search)) { sections in
            let entries = OrderedDictionary(
                sections.flatMap { section in section.content.compactMap { subview in subview.containerValues.settingsPane.map { pane in (pane.id, (pane: pane, subview: subview, section: section)) } }
                }, uniquingKeysWith: { first, _ in first })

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
                    sidebarWidth ?? theme.panels.sidebarWidth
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
                switch (base, previous.catalog) {
                case (root, current.catalog): break
                default:
                    base = root
                    routes.retainRoutes(above: root, admitting: catalog.contains)
                }
                switch current.requested {
                case let id? where id != previous.requested && id != previous.active && id != activeID && catalog.contains(id): visit(SettingsLocation(pane: id), from: activeID)
                default: break
                }
                let activePane = routes.plan.path.last(where: catalog.contains) ?? root
                switch search.reveal {
                case let reveal?
                where activePane != reveal.target.pane || routes.top !== reveal.page || entries[reveal.target.pane]?.pane.searchEntries.contains(where: { $0.id == reveal.target.row }) != true:
                    search.finish()
                default: break
                }
                switch (selection, activePane?.base as? Selection) {
                case (let binding?, let value?) where binding.wrappedValue != value: binding.wrappedValue = value
                default: break
                }
            }
        }
    }

    private func historyButton(_ direction: NavigationDirection, key: KeyEquivalent, symbol: String, title: LocalizedStringResource) -> some View {
        Button {
            switch routes.step(direction) {
            case .success: search.finish()
            case .failure: break
            }
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: symbol)
            }
        }.keyboardShortcut(key, modifiers: .command).disabled(!routes.canStep(direction)).help(Text(title))
    }

    private func visit(_ location: SettingsLocation?, from active: SettingsPane.ID?) {
        let current = routes.plan.path.last ?? base ?? active
        let opened: Result<Void, NavigationError>? = location.map { destination in current == destination.pane ? .success(()) : routes.push(destination.pane) }
        switch (location, opened) {
        case (let destination?, .success):
            search.finish()
            search.reveal = destination.row.map { _ in SettingsReveal(destination, on: routes.top) }
        case (.some, .failure), (_, nil), (nil, _): break
        }
    }
}

private struct SettingsNavigator: View {
    let entries: OrderedDictionary<SettingsPane.ID, (pane: SettingsPane, subview: Subview, section: SectionConfiguration)>
    let activeID: SettingsPane.ID?
    let isSearchable: Bool
    @Bindable var search: SettingsSearch
    let visit: @MainActor (SettingsLocation?) -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        let query = isSearchable ? $search.query : nil
        let matcher = SearchMatcher(query?.wrappedValue ?? "", locale: locale)
        let currentPane = activeID.map { SettingsLocation(pane: $0) }
        let target = search.reveal?.target
        let selected = target?.pane == activeID ? target : currentPane
        let (groups, current) =
            matcher.isEmpty
            ? (
                OrderedDictionary(grouping: entries.values) { Optional($0.section.id) }.mapValues { group in (header: group.first?.section.header, results: group.map { SettingsResult(pane: $0.pane) })
                }, currentPane
            ) : (ranked(matcher), selected)
        return SettingsSidebar(groups: groups, current: current, matcher: matcher, query: query, visit: visit)
    }

    private func ranked(_ matcher: SearchMatcher) -> OrderedDictionary<SectionConfiguration.ID?, (header: SubviewsCollection?, results: [SettingsResult])> {
        let candidates = entries.values.flatMap { entry in [SettingsResult(pane: entry.pane)] + entry.pane.searchEntries.uniqued(on: \.id).map { SettingsResult(pane: entry.pane, row: $0) } }
        let results = matcher.ranked(candidates) { result in result.candidate(in: locale) }
        return OrderedDictionary(grouping: results) { _ in SectionConfiguration.ID?.none }.mapValues { (nil, $0) }
    }
}

private struct SettingsSidebar: View {
    let groups: OrderedDictionary<SectionConfiguration.ID?, (header: SubviewsCollection?, results: [SettingsResult])>
    let current: SettingsLocation?
    let matcher: SearchMatcher
    let query: Binding<String>?
    let visit: @MainActor (SettingsLocation?) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme
    @State private var highlighted: SettingsLocation?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let isSearching = !matcher.isEmpty
        let results = IdentifiedArray(uniqueElements: groups.values.lazy.flatMap(\.results))
        let ids = results.ids
        let text = query?.wrappedValue ?? ""
        let fallback = isSearching ? ids.first : current.flatMap { results[id: $0]?.id } ?? ids.first
        let target = { highlighted.flatMap { results[id: $0]?.id } ?? fallback }
        let visibleHighlight = query != nil && (isSearchFocused || isSearching) ? target() : nil

        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            query.map { query in
                SearchField(text: query).focused($isSearchFocused).onSubmit { visit(target()) }.onListStep { offset in
                    let next = RovingFocus.step(in: ids, current: target(), offset: offset)
                    highlighted = next ?? highlighted
                    next.flatMap(ids.firstIndex(of:)).map { index in AccessibilityNotification.Announcement(highlighting: results[index].title, at: index, of: ids.count) }?.post()
                    return next != nil
                }.padding([.horizontal, .top], theme.spacing.sm).background {
                    Button(.find) { isSearchFocused = true }.keyboardShortcut("f", modifiers: .command).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
                }
            }

            ScrollViewReader { viewport in
                List(selection: Binding(get: { current }, set: { visit($0) })) {
                    ForEach(groups.elements, id: \.key) { group in
                        Section {
                            ForEach(group.value.results) { result in row(result, highlighted: visibleHighlight == result.id).tag(result.id) }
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
                    case nil: break
                    }
                }
            }
        }.speaksMatches(results.count, of: text).onExitCommand(perform: text.isEmpty ? nil : { query?.wrappedValue = "" }).onChange(of: ids) { highlighted = target() }.onChange(of: text) {
            highlighted = fallback
        }.onChange(of: current, initial: true) { highlighted = isSearching ? target() : fallback }
    }

    private func row(_ result: SettingsResult, highlighted: Bool) -> some View {
        let (title, subtitle) = matcher.emphasized(result.candidate(in: locale))
        return CollectionRow(title, subtitle: subtitle, isHighlighted: highlighted) {
            Image(systemName: result.pane.systemImage).foregroundStyle(theme.colors.secondary).frame(minWidth: theme.spacing.lg).accessibilityHidden(true)
        }.badge(result.row == nil ? result.pane.badge : nil)
    }
}

private struct SettingsPage: View {
    let item: (SettingsPane, Subview)?
    let search: SettingsSearch

    @Environment(\.theme) private var theme
    @Environment(\.navigationPage) private var navigation

    var body: some View {
        let metadata = item?.0
        let page = item?.1
        let target = search.reveal.flatMap { reveal in navigation?.isCurrent == true && navigation === reveal.page && metadata?.id == reveal.target.pane ? reveal : nil }

        return ScrollViewReader { viewport in
            Group {
                switch metadata?.presentation {
                case .scrolling:
                    ScrollView { page.padding(theme.spacing.xl).frame(maxWidth: .infinity, alignment: .topLeading) }.scrollBounceBehavior(.basedOnSize).scrollEdgeEffectStyle(.soft, for: .vertical)
                case .native, nil: page
                }
            }.onChange(of: target.map(ObjectIdentifier.init), initial: true) {
                switch target {
                case let pending? where pending.isPending: viewport.scrollTo(AnyHashable(pending.target), anchor: .center)
                default: break
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(theme.colors.canvas).navigationTitle(metadata.map { pane in Text(pane.title) } ?? Text(""))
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
        let location = pane.map { SettingsLocation(pane: $0, row: id) }
        let request = search?.reveal.flatMap { $0.target == location && $0.isPending && navigation?.isCurrent != false ? $0 : nil }

        return content.id(location.map { AnyHashable($0) } ?? AnyHashable(id)).focused($isFocused).accessibilityFocused($hasAccessibilityFocus).background {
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
                    (window == nil ? nil : request)?.reveal(view, while: { navigation?.isCurrent != false }) {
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
            switch (source.enclosingScrollView, source === self || visibleRect.isEmpty) {
            case (.some, true): _ = source.scrollToVisible(source.convert(bounds, from: self).intersection(source.bounds))
            default: break
            }
        }
        return !visibleRect.isEmpty
    }
}

extension ContainerValues { @Entry fileprivate var settingsPane: SettingsPane? }

extension EnvironmentValues {
    @Entry public var settingsSearch: SettingsSearch?
    @Entry fileprivate var settingsPaneID: SettingsPane.ID?
}

extension View {
    public func settingsPane(
        _ title: LocalizedStringResource, systemImage: String, id: (any Hashable & Sendable)? = nil, subtitle: LocalizedStringResource? = nil, keywords: [String] = [],
        searchEntries: [SettingsSearchEntry] = [], badge: Text? = nil, scrolls: Bool = true
    ) -> some View {
        let paneID = ConcurrencyExtras.AnyHashableSendable(id ?? title.key)
        return environment(\.settingsPaneID, paneID).containerValue(
            \.settingsPane,
            SettingsPane(
                id: paneID, title: title, systemImage: systemImage, subtitle: subtitle, keywords: keywords, searchEntries: searchEntries, badge: badge, presentation: scrolls ? .scrolling : .native))
    }

    public func settingsSearchTarget(_ id: String) -> some View { modifier(SettingsTargetModifier(id: id)) }
}
