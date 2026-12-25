internal import Algorithms
internal import Color
internal import Foundation
internal import OrderedCollections
internal import Search
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ShortcutListing: Identifiable {
    let command: Command
    let section: LocalizedStringResource
    let sectionOffset: Int
    let taken: [(shortcut: String, owner: LocalizedStringResource)]
    let candidate: SearchableCandidate

    var id: CommandID { command.id }
}

public struct ShortcutReference: View {
    private let columnWidth: CGFloat?

    @Environment(\.commandCenter) private var center
    @Environment(\.locale) private var locale
    @Environment(\.overlayPresentation) private var overlay
    @Environment(\.theme) private var theme
    @State private var query = ""
    @FocusState private var isSearching: Bool

    public init(columnWidth: CGFloat? = nil) { self.columnWidth = columnWidth }

    public var body: some View {
        let matcher = SearchMatcher(query, locale: locale)
        let listed = (center?.shortcutListings(in: locale) ?? []).filter { listing in matcher.isEmpty || matcher.match(listing.candidate) != nil }
        let sections = OrderedDictionary(grouping: listed, by: \.sectionOffset)
        let column = GridItem(.adaptive(minimum: columnWidth ?? theme.panels.popoverMinWidth), spacing: theme.spacing.lg, alignment: .topLeading)
        PanelSections {
            SearchField(text: $query).textRole(.title3).focused($isSearching).onAppear { isSearching = true }
        } results: {
            switch listed.first {
            case nil: ContentUnavailableView.search(text: query)
            case .some:
                ScrollView {
                    LazyVGrid(columns: [column], alignment: .leading, spacing: theme.spacing.lg) {
                        ForEach(sections.keys, id: \.self) { offset in section(sections[offset] ?? [], matcher: matcher) }
                    }.padding(theme.spacing.contentPadding)
                }.concentricScrollIndicators().scrollBounceBehavior(.basedOnSize).fittedScrollHeight(maxHeight: overlay == nil ? nil : theme.panels.commandPaletteSize.height).surface(
                    .panel, in: theme.surfaceShape(.panel))
            }
        }.speaksMatches(listed.count, of: query).onExitCommand(perform: overlay.map { overlay in { overlay.dismiss() } })
    }

    private func section(_ listings: [ShortcutListing], matcher: SearchMatcher) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
            listings.first.map { first in
                Text(first.section).textRole(.headline).foregroundStyle(theme.colors.primary).padding(.horizontal, theme.spacing.sm).accessibilityAddTraits(.isHeader)
            }
            ForEach(listings) { listing in row(listing, matcher: matcher) }
        }
    }

    private func row(_ listing: ShortcutListing, matcher: SearchMatcher) -> some View {
        let (title, subtitle) = matcher.emphasized(listing.candidate)
        return VStack(alignment: .leading, spacing: 0) {
            CollectionRow(title, subtitle: subtitle) {
                listing.command.systemImage.map { symbol in
                    Image(systemName: symbol).foregroundStyle(theme.colors.secondary).frame(minWidth: theme.spacing.lg).accessibilityHidden(true)
                }
            } trailing: {
                ForEach(listing.command.shortcuts, id: \.self) { shortcut in ShortcutBadge(shortcut) }
            }
            ForEach(listing.taken, id: \.shortcut) { taken in
                Text("\(taken.shortcut) runs “\(Text(taken.owner))”", bundle: .module).textRole(.caption).foregroundStyle(theme.colors.warning).padding(.horizontal, theme.spacing.sm)
            }
        }.accessibilityElement(children: .combine)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CommandID { public static let shortcuts: Self = "interface.commands.shortcuts" }

extension Command {
    func candidate(in locale: Locale, keywords added: [String] = []) -> SearchableCandidate {
        SearchableCandidate(title: presentation.title.resolved(in: locale), keywords: presentation.keywords + added, subtitle: presentation.subtitle?.resolved(in: locale))
    }
}

extension CommandCenter {
    fileprivate func shortcutListings(in locale: Locale) -> [ShortcutListing] {
        let centers = sequence(first: self, next: \.parent)
        let sections = centers.flatMap { center in center.sections.map { section in (center: center, section: section) } }
        return sections.enumerated().flatMap { offset, entry in
            entry.section.commands.compactMap { command in entry.center.shortcutListing(of: command, under: entry.section.title, at: offset, in: locale) }
        }.uniqued(on: \.id)
    }

    private func shortcutListing(of command: Command, under section: LocalizedStringResource, at offset: Int, in locale: Locale) -> ShortcutListing? {
        let taken = collisions.filter { collision in collision.blocked == command.id }.compactMap { collision in
            inventory[collision.command].map { owner in (shortcut: ShortcutDisplayFormatter.format(collision.shortcut), owner: owner.title) }
        }
        let printed = command.shortcuts.map { shortcut in ShortcutDisplayFormatter.format(shortcut) } + taken.map(\.shortcut)
        return printed.isEmpty
            ? nil : ShortcutListing(command: command, section: section, sectionOffset: offset, taken: taken, candidate: command.candidate(in: locale, keywords: printed))
    }
}
