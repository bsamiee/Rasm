internal import Algorithms
internal import Color
internal import Concurrency
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Search
public import SwiftUI
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShortcutReference: View {
    private let columnWidth: CGFloat?

    @Environment(\.commandCenter) private var center
    @Environment(\.overlayPresentation) private var overlay
    @State private var layout: KeyboardLayout?

    public init(columnWidth: CGFloat? = nil) { self.columnWidth = columnWidth }

    public var body: some View {
        SearchLocaleReader { locale in ShortcutResults(columnWidth: columnWidth, listings: center?.shortcutListings(in: locale, on: layout, beneath: overlay) ?? []) }.task {
            await KeyboardLayout.inputSourceChanges(from: .asciiCapable).forEach { layout = $0 }
        }
    }
}

private struct ShortcutResults: View {
    let columnWidth: CGFloat?
    let listings: [ShortcutListing]

    @Environment(\.locale) private var locale
    @Environment(\.searchMatching) private var matching
    @Environment(\.theme) private var theme
    @Environment(\.commandPaletteConfiguration) private var configuration
    @Environment(\.overlayPresentation) private var overlay
    @State private var query = ""
    @FocusState private var isSearching: Bool

    var body: some View {
        let matcher = SearchMatcher(query, locale: locale, matching: matching)
        let listed: [(listing: ShortcutListing, match: SearchMatcher.Match?)] =
            matcher.isEmpty ? listings.map { (listing: $0, match: nil) } : matcher.withMatching { _, match in listings.compactMap { listing in match(listing.candidate).map { (listing, $0) } } }
        let sections = OrderedDictionary(grouping: listed) { $0.listing.sectionOffset }
        let column = GridItem(.adaptive(minimum: columnWidth ?? theme.panels.popoverMinWidth), spacing: theme.spacing.lg, alignment: .topLeading)
        PanelSections {
            SearchField(text: $query).textRole(configuration.searchRole).focused($isSearching).onAppear { isSearching = true }
        } results: {
            switch listed.first {
            case nil: ContentUnavailableView.search(text: query)
            case .some:
                ScrollView {
                    LazyVGrid(columns: [column], alignment: .leading, spacing: theme.spacing.lg) { ForEach(sections.keys, id: \.self) { offset in section(sections[offset] ?? []) } }.padding(
                        theme.spacing.contentPadding)
                }.concentricScrollIndicators().scrollBounceBehavior(.basedOnSize).fittedScrollHeight(
                    maxHeight: overlay == nil ? nil : configuration.maxHeight?.positiveFinite ?? theme.panels.commandPaletteSize.height
                ).surface(configuration.resultSurface, in: theme.surfaceShape(configuration.resultCorners))
            }
        }.speaksMatches(listed.count, of: query).onExitCommand(perform: overlay.map { overlay in { overlay.dismiss() } })
    }

    private func section(_ entries: [(listing: ShortcutListing, match: SearchMatcher.Match?)]) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            entries.first.map { first in Text(first.listing.section).textRole(.headline).foregroundStyle(theme.colors.primary).padding(.horizontal, theme.spacing.sm).accessibilityAddTraits(.isHeader)
            }
            ForEach(entries, id: \.listing.id) { listing, match in row(listing, match: match) }
        }
    }

    private func row(_ listing: ShortcutListing, match: SearchMatcher.Match?) -> some View {
        let (title, subtitle) = listing.candidate.emphasized(match)
        return VStack(alignment: .leading, spacing: 0) {
            CollectionRow(title, subtitle: subtitle, icon: listing.command.icon, trailing: { ForEach(listing.shortcuts, id: \.offset) { shortcut in ShortcutBadge(shortcut.legends) } })
            ForEach(listing.taken, id: \.offset) { taken in
                Text("\(taken.printed) runs “\(Text(taken.owner))”", bundle: .module).textRole(.caption).foregroundStyle(theme.colors.warning).padding(.horizontal, theme.spacing.sm)
            }
        }.accessibilityElement(children: .combine)
    }
}

private struct ShortcutListing: Identifiable {
    let command: Command
    let section: LocalizedStringResource
    let sectionOffset: Int
    let shortcuts: [(offset: Int, legends: [String])]
    let taken: [(offset: Int, printed: String, owner: LocalizedStringResource)]
    let candidate: SearchableCandidate

    var id: Command.ID { command.id }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Tagged<Command, String> { public static var shortcuts: Self { "interface.commands.shortcuts" } }

extension Command {
    func candidate(in locale: Locale, keywords added: [String] = []) -> SearchableCandidate {
        SearchableCandidate(title: presentation.title.resolved(in: locale), keywords: presentation.keywords + added, subtitle: presentation.subtitle?.resolved(in: locale))
    }
}

extension CommandCenter {
    fileprivate func shortcutListings(in locale: Locale, on layout: KeyboardLayout?, beneath presentation: Overlay.Presentation?) -> [ShortcutListing] {
        let reachable = lineage(dismissing: presentation)
        return reachable.flatMap { center in center.groups.map { group in (center: center, group: group) } }.enumerated().flatMap { offset, entry in
            let inventory = entry.center.inventory
            let ahead = reachable.prefix { $0 !== entry.center }
            return entry.group.ids.lazy.filter { id in entry.center.uncovers(id, dismissing: presentation) && !ahead.contains { $0.routes[id] != nil } }.compactMap { inventory[$0] }.compactMap {
                command -> ShortcutListing? in
                let (available, blocked) = command.shortcuts.enumerated().compactMap { offset, shortcut in
                    let owner = ahead.firstNonNil { $0.inventory.command(runBy: shortcut) } ?? inventory.command(runBy: shortcut)
                    return owner.map { (offset: offset, display: ShortcutDisplayFormatter.display(shortcut, on: layout), owner: $0.id == command.id ? nil : $0.title) }
                }.partitioned { $0.owner != nil }
                let shortcuts = available.map { (offset: $0.offset, legends: $0.display.legends) }
                let taken = blocked.compactMap { entry in entry.owner.map { (offset: entry.offset, printed: entry.display.printed, owner: $0) } }
                let printed = available.map(\.display.printed) + taken.map(\.printed)
                return printed.isEmpty
                    ? nil
                    : ShortcutListing(
                        command: command, section: entry.group.title, sectionOffset: offset, shortcuts: shortcuts, taken: taken, candidate: command.candidate(in: locale, keywords: printed))
            }
        }.uniqued(on: \.id)
    }
}
