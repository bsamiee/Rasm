internal import Accessibility
internal import Algorithms
internal import Color
public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import Search
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CommandPaletteConfiguration: Sendable {
    public var shortcuts: [CommandShortcut] = []
    public var referenceShortcuts: [CommandShortcut] = [.key("/")]
    public var placeholder: LocalizedStringResource? = nil
    public var maxWidth: CGFloat? = nil
    public var maxHeight: CGFloat? = nil
    public var recentLimit: Int = 12
    public var recentStorageKey: String? = nil
}

public struct PanelSections<Primary: View, Results: View>: View {
    @Environment(\.theme) private var theme
    private let containerSpacing: CGFloat?
    private let sectionSpacing: CGFloat?
    private let primary: Primary
    private let results: Results?

    public init(containerSpacing: CGFloat? = nil, sectionSpacing: CGFloat? = nil, showsResults: Bool = true, @ContentBuilder primary: () -> Primary, @ContentBuilder results: () -> Results) {
        self.containerSpacing = containerSpacing
        self.sectionSpacing = sectionSpacing
        self.primary = primary()
        self.results = showsResults ? results() : nil
    }

    public var body: some View {
        let spacing = containerSpacing ?? theme.spacing.contentPadding
        VStack(alignment: .leading, spacing: sectionSpacing ?? theme.spacing.item) {
            GlassEffectContainer(spacing: spacing) { primary }.environment(\.surfaceShadowEdges, results == nil ? .all : [.top, .horizontal])
            results.map { results in GlassEffectContainer(spacing: spacing) { results }.environment(\.surfaceShadowEdges, [.bottom, .horizontal]) }
        }
    }
}

private struct WindowCommandPalette: ViewModifier {
    private struct Installation: Equatable {
        let isAttached: Bool
        let recentLimit: Int
        let recentStorage: String?
        let modal: Overlay.Presentation.ID?
        let hints: ShortcutHintPolicy
        let shortcuts: [Command.ID: [CommandShortcut]]
    }

    let overlays: OverlayController
    let center: CommandCenter

    @Environment(\.theme) private var theme
    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.commandPaletteConfiguration) private var configuration
    @Environment(\.shortcutHints) private var hints
    @Environment(\.commandShortcuts) private var shortcuts
    @Environment(\.reportActionFailure) private var reportActionFailure
    @State private var dispatch = CommandDispatch()

    func body(content: Content) -> some View {
        let isAttached = overlays.isAttached
        let installation = Installation(
            isAttached: isAttached, recentLimit: configuration.recentLimit, recentStorage: configuration.recentStorageKey, modal: overlays.modal, hints: hints, shortcuts: shortcuts)
        let (scale, commandPaletteSize) = (theme.motion.scaleFadeFactor, theme.panels.commandPaletteSize)
        let palette = Overlay(.palette) { palette in
            palette.maxWidth = .points(configuration.maxWidth ?? commandPaletteSize.width)
            palette.transition = { AnyTransition(ScaleTransition(scale, anchor: .top).combined(with: .opacity)) }
        }

        center.onFailure =
            reportActionFailure ?? { [weak overlays] error in
                overlays?.presentHUD(LocalizedStringResource.commandFailed, subtitle: "\(error.localizedDescription)", systemImage: "exclamationmark.circle", tone: .destructive)
            }

        return content.commands(LocalizedStringResource.commands) {
            Command(.palette, LocalizedStringResource.commandPalette, systemImage: "command", shortcuts: configuration.shortcuts, isEnabled: isAttached, recordsRecent: false) {
                [weak center, weak overlays, configuration] in
                let chosen: Command.ID? = await overlays?.present(palette) { choose in
                    center.map { CommandPaletteView(center: $0, configuration: configuration, onSelect: { choose($0) }, onDismiss: { choose.presentation.dismiss() }) }
                }
                switch (chosen, center) {
                case (let id?, let center?): center.submit(id)
                case (nil, _), (_, nil): break
                }
            }
        }.commands(LocalizedStringResource.help, placement: .after(.help)) {
            Command(.shortcuts, LocalizedStringResource.keyboardShortcuts, systemImage: "keyboard", shortcuts: configuration.referenceShortcuts, isEnabled: isAttached, recordsRecent: false) {
                [weak overlays] in _ = await overlays?.present(palette) { (_: Overlay.Reply<Never>) in ShortcutReference() }
            }
        }.environment(\.commandCenter, center).onChange(of: windowObserver.map(ObjectIdentifier.init), initial: true) { dispatch.attach(to: windowObserver?.window, center: center) }.onChange(
            of: installation, initial: true
        ) { [overlays] in
            center.configure(overlays: overlays, recentLimit: installation.recentLimit, storage: installation.recentStorage, hints: installation.hints, shortcuts: installation.shortcuts)
            center.rebuild()
        }.onAppear { dispatch.setMounted(true, center: center) }.onDisappear { dispatch.setMounted(false, center: center) }
    }
}

struct CommandPaletteView: View {
    let center: CommandCenter
    let configuration: CommandPaletteConfiguration
    let onSelect: @MainActor (Command.ID) -> Void
    let onDismiss: @MainActor () -> Void

    @Environment(\.locale) private var locale
    @State private var query = ""

    var body: some View {
        CommandPaletteResults(
            results: center.inventory.results(for: query, in: center.groups, recent: center.recent, recentLimit: configuration.recentLimit, locale: locale) { $0.id != .palette }, center: center,
            configuration: configuration, query: $query, onSelect: onSelect
        ).onExitCommand(perform: onDismiss)
    }
}

private struct CommandPaletteResults: View {
    let results: (scope: Character?, terms: String, groups: [(title: LocalizedStringResource, commands: [Command])])
    let center: CommandCenter
    let configuration: CommandPaletteConfiguration
    @Binding var query: String
    let onSelect: @MainActor (Command.ID) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme
    @State private var highlightedID: Command.ID?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let matches = OrderedDictionary(
            results.groups.lazy.flatMap { group in group.commands.lazy.map { command in (command.id, (command: command, title: group.title)) } }, uniquingKeysWith: { first, _ in first })
        let eligible = matches.keys.filter(center.canSubmit)
        let activeID = activeHighlight(in: eligible)
        let fittedHeight = configuration.maxHeight ?? theme.panels.commandPaletteSize.height
        let matcher = SearchMatcher(results.terms, locale: locale)
        let scopes = center.groups.compactMap { section in section.scope.prefix.map { prefix in (prefix: prefix, title: section.title) } }.uniqued(on: \.prefix)
        let legend = scopes.isEmpty ? nil : self.legend(scopes)

        PanelSections {
            searchField(eligible: eligible)
        } results: {
            switch matches.isEmpty {
            case true: ContentUnavailableView.search(text: results.terms).safeAreaBar(edge: .bottom, spacing: 0) { legend }
            case false:
                ListBox(
                    Outline(matches.values.map(\.command)), highlighted: $highlightedID, title: { $0.presentation.title }, section: { matches[$0.id]?.title },
                    canActivate: { eligible.contains($0.id) }, activate: { command in onSelect(command.id) }
                ) { command, isHighlighted in commandRow(command, matcher: matcher, isSelected: activeID == command.id, isHighlighted: isHighlighted) }.safeAreaBar(edge: .bottom, spacing: 0) {
                    legend
                }.fittedScrollHeight(maxHeight: fittedHeight).surface(.panel, in: theme.surfaceShape(.panel))
            }
        }.speaksMatches(matches.count, of: query).onChange(of: query) { highlightedID = eligible.first }.onChange(of: eligible, initial: true) { highlightedID = activeHighlight(in: eligible) }
            .padding(.top, theme.spacing.xxl)
    }

    private func legend(_ scopes: [(prefix: Character, title: LocalizedStringResource)]) -> some View {
        FlowLayout(spacing: theme.spacing.sm, lineSpacing: theme.spacing.xs) {
            ForEach(scopes, id: \.prefix) { scope in
                let isActive = results.scope == scope.prefix
                Button {
                    query = isActive ? results.terms : "\(scope.prefix)\(results.terms)"
                } label: {
                    HStack(spacing: theme.spacing.xs) {
                        Text(verbatim: "\(scope.prefix)").monospaced()
                        Text(scope.title)
                    }.foregroundStyle(isActive ? theme.colors.accent : theme.colors.secondary).contentShape(.rect)
                }.buttonStyle(.plain).focusable(false).accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }.textRole(.caption).padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func commandRow(_ command: Command, matcher: SearchMatcher, isSelected: Bool, isHighlighted: Bool) -> some View {
        let presentation = command.presentation
        let (title, subtitle) = matcher.emphasized(command.candidate(in: locale))
        return CollectionRow(title, subtitle: subtitle, isSelected: isSelected, isHighlighted: isHighlighted) {
            presentation.systemImage.map { symbol in
                Image(systemName: symbol).foregroundStyle(isSelected ? theme.colors.accent : theme.colors.secondary).frame(minWidth: theme.spacing.lg).accessibilityHidden(true)
            }
        } trailing: {
            center.inventory.shortcuts(running: command).first.map { ShortcutBadge($0) }
        }
    }

    private func activeHighlight(in eligible: OrderedSet<Command.ID>) -> Command.ID? { highlightedID.flatMap(eligible.firstIndex(of:)).map { eligible[$0] } ?? eligible.first }

    private func searchField(eligible: OrderedSet<Command.ID>) -> some View {
        SearchField(configuration.placeholder, text: $query).textRole(.title3).focused($searchFocused).onAppear { searchFocused = true }.onSubmit {
            switch activeHighlight(in: eligible) {
            case let id? where center.canSubmit(id): onSelect(id)
            default: break
            }
        }.onListStep { offset in
            let next = RovingFocus.step(in: eligible, current: activeHighlight(in: eligible), offset: offset)
            highlightedID = next ?? highlightedID
            next.flatMap { id in eligible.firstIndex(of: id).flatMap { index in center.inventory[id].map { (index, $0.presentation.title) } } }.map { index, title in
                AccessibilityNotification.Announcement(highlighting: title, at: index, of: eligible.count)
            }?.post()
            return next != nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var commandPaletteConfiguration = CommandPaletteConfiguration() }

extension AccessibilityNotification.Announcement {
    init(highlighting title: LocalizedStringResource, at index: Int, of count: Int) {
        var text = AttributedString(localized: "\(String(localized: title)), \(index + 1) of \(count)", bundle: .module)
        text.accessibilitySpeechAnnouncementPriority = .high
        self.init(text)
    }
}

extension AttributedString {
    init(_ text: String, emphasizing ranges: [Range<String.Index>]) {
        let (end, emphasized) = ranges.reduce((text.startIndex, Self())) { partial, range in
            var match = Self(text[range])
            match.inlinePresentationIntent = .stronglyEmphasized
            return (range.upperBound, partial.1 + Self(text[partial.0..<range.lowerBound]) + match)
        }
        self = emphasized + Self(text[end...])
    }
}

extension SearchMatcher {
    func emphasized(_ candidate: SearchableCandidate) -> (title: Text, subtitle: Text?) {
        let found = isEmpty ? nil : match(candidate)
        return (Text(AttributedString(candidate.title, emphasizing: found?.title ?? [])), candidate.subtitle.map { Text(AttributedString($0, emphasizing: found?.subtitle ?? [])) })
    }
}

extension View { func commandPalette(using overlays: OverlayController, commands center: CommandCenter) -> some View { modifier(WindowCommandPalette(overlays: overlays, center: center)) } }
