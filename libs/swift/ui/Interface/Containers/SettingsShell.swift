private import AppKit
internal import ConcurrencyExtras
public import Foundation
internal import OrderedCollections
internal import Search
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct SettingsSearchEntry: Identifiable, Sendable {
    public let id: String
    public let title: LocalizedStringResource
    public let keywords: [String]

    public init(id: String, title: LocalizedStringResource, keywords: [String] = []) {
        self.id = id
        self.title = title
        self.keywords = keywords
    }
}

private struct SettingsPane: Identifiable, Sendable {
    let id: ConcurrencyExtras.AnyHashableSendable
    let title: LocalizedStringResource
    let systemImage: String
    let subtitle: LocalizedStringResource?
    let keywords: [String]
    let searchEntries: [SettingsSearchEntry]
    enum Presentation { case scrolling, native }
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
}

private struct SettingsScrollID: Hashable, Sendable {
    let address: [UUID]
    let pane: SettingsPane.ID
    let row: String

    var location: SettingsLocation { SettingsLocation(pane: pane, row: row) }
}

private struct SettingsSelection: Equatable {
    let catalog: [SettingsPane.ID]
    let requested: SettingsPane.ID?
    let active: SettingsPane.ID?
    let address: [UUID]?
    let activeTargets: Set<String>
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor private final class SettingsReveal {
    let revision = UUID()
    nonisolated let target: SettingsScrollID
    var isPending = true

    init(target: SettingsScrollID) { self.target = target }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var settingsPane: SettingsPane? }

extension EnvironmentValues {
    @Entry public var settingsQuery = ""
    @Entry fileprivate var settingsReveal: SettingsReveal?
    @Entry fileprivate var settingsScope: (pane: SettingsPane.ID, navigation: NavigationContext)?

    public var settingsTarget: String? { settingsReveal?.target.row }
}

extension View {
    public func settingsPane(
        _ title: LocalizedStringResource, systemImage: String, id: (any Hashable & Sendable)? = nil, subtitle: LocalizedStringResource? = nil, keywords: [String] = [],
        searchEntries: [SettingsSearchEntry] = [], scrolls: Bool = true
    ) -> some View {
        containerValue(
            \.settingsPane,
            SettingsPane(
                id: ConcurrencyExtras.AnyHashableSendable(id ?? title.key), title: title, systemImage: systemImage, subtitle: subtitle, keywords: keywords, searchEntries: searchEntries,
                presentation: scrolls ? .scrolling : .native))
    }

    public func settingsSearchTarget(_ id: String) -> some View { modifier(SettingsTargetModifier(id: id)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SettingsShell<Selection: Hashable & Sendable, Content: View>: View {
    // --- [STATE]

    private let selection: Binding<Selection>?
    private let sidebarWidth: CGFloat
    private let isSearchable: Bool
    private let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @State private var query = ""
    @State private var highlighted: SettingsLocation?
    @State private var base: SettingsPane.ID?
    @State private var reveal: SettingsReveal?
    @State private var routes = NavigationRoutes<SettingsPane.ID>()

    public init(selection: Binding<Selection>?, sidebarWidth: CGFloat = PanelMetrics.standard.sidebarDefaultWidth, isSearchable: Bool = true, @ContentBuilder content: () -> Content) {
        self.selection = selection
        self.sidebarWidth = sidebarWidth.isFinite && sidebarWidth > 0 ? sidebarWidth : PanelMetrics.standard.sidebarDefaultWidth
        self.isSearchable = isSearchable
        self.content = content()
    }

    public init(sidebarWidth: CGFloat = PanelMetrics.standard.sidebarDefaultWidth, isSearchable: Bool = true, @ContentBuilder content: () -> Content) where Selection == String {
        self.init(selection: nil, sidebarWidth: sidebarWidth, isSearchable: isSearchable, content: content)
    }

    // --- [PRESENTATION]

    public var body: some View {
        let requestedID = selection.map { binding in ConcurrencyExtras.AnyHashableSendable(binding.wrappedValue) }

        Group(sections: content) { sections in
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
                catalog: Array(catalog), requested: requestedID, active: activeID, address: routes.context(for: routes.entries.last)?.address,
                activeTargets: Set(activeID.flatMap { entries[$0]?.pane.searchEntries.map(\.id) } ?? []))

            NavigationSplitView {
                sidebar(panes, sections: groups, activeID: activeID).navigationSplitViewColumnWidth(sidebarWidth)
            } detail: {
                RoutedStack(routes, showsNativeBackButton: false) {
                    SettingsPage(item: root.flatMap { entries[$0] }.map { entry in (entry.pane, entry.subview) }, query: query, reveal: reveal)
                } destination: { id in
                    SettingsPage(item: entries[id].map { entry in (entry.pane, entry.subview) }, query: query, reveal: reveal)
                }.toolbar {
                    ToolbarItemGroup(placement: .navigation) {
                        historyButton(.back, symbol: "chevron.backward", title: LocalizedStringResource("Back", bundle: .module))
                        historyButton(.forward, symbol: "chevron.forward", title: LocalizedStringResource("Forward", bundle: .module))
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
                switch reveal?.target {
                case let target?
                where activePane != target.pane || routes.context(for: routes.entries.last)?.address != target.address
                    || entries[target.pane]?.pane.searchEntries.contains(where: { $0.id == target.row }) != true:
                    reveal.take()?.isPending = false
                default: break
                }
                switch (selection, activePane?.base as? Selection) {
                case (let binding?, let value?) where binding.wrappedValue != value: binding.wrappedValue = value
                default: break
                }
            }
        }
    }

    private func historyButton(_ direction: NavigationDirection, symbol: String, title: LocalizedStringResource) -> some View {
        Button {
            (routes.step(direction) ? reveal.take() : nil)?.isPending = false
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: symbol)
            }
        }.disabled(!routes.canStep(direction)).help(Text(title))
    }

    private func visit(_ location: SettingsLocation, from active: SettingsPane.ID?) {
        let current = routes.plan.path.last ?? base ?? active
        let accepted = current == location.pane || routes.push(location.pane) ? location : nil
        switch accepted {
        case let destination?:
            reveal?.isPending = false
            let address = routes.context(for: routes.entries.last)?.address
            reveal = destination.row.flatMap { row in address.map { SettingsReveal(target: SettingsScrollID(address: $0, pane: destination.pane, row: row)) } }
        case nil: break
        }
    }

    private func sidebar(_ panes: [SettingsPane], sections: [SettingsPane.ID: SectionConfiguration], activeID: SettingsPane.ID?) -> some View {
        let matcher = SearchMatcher(query, locale: locale)
        let candidates = panes.flatMap { pane in [SettingsResult(pane: pane)] + pane.searchEntries.map { SettingsResult(pane: pane, row: $0) } }
        let results = OrderedDictionary(candidates.map { result in (result.id, result) }, uniquingKeysWith: { first, _ in first }).values.elements
        let matches =
            matcher.isEmpty
            ? results.filter { result in result.row == nil }
            : matcher.ranked(results) { result in SearchableCandidate(title: localized(result.title), keywords: result.keywords, subtitle: result.subtitle.map(localized)) }
        let resultSections = matcher.isEmpty ? Dictionary(uniqueKeysWithValues: matches.compactMap { result in sections[result.id.pane].map { (result.id, $0) } }) : [:]
        let visible = OrderedDictionary(grouping: matches) { result in resultSections[result.id]?.id }.values.flatMap(\.self)
        let ids = visible.map(\.id)
        let currentPane = activeID.map { SettingsLocation(pane: $0) }
        let location = reveal?.target.location
        let current = matcher.isEmpty || location?.pane != activeID ? currentPane : location ?? currentPane
        let highlightedID = highlighted.flatMap { ids.contains($0) ? $0 : nil }
        let fallback = (matcher.isEmpty ? current.flatMap { ids.contains($0) ? $0 : nil } : nil) ?? ids.first

        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            isSearchable
                ? FieldControl(
                    .search,
                    mode: .search(
                        $query,
                        onSubmit: {
                            switch highlightedID ?? fallback {
                            case let destination?: visit(destination, from: activeID)
                            case nil: break
                            }
                        }
                    ), chrome: .glass
                ).onKeyPress(
                    keys: [.upArrow, .downArrow], phases: [.down, .repeat]
                ) { press in
                    let offset: Int? =
                        switch (press.key, press.modifiers.isEmpty) {
                        case (.upArrow, true): -1
                        case (.downArrow, true): 1
                        default: nil
                        }
                    return offset.flatMap { RovingFocus.step(in: ids, current: highlightedID ?? fallback, offset: $0, boundary: .clamp) }.map { next in
                        highlighted = next
                        return .handled
                    } ?? .ignored
                }.padding([.horizontal, .top], theme.spacing.sm) : nil

            SelectableList(
                results, selection: .activation(selected: Set(current.map { [$0] } ?? [])), selectionKey: \.id, visibleItems: visible, highlightedID: $highlighted, sectionsByItem: resultSections,
                onActivate: { result in visit(result.id, from: activeID) }
            ) { result, isSelected, isHighlighted in
                CollectionRow(Text(result.title), subtitle: result.subtitle.map { Text($0) }, isSelected: isSelected, isHighlighted: isHighlighted) {
                    Image(systemName: result.pane.systemImage).foregroundStyle(isSelected ? theme.colors.accent : theme.colors.secondary).frame(minWidth: theme.spacing.lg).accessibilityHidden(true)
                }
            }
        }.onKeyPress(.escape) {
            switch query {
            case "": return .ignored
            default:
                query = ""
                return .handled
            }
        }.onChange(of: ids) { highlighted = highlighted.flatMap { ids.contains($0) ? $0 : nil } ?? fallback }.onChange(of: query) { highlighted = fallback }.onChange(of: current, initial: true) {
            highlighted = matcher.isEmpty ? fallback : highlighted.flatMap { ids.contains($0) ? $0 : nil } ?? fallback
        }
    }

    private func localized(_ resource: LocalizedStringResource) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }
}

private struct SettingsPage: View {
    let item: (SettingsPane, Subview)?
    let query: String
    let reveal: SettingsReveal?

    @Environment(\.theme) private var theme
    @Environment(\.navigationContext) private var navigation

    var body: some View {
        let metadata = item?.0
        let scope = metadata.flatMap { metadata in navigation.map { (pane: metadata.id, navigation: $0) } }
        let target = reveal.flatMap { reveal in navigation?.isCurrent() == true && navigation?.address == reveal.target.address && metadata?.id == reveal.target.pane ? reveal : nil }
        let page = item?.1.environment(\.settingsQuery, query).environment(\.settingsReveal, target).environment(\.settingsScope, scope)

        return ScrollViewReader { viewport in
            Group {
                switch metadata?.presentation {
                case .scrolling: ScrollView { page.padding(theme.spacing.xl).frame(maxWidth: .infinity, alignment: .topLeading) }.scrollBounceBehavior(.basedOnSize).scrollEdgeEffectStyle(.soft, for: .vertical)
                case .native, nil: page
                }
            }.onChange(of: target?.revision, initial: true) {
                switch target {
                case let pending? where pending.isPending && navigation?.isCurrent() == true: viewport.scrollTo(AnyHashable(pending.target), anchor: .center)
                default: break
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(theme.colors.canvas).navigationTitle(metadata.map { pane in Text(pane.title) } ?? Text(""))
            .navigationSubtitle(metadata?.subtitle.map { Text($0) } ?? Text(""))
    }
}

private struct SettingsTargetModifier: ViewModifier {
    let id: String

    @Environment(\.settingsReveal) private var reveal
    @Environment(\.settingsScope) private var scope
    @Environment(\.navigationContext) private var navigation
    @FocusState private var isFocused: Bool
    @AccessibilityFocusState private var hasAccessibilityFocus: Bool

    func body(content: Content) -> some View {
        let key = scope.map { SettingsScrollID(address: $0.navigation.address, pane: $0.pane, row: id) }
        let destination = reveal.flatMap { $0.target == key ? $0 : nil }

        return content.id(key.map { AnyHashable($0) } ?? AnyHashable(id)).focused($isFocused).accessibilityFocused($hasAccessibilityFocus).background {
            (destination?.isPending == true ? destination : nil).map { request in
                SettingsRevealAnchor(isPending: { request.isPending && scope?.navigation.isCurrent() == true && navigation?.isCurrent() != false }) {
                    request.isPending = false
                    isFocused = true
                    hasAccessibilityFocus = true
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

private struct SettingsRevealAnchor: NSViewRepresentable {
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
            let sources = sequence(first: self as NSView) { $0.enclosingScrollView }
            return sources.allSatisfy { source in
                switch (source.enclosingScrollView, source === self || visibleRect.isEmpty) {
                case (let owner?, true):
                    let region = source.convert(bounds, from: self).intersection(source.bounds)
                    _ = source.scrollToVisible(region)
                    let clip = owner.contentView
                    return clip.bounds.intersects(clip.convert(region, from: source))
                default: return true
                }
            } && !visibleRect.isEmpty
        }
    }
}
