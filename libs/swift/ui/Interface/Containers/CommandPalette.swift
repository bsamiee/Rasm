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

struct CommandPaletteChoice: Sendable {
    let id: Command.ID
    let route: CommandCenter.Route?
}

struct CommandPaletteView: View {
    let center: CommandCenter
    let configuration: CommandPaletteConfiguration
    let onSelect: @MainActor (CommandPaletteChoice) -> Void
    let onDismiss: @MainActor () -> Void

    @Environment(\.overlayPresentation) private var presentation

    @State private var query = ""

    var body: some View {
        SearchLocaleReader { locale in
            let results = center.inventory.results(for: query, in: center.groups, recent: center.recents.ids, recentLimit: center.recentLimit, locale: locale) { command in
                command.id != .palette && center.uncovers(command.id, dismissing: presentation)
            }
            CommandPaletteResults(
                results: results, labels: results.matcher.labels(of: results.groups.lazy.flatMap(\.commands), in: locale), center: center, configuration: configuration, query: $query,
                onSelect: onSelect
            ).onExitCommand(perform: onDismiss)
        }
    }
}

private struct CommandPaletteResults: View {
    let results: (scope: Character?, matcher: SearchMatcher, terms: String, groups: [(title: LocalizedStringResource, commands: [Command])])
    let labels: [Command.ID: (title: Text, subtitle: Text?)]
    let center: CommandCenter
    let configuration: CommandPaletteConfiguration

    @Binding var query: String

    let onSelect: @MainActor (CommandPaletteChoice) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme

    @State private var highlightedID: Command.ID?

    @FocusState private var searchFocused: Bool

    var body: some View {
        let matches = OrderedDictionary(
            results.groups.lazy.flatMap { group in group.commands.lazy.map { command in (command.id, (command: command, title: group.title, route: center.routes[command.id])) } },
            uniquingKeysWith: { first, _ in first })
        let eligible = matches.keys.filter(center.canSubmit)
        let activeID = activeHighlight(in: eligible)
        let fittedHeight = configuration.maxHeight ?? theme.panels.commandPaletteSize.height
        let scopes = center.groups.compactMap { section in section.scope.prefix.map { prefix in (prefix: prefix, title: section.title) } }.uniqued(on: \.prefix)
        let legend = scopes.isEmpty ? nil : self.legend(scopes)
        let choose = { (id: Command.ID) in onSelect(CommandPaletteChoice(id: id, route: matches[id]?.route)) }

        PanelSections {
            searchField(eligible: eligible, choose: choose)
        } results: {
            matches.isEmpty ? ContentUnavailableView.search(text: results.terms).safeAreaBar(edge: .bottom, spacing: 0) { legend } : nil
            matches.isEmpty
                ? nil
                : ListBox(
                    Outline(matches.values.map(\.command)), highlighted: $highlightedID, title: { $0.presentation.title }, section: { matches[$0.id]?.title },
                    canActivate: { eligible.contains($0.id) }, activate: { command in choose(command.id) }
                ) { command, isHighlighted in commandRow(command, isSelected: activeID == command.id, isHighlighted: isHighlighted) }.safeAreaBar(edge: .bottom, spacing: 0) { legend }
                    .fittedScrollHeight(maxHeight: fittedHeight).surface(.panel, in: theme.surfaceShape(.panel))
        }.speaksMatches(matches.count, of: query).onChange(of: query) { highlightedID = eligible.first }.onChange(of: eligible, initial: true) { highlightedID = activeHighlight(in: eligible) }
            .padding(.top, theme.spacing.xxl)
    }

    private func searchField(eligible: OrderedSet<Command.ID>, choose: @escaping (Command.ID) -> Void) -> some View {
        SearchField(configuration.placeholder, text: $query).textRole(.title3).focused($searchFocused).onAppear { searchFocused = true }.onSubmit { activeHighlight(in: eligible).map(choose) }
            .onListStep(in: eligible, from: activeHighlight(in: eligible), highlighting: $highlightedID, locale: locale) { id in center.inventory[id]?.presentation.title }
    }

    private func commandRow(_ command: Command, isSelected: Bool, isHighlighted: Bool) -> some View {
        let presentation = command.presentation
        let (title, subtitle) = labels[command.id] ?? (Text(presentation.title), presentation.subtitle.map { Text($0) })
        return CollectionRow(title, subtitle: subtitle, isSelected: isSelected, isHighlighted: isHighlighted) {
            presentation.systemImage.map { symbol in
                Image(systemName: symbol).foregroundStyle(isSelected ? theme.colors.accent : theme.colors.secondary).frame(minWidth: theme.spacing.lg).accessibilityHidden(true)
            }
        } trailing: {
            center.inventory.shortcuts(running: command).first.map { ShortcutBadge($0) }
        }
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

    private func activeHighlight(in eligible: OrderedSet<Command.ID>) -> Command.ID? { highlightedID.flatMap(eligible.firstIndex(of:)).map { eligible[$0] } ?? eligible.first }
}

private struct WindowCommandPalette: ViewModifier {
    private struct Admission: Equatable {
        let overlays: ObjectIdentifier
        let center: ObjectIdentifier
        let isAttached: Bool
        let modal: Overlay.Presentation.ID?
        let shortcuts: [Command.ID: [CommandShortcut]]
        let failureHandler: Reference<@MainActor (any Error) -> Void>?
    }

    private struct Preferences: Equatable {
        let center: ObjectIdentifier
        let recentLimit: Int
        let recentStorage: String?
        let hints: ShortcutHintPolicy
    }

    let overlays: OverlayController
    let center: CommandCenter

    @Environment(\.theme) private var theme
    @Environment(WindowAttachment.self) private var attachment: WindowAttachment?
    @Environment(\.commandPaletteConfiguration) private var configuration
    @Environment(\.shortcutHints) private var hints
    @Environment(\.commandShortcuts) private var shortcuts
    @Environment(\.actionFailureHandler) private var failureHandler

    @State private var dispatch = CommandDispatch()
    @State private var isShown = false

    func body(content: Content) -> some View {
        let isAttached = overlays.isAttached
        let admission = Admission(
            overlays: ObjectIdentifier(overlays), center: ObjectIdentifier(center), isAttached: isAttached, modal: overlays.modal, shortcuts: shortcuts, failureHandler: failureHandler)
        let preferences = Preferences(center: ObjectIdentifier(center), recentLimit: configuration.recentLimit, recentStorage: configuration.recentStorageKey, hints: hints)
        let (scale, commandPaletteSize) = (theme.motion.scaleFadeFactor, theme.panels.commandPaletteSize)
        let palette = Overlay(.palette) { palette in
            palette.maxWidth = .points(configuration.maxWidth ?? commandPaletteSize.width)
            palette.transition = { AnyTransition(ScaleTransition(scale, anchor: .top).combined(with: .opacity)) }
        }
        return content.commands(LocalizedStringResource.commands) {
            Command(.palette, LocalizedStringResource.commandPalette, systemImage: "command", shortcuts: configuration.shortcuts, isEnabled: isAttached, recordsRecent: false) {
                [weak center, weak overlays, configuration] in
                let chosen: CommandPaletteChoice? = await overlays?.present(palette) { choose in
                    center.map { CommandPaletteView(center: $0, configuration: configuration, onSelect: { choose($0) }, onDismiss: { choose.presentation.dismiss() }) }
                }
                switch chosen {
                case let chosen?: center?.run(chosen.id, along: chosen.route)
                case nil: ()
                }
            }
        }.commands(LocalizedStringResource.help, placement: .after(.help)) {
            Command(.shortcuts, LocalizedStringResource.keyboardShortcuts, systemImage: "keyboard", shortcuts: configuration.referenceShortcuts, isEnabled: isAttached, recordsRecent: false) {
                [weak overlays] in _ = await overlays?.present(palette) { (_: Overlay.Reply<Never>) in ShortcutReference() }
            }
        }.environment(\.commandCenter, center).onChange(of: admission, initial: true) { [overlays, failureHandler] in
            center.configure(overlays: overlays, shortcuts: admission.shortcuts) { [weak overlays] failure in
                let report =
                    failureHandler?.value ?? { [weak overlays] failure in
                        overlays?.presentHUD(LocalizedStringResource.commandFailed, subtitle: "\(failure.localizedDescription)", systemImage: "exclamationmark.circle", tone: .destructive)
                    }
                report(failure)
            }
        }.onChange(of: preferences, initial: true) { center.configure(recentLimit: preferences.recentLimit, key: preferences.recentStorage, hints: preferences.hints) }.onChange(
            of: isShown ? attachment?.id : nil, initial: true
        ) { dispatch.follow(center, in: isShown ? attachment?.window : nil) }.onChange(of: ObjectIdentifier(center)) { dispatch.follow(center, in: isShown ? attachment?.window : nil) }.onAppear {
            isShown = true
        }.onDisappear {
            isShown = false
            dispatch.follow(center, in: nil)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var commandPaletteConfiguration = CommandPaletteConfiguration() }

extension AttributedString {
    init(_ text: String, emphasizing ranges: [Range<String.Index>]) {
        self.init(text)
        self[RangeSet(ranges.compactMap { Range<AttributedString.Index>($0, in: self) })].inlinePresentationIntent = .stronglyEmphasized
    }
}

extension SearchableCandidate {
    func emphasized(_ match: SearchMatcher.Match?) -> (title: Text, subtitle: Text?) {
        (Text(AttributedString(title, emphasizing: match?.title ?? [])), subtitle.map { Text(AttributedString($0, emphasizing: match?.subtitle ?? [])) })
    }
}

extension SearchMatcher {
    fileprivate func labels(of commands: some Sequence<Command>, in locale: Locale) -> [Command.ID: (title: Text, subtitle: Text?)] {
        withMatching { _, match in
            Dictionary(
                commands.map { command in
                    let candidate = command.candidate(in: locale)
                    return (command.id, candidate.emphasized(isEmpty ? nil : match(candidate)))
                }, uniquingKeysWith: { first, _ in first })
        }
    }
}

extension View { func commandPalette(using overlays: OverlayController, commands center: CommandCenter) -> some View { modifier(WindowCommandPalette(overlays: overlays, center: center)) } }
