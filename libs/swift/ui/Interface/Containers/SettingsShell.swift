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

private struct SettingsReveal: Equatable, Sendable {
    let location: SettingsLocation
    let revision = UUID()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues { @Entry fileprivate var settingsPane: SettingsPane? }

extension EnvironmentValues {
    @Entry public var settingsQuery = ""
    @Entry fileprivate var settingsReveal: SettingsReveal?

    public var settingsTarget: String? { settingsReveal?.location.row }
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

    public init(selection: Binding<Selection>?, sidebarWidth: CGFloat = 220, isSearchable: Bool = true, @ContentBuilder content: () -> Content) {
        self.selection = selection
        self.sidebarWidth = sidebarWidth.isFinite && sidebarWidth > 0 ? sidebarWidth : 220
        self.isSearchable = isSearchable
        self.content = content()
    }

    public init(sidebarWidth: CGFloat = 220, isSearchable: Bool = true, @ContentBuilder content: () -> Content) where Selection == String {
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
            }.onChange(of: catalog, initial: true) {
                base = root
                routes.retainRoutes(above: root, admitting: catalog.contains)
            }.onChange(of: requested) { _, id in
                switch id {
                case let id? where id != activeID: visit(SettingsLocation(pane: id), from: activeID)
                default: break
                }
            }.onChange(of: activeID) { previous, id in
                switch requested {
                case let current? where current == previous: recordSelection(id)
                default: break
                }
            }
        }
    }

    private func historyButton(_ direction: NavigationDirection, symbol: String, title: LocalizedStringResource) -> some View {
        Button {
            let moved = routes.step(direction)
            reveal = moved ? nil : reveal
            recordSelection(moved ? routes.plan.path.last ?? base : nil)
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
        let arrived = current == location.pane || routes.push(location.pane)
        reveal = arrived ? location.row.map { _ in SettingsReveal(location: location) } : reveal
        recordSelection(arrived ? location.pane : nil)
    }

    private func recordSelection(_ id: SettingsPane.ID?) {
        switch (selection, id?.base as? Selection) {
        case (let binding?, let value?) where binding.wrappedValue != value: binding.wrappedValue = value
        default: break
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
        let current = matcher.isEmpty || reveal?.location.pane != activeID ? currentPane : reveal?.location ?? currentPane
        let highlightedID = highlighted.flatMap { ids.contains($0) ? $0 : nil }
        let fallback = (matcher.isEmpty ? current.flatMap { ids.contains($0) ? $0 : nil } : nil) ?? ids.first

        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            isSearchable
                ? FieldControl(.search, mode: .search($query, onSubmit: { (highlightedID ?? fallback).map { visit($0, from: activeID) } }), chrome: .glass).onKeyPress(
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
                results, selection: .activation(selected: Set(current.map { [$0] } ?? [])), visibleItems: visible, highlightedID: $highlighted, sectionsByItem: resultSections,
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
        let target = navigation?.isCurrent() == true && metadata?.id == reveal?.location.pane ? reveal : nil
        let page = item?.1.environment(\.settingsQuery, query).environment(\.settingsReveal, target)

        return ScrollViewReader { viewport in
            Group {
                switch metadata?.presentation {
                case .scrolling: ScrollView { page.padding(theme.spacing.xl).frame(maxWidth: .infinity, alignment: .topLeading) }.scrollBounceBehavior(.basedOnSize)
                case .native, nil: page
                }
            }.onChange(of: target, initial: true) { target?.location.row.map { viewport.scrollTo($0, anchor: .center) } }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(theme.colors.canvas).navigationTitle(metadata.map { pane in Text(pane.title) } ?? Text(""))
            .navigationSubtitle(metadata?.subtitle.map { Text($0) } ?? Text(""))
    }
}

private struct SettingsTargetModifier: ViewModifier {
    let id: String

    @Environment(\.settingsReveal) private var reveal
    @FocusState private var isFocused: Bool
    @AccessibilityFocusState private var hasAccessibilityFocus: Bool

    func body(content: Content) -> some View {
        content.id(id).focused($isFocused).accessibilityFocused($hasAccessibilityFocus).onChange(of: reveal, initial: true) { _, destination in
            switch destination?.location.row {
            case let row? where row == id:
                isFocused = true
                hasAccessibilityFocus = true
            default: break
            }
        }
    }
}
