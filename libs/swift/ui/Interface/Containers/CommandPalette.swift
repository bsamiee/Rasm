internal import Algorithms
internal import Clocks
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
    public var recentStorage: @MainActor @Sendable () -> UserDefaults = { .standard }
    public var overlay: Overlay? = nil
    public var resultSurface: SurfaceStyle.Tier? = .panel
    public var resultCorners: CornerRadii.Tier = .panel
    public var searchRole: Typography.Role = .title3
    public var topInset: CGFloat? = nil
}

public struct PanelSections<Primary: View, Results: View>: View {
    @Environment(\.theme.spacing) private var defaults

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
        let spacing = containerSpacing ?? defaults.contentPadding
        VStack(alignment: .leading, spacing: sectionSpacing ?? defaults.item) {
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
            let matches = results.matcher.withMatching { _, match in
                results.groups.flatMap { group in
                    group.commands.map { command in
                        let candidate = command.candidate(in: locale)
                        let labels = candidate.emphasized(results.matcher.isEmpty ? nil : match(candidate))
                        return CommandPaletteResults.Match(command: command, route: center.routes[command.id], section: group.title, labels: labels)
                    }
                }
            }
            CommandPaletteResults(scope: results.scope, terms: results.terms, matches: Outline(matches), center: center, configuration: configuration, query: $query, onSelect: onSelect).onExitCommand(
                perform: onDismiss)
        }
    }
}

private struct CommandPaletteResults: View {
    struct Match: Identifiable {
        let command: Command
        let route: CommandCenter.Route?
        let section: LocalizedStringResource
        let labels: (title: Text, subtitle: Text?)

        var id: Command.ID { command.id }
    }

    let scope: Character?
    let terms: String
    let matches: Outline<Match>
    let center: CommandCenter
    let configuration: CommandPaletteConfiguration

    @Binding var query: String

    let onSelect: @MainActor (CommandPaletteChoice) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.theme) private var theme

    @State private var highlightedID: Command.ID?

    @FocusState private var searchFocused: Bool

    var body: some View {
        let eligible = matches.ids.filter(center.canSubmit)
        let activeID = activeHighlight(in: eligible)
        let fittedHeight = configuration.maxHeight?.positiveFinite ?? theme.panels.commandPaletteSize.height
        let scopes = center.groups.compactMap { section in section.scope.prefix.map { prefix in (prefix: prefix, title: section.title) } }.uniqued(on: \.prefix)
        let legend = scopes.isEmpty ? nil : self.legend(scopes)
        let choose = { (id: Command.ID) in onSelect(CommandPaletteChoice(id: id, route: matches[id]?.item.route)) }

        PanelSections {
            searchField(eligible: eligible, choose: choose)
        } results: {
            if matches.ids.isEmpty {
                ContentUnavailableView.search(text: terms).safeAreaBar(edge: .bottom, spacing: 0) { legend }
            } else {
                ListBox(
                    matches, highlighted: $highlightedID, title: { $0.command.presentation.title }, section: { $0.section }, canActivate: { eligible.contains($0.id) },
                    activate: { match in choose(match.id) }
                ) { match, isHighlighted in commandRow(match, isSelected: activeID == match.id, isHighlighted: isHighlighted) }.safeAreaBar(edge: .bottom, spacing: 0) { legend }.fittedScrollHeight(
                    maxHeight: fittedHeight
                ).surface(configuration.resultSurface, in: theme.surfaceShape(configuration.resultCorners))
            }
        }.speaksMatches(matches.ids.count, of: query).onChange(of: query) { highlightedID = eligible.first }.onChange(of: eligible, initial: true) { highlightedID = activeHighlight(in: eligible) }
            .padding(.top, configuration.topInset ?? theme.spacing.xxl)
    }

    private func searchField(eligible: OrderedSet<Command.ID>, choose: @escaping (Command.ID) -> Void) -> some View {
        SearchField(configuration.placeholder, text: $query).textRole(configuration.searchRole).focused($searchFocused).onAppear { searchFocused = true }.onSubmit {
            activeHighlight(in: eligible).map(choose)
        }.onListStep(in: eligible, from: activeHighlight(in: eligible), highlighting: $highlightedID, locale: locale) { id in center.inventory[id]?.presentation.title }
    }

    private func commandRow(_ match: Match, isSelected: Bool, isHighlighted: Bool) -> some View {
        CollectionRow(match.labels.title, subtitle: match.labels.subtitle, isSelected: isSelected, isHighlighted: isHighlighted) {
            match.command.presentation.systemImage.map { symbol in
                SystemSymbol(symbol).resolved.image.foregroundStyle(isSelected ? theme.colors.accent : theme.colors.secondary).frame(minWidth: theme.spacing.lg).accessibilityHidden(true)
            }
        } trailing: {
            center.inventory.shortcuts(running: match.command).first.map { ShortcutBadge($0) }
        }
    }

    private func legend(_ scopes: [(prefix: Character, title: LocalizedStringResource)]) -> some View {
        FlowLayout(spacing: theme.spacing.sm, lineSpacing: theme.spacing.xs) {
            ForEach(scopes, id: \.prefix) { scope in
                let isActive = self.scope == scope.prefix
                Button {
                    query = isActive ? terms : "\(scope.prefix)\(terms)"
                } label: {
                    HStack(spacing: theme.spacing.xs) {
                        Text(verbatim: "\(scope.prefix)").monospaced()
                        Text(scope.title)
                    }.foregroundStyle(isActive ? theme.colors.accent : theme.colors.secondary).contentShape(.rect)
                }.buttonStyle(.plain).focusable(false).accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }.textRole(.caption).padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func activeHighlight(in eligible: OrderedSet<Command.ID>) -> Command.ID? { highlightedID.flatMap { eligible.contains($0) ? $0 : nil } ?? eligible.first }
}

private struct WindowCommandPalette: ViewModifier {
    private struct Admission: Equatable {
        let overlays: ObjectIdentifier
        let center: ObjectIdentifier
        let attachment: UUID?
        let modal: Overlay.Presentation.ID?
        let shortcuts: [Command.ID: [CommandShortcut]]
    }

    private struct Preferences: Equatable {
        let center: ObjectIdentifier
        let recentLimit: Int
        let recentStorage: String?
        let store: ObjectIdentifier
        let hints: ShortcutHintPolicy
    }

    let overlays: OverlayController
    let center: CommandCenter

    @Environment(\.theme) private var theme
    @Environment(WindowAttachment.self) private var attachment: WindowAttachment?
    @Environment(\.commandPaletteConfiguration) private var configuration
    @Environment(\.shortcutHints) private var hints
    @Environment(\.continuousClock) private var clock
    @Environment(\.commandShortcuts) private var shortcuts
    @Environment(\.actionFailureHandler) private var failureHandler

    @State private var dispatch = CommandDispatch()
    @State private var isShown = false

    func body(content: Content) -> some View {
        let isAttached = overlays.isAttached
        let admission = Admission(overlays: ObjectIdentifier(overlays), center: ObjectIdentifier(center), attachment: isShown ? attachment?.id : nil, modal: overlays.modal, shortcuts: shortcuts)
        let store = configuration.recentStorage()
        let preferences = Preferences(
            center: ObjectIdentifier(center), recentLimit: configuration.recentLimit, recentStorage: configuration.recentStorageKey, store: ObjectIdentifier(store), hints: hints)
        let (scale, commandPaletteSize) = (theme.motion.scaleFadeFactor, theme.panels.commandPaletteSize)
        let base = configuration.overlay ?? Overlay(.palette) { $0.transition = { AnyTransition(ScaleTransition(scale, anchor: .top).combined(with: .opacity)) } }
        let palette = Overlay(base) { palette in palette.maxWidth = configuration.maxWidth?.positiveFinite.map(Extent.points) ?? palette.maxWidth ?? .points(commandPaletteSize.width) }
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
                [weak overlays, configuration] in _ = await overlays?.present(palette) { (_: Overlay.Reply<Never>) in ShortcutReference().environment(\.commandPaletteConfiguration, configuration) }
            }
        }.environment(\.commandCenter, center).onChange(of: admission, initial: true) {
            center.onFailure = report
            center.configure(overlays: overlays, shortcuts: admission.shortcuts)
            dispatch.follow(center, in: isShown ? attachment?.window : nil, attachment: admission.attachment)
        }.onChange(of: failureHandler) { center.onFailure = report }.onChange(of: preferences, initial: true) {
            center.configure(recentLimit: preferences.recentLimit, key: preferences.recentStorage, hints: preferences.hints, defaults: store, clock: clock)
        }.onAppear { isShown = true }.onDisappear {
            isShown = false
            dispatch.follow(center, in: nil)
        }
    }

    private var report: @MainActor (any Error) -> Void {
        failureHandler?.value ?? { @MainActor [weak overlays] failure in
            _ = overlays?.presentHUD(LocalizedStringResource.commandFailed, subtitle: "\(failure.localizedDescription)", systemImage: "exclamationmark.circle", tone: .destructive)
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

extension View { func commandPalette(using overlays: OverlayController, commands center: CommandCenter) -> some View { modifier(WindowCommandPalette(overlays: overlays, center: center)) } }
