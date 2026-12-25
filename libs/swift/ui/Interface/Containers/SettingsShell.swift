internal import Accessibility
private import AppKit
internal import ConcurrencyExtras
public import Foundation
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
    let catalog: [SettingsPane.ID]
    let requested: SettingsPane.ID?
    let active: SettingsPane.ID?
    let page: ObjectIdentifier
    let activeTargets: Set<String>
}

@MainActor private final class SettingsReveal {
    let page: NavigationPage
    let target: SettingsLocation
    var isPending = true

    init(_ target: SettingsLocation, on page: NavigationPage) { (self.target, self.page) = (target, page) }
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
            let panes = entries.values.map(\.pane)
            let groups = Dictionary(uniqueKeysWithValues: entries.map { id, entry in (id, entry.section) })
            let selectionState = SettingsSelection(
                catalog: Array(catalog), requested: requestedID, active: activeID, page: ObjectIdentifier(routes.top),
                activeTargets: Set(activeID.flatMap { entries[$0]?.pane.searchEntries.map(\.id) } ?? []))

            NavigationSplitView {
                SettingsNavigator(panes: panes, sections: groups, activeID: activeID, isSearchable: isSearchable, search: search) { visit($0, from: activeID) }.navigationSplitViewColumnWidth(
                    sidebarWidth ?? theme.panels.sidebarWidth
                ).toolbar(removing: .sidebarToggle)
            } detail: {
                RoutedStack(routes, showsNativeBackButton: false) {
                    SettingsPage(item: root.flatMap { entries[$0] }.map { entry in (entry.pane, entry.subview) }, search: search)
                } destination: { id in
                    SettingsPage(item: entries[id].map { entry in (entry.pane, entry.subview) }, search: search)
                }.toolbar {
                    ToolbarItemGroup(placement: .navigation) {
                        historyButton(.back, key: "[", symbol: "chevron.backward", title: LocalizedStringResource("Back", bundle: .module))
                        historyButton(.forward, key: "]", symbol: "chevron.forward", title: LocalizedStringResource("Forward", bundle: .module))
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
    let panes: [SettingsPane]
    let sections: [SettingsPane.ID: SectionConfiguration]
    let activeID: SettingsPane.ID?
    let isSearchable: Bool
    let search: SettingsSearch
    let visit: @MainActor (SettingsLocation?) -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        let matcher = SearchMatcher(search.query, locale: locale)
        let candidates = panes.flatMap { pane in [SettingsResult(pane: pane)] + pane.searchEntries.map { SettingsResult(pane: pane, row: $0) } }
        let results = OrderedDictionary(candidates.map { result in (result.id, result) }, uniquingKeysWith: { first, _ in first }).values.elements
        let matches = matcher.isEmpty ? results.filter { result in result.row == nil } : matcher.ranked(results) { result in result.candidate(in: locale) }
        let headers = matcher.isEmpty ? Dictionary(uniqueKeysWithValues: matches.compactMap { result in sections[result.id.pane].map { (result.id, $0) } }) : [:]
        let currentPane = activeID.map { SettingsLocation(pane: $0) }
        let location = search.reveal?.target
        let current = matcher.isEmpty || location?.pane != activeID ? currentPane : location ?? currentPane

        SettingsSidebar(
            groups: OrderedDictionary(grouping: matches) { result in headers[result.id]?.id }, headers: headers.mapValues(\.header), current: current, matcher: matcher, isSearchable: isSearchable,
            search: search, visit: visit)
    }
}

private struct SettingsSidebar: View {
    let groups: OrderedDictionary<SectionConfiguration.ID?, [SettingsResult]>
    let headers: [SettingsLocation: SubviewsCollection]
    let current: SettingsLocation?
    let matcher: SearchMatcher
    let isSearchable: Bool
    @Bindable var search: SettingsSearch
    let visit: @MainActor (SettingsLocation?) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme
    @State private var highlighted: SettingsLocation?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        let isSearching = !matcher.isEmpty
        let results = Array(groups.values.joined())
        let ids = results.map(\.id)
        let highlightedID = highlighted.flatMap { ids.contains($0) ? $0 : nil }
        let fallback = (isSearching ? nil : current.flatMap { ids.contains($0) ? $0 : nil }) ?? ids.first

        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            isSearchable
                ? SearchField(text: $search.query).focused($isSearchFocused).onSubmit { visit(highlightedID ?? fallback) }.onListStep { offset in
                    let next = RovingFocus.step(in: ids, current: highlightedID ?? fallback, offset: offset)
                    highlighted = next ?? highlighted
                    next.flatMap(ids.firstIndex(of:)).map { index in AccessibilityNotification.Announcement(highlighting: results[index].title, at: index, of: ids.count) }?.post()
                    return next != nil
                }.padding([.horizontal, .top], theme.spacing.sm).background {
                    Button(.find) { isSearchFocused = true }.keyboardShortcut("f", modifiers: .command).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
                } : nil

            List(selection: Binding(get: { current }, set: { visit($0) })) {
                ForEach(groups.elements, id: \.key) { group in
                    Section {
                        ForEach(group.value) { result in row(result, highlighted: isSearching && highlightedID == result.id).tag(result.id) }
                    } header: {
                        isSearching ? Text("^[\(results.count) result](inflect: true)", bundle: .module) : nil
                        group.value.first.flatMap { headers[$0.id] }.flatMap { header in header.isEmpty ? nil : header }
                    }
                }
            }.listStyle(.sidebar).overlay { ids.isEmpty ? ContentUnavailableView.search(text: search.query) : nil }
        }.speaksMatches(results.count, of: search.query).onExitCommand(perform: search.query.isEmpty ? nil : { search.query = "" }).onChange(of: ids) { highlighted = highlightedID ?? fallback }
            .onChange(of: search.query) { highlighted = fallback }.onChange(of: current, initial: true) { highlighted = isSearching ? highlightedID ?? fallback : fallback }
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
    @Environment(\.settingsSearch) private var search
    @Environment(\.settingsPaneID) private var pane
    @Environment(\.navigationPage) private var navigation
    @FocusState private var isFocused: Bool
    @AccessibilityFocusState private var hasAccessibilityFocus: Bool
    @State private var reveals = 0

    func body(content: Content) -> some View {
        let location = pane.map { SettingsLocation(pane: $0, row: id) }
        let request = search?.reveal.flatMap { $0.target == location && $0.isPending ? $0 : nil }

        return content.id(location.map { AnyHashable($0) } ?? AnyHashable(id)).focused($isFocused).accessibilityFocused($hasAccessibilityFocus).background {
            theme.surfaceShape(.control).fill(theme.colors.selected).padding(-theme.spacing.xs).phaseAnimator([0.0, 1.0], trigger: reveals) { tint, opacity in
                tint.opacity(opacity)
            } animation: { opacity in
                opacity > 0 ? Animation.easeOut(duration: 0.2) : Animation.easeIn(duration: 0.6).delay(0.8)
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.background {
            request.map { request in
                SettingsRevealAnchor(isPending: { request.isPending && navigation?.isCurrent != false }) {
                    request.isPending = false
                    isFocused = true
                    hasAccessibilityFocus = true
                    reveals += 1
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

private struct SettingsRevealAnchor: NSViewRepresentable {
    final class Anchor: NSView {
        var request: SettingsRevealAnchor?
        private var delivery: Task<Void, Never>?

        override func hitTest(_: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            schedule()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            schedule()
        }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            schedule()
        }

        override func layout() {
            super.layout()
            schedule()
        }

        func schedule() {
            switch (delivery, request, unsafe window) {
            case (nil, .some, .some):
                delivery = Task { @MainActor [weak self] in
                    switch self {
                    case let anchor?:
                        anchor.delivery = nil
                        switch anchor.request {
                        case let request? where request.isPending() && (unsafe anchor.window) != nil && !anchor.isHiddenOrHasHiddenAncestor && !anchor.bounds.isEmpty && anchor.revealInViewport():
                            anchor.request = nil
                            request.didReveal()
                        default: break
                        }
                    case nil: break
                    }
                }
            default: break
            }
        }

        private func revealInViewport() -> Bool {
            sequence(first: self as NSView, next: \.enclosingScrollView).forEach { source in
                switch (source.enclosingScrollView, source === self || visibleRect.isEmpty) {
                case (.some, true): _ = source.scrollToVisible(source.convert(bounds, from: self).intersection(source.bounds))
                default: break
                }
            }
            return !visibleRect.isEmpty
        }
    }

    let isPending: @MainActor () -> Bool
    let didReveal: @MainActor () -> Void

    func makeNSView(context _: Context) -> Anchor {
        let view = Anchor(frame: .zero)
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: Anchor, context _: Context) {
        view.request = self
        view.schedule()
    }

    static func dismantleNSView(_ view: Anchor, coordinator _: Void) { view.request = nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
