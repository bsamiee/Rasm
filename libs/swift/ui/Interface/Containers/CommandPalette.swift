public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct CommandPaletteConfiguration: Sendable {
    public var shortcut: KeyboardShortcut?
    public var placeholder: LocalizedStringResource?
    public var maxWidth: CGFloat
    public var maxHeight: CGFloat
    public var recentLimit: Int
    public var recentStorageKey: String?
    public var onFailure: (@MainActor @Sendable (any Error) -> Void)? { didSet { failureRevision = onFailure.map { _ in UUID() } } }
    fileprivate private(set) var failureRevision: UUID?

    public init(
        shortcut: KeyboardShortcut? = KeyboardShortcut("p", modifiers: [.command, .shift]), placeholder: LocalizedStringResource? = nil,
        maxWidth: CGFloat = PanelMetrics.standard.commandPaletteMaxWidth, maxHeight: CGFloat = PanelMetrics.standard.commandPaletteMaxHeight, recentLimit: Int = 12, recentStorageKey: String? = nil,
        onFailure: (@MainActor @Sendable (any Error) -> Void)? = nil
    ) {
        self.shortcut = shortcut
        self.placeholder = placeholder
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.recentLimit = recentLimit
        self.recentStorageKey = recentStorageKey
        self.onFailure = onFailure
        failureRevision = onFailure.map { _ in UUID() }
    }
}

extension EnvironmentValues { @Entry public var commandPaletteConfiguration = CommandPaletteConfiguration() }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Command.Presentation {
    @MainActor var shortcutLabel: String? {
        let physical = physicalShortcut ?? physicalAliases.first
        return shortcut.map { ShortcutDisplayFormatter.format($0) } ?? physical.map { ShortcutDisplayFormatter.format($0) }
    }
}

extension View { func commandPalette(using overlays: OverlayController?, commands center: CommandCenter) -> some View { modifier(WindowCommandPalette(overlays: overlays, center: center)) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct WindowCommandPalette: ViewModifier {
    private struct Installation: Equatable {
        let mount: UUID?
        let recentLimit: Int
        let recentStorage: String?
        let failureRevision: UUID?
    }

    let overlays: OverlayController?
    let center: CommandCenter

    @Environment(\.theme) private var theme
    @Environment(\.commandPaletteConfiguration) private var configuration
    @State private var dispatch = CommandDispatch()

    func body(content: Content) -> some View {
        let mount = overlays?.mountID
        let installation = Installation(mount: mount, recentLimit: configuration.recentLimit, recentStorage: configuration.recentStorageKey, failureRevision: configuration.failureRevision)
        let fallbackWidth = theme.panels.commandPaletteMaxWidth
        let scaleFadeFactor = theme.motion.scaleFadeFactor

        return content.commands(LocalizedStringResource("Commands", bundle: .module)) {
            Command(.palette, LocalizedStringResource("Command Palette", bundle: .module), systemImage: "command", shortcut: configuration.shortcut, isEnabled: mount != nil, recordsRecent: false) {
                [weak center, weak overlays, configuration, fallbackWidth, scaleFadeFactor] in
                switch (center, overlays, mount) {
                case (let center?, let overlays?, let mount?) where overlays.mountID == mount:
                    let width = configuration.maxWidth.isFinite && configuration.maxWidth > 0 ? configuration.maxWidth : fallbackWidth
                    let descriptor = OverlayDescriptor<Void>(
                        lane: .commandPalette, layout: OverlayLayout(placement: .top, maxWidth: width), interaction: .modal(), transition: .scaleFade(scale: scaleFadeFactor, anchor: .top))
                    _ = try await overlays.presentValue(descriptor) { handle in
                        CommandPaletteView(
                            center: center, configuration: configuration,
                            onSelect: { id in
                                let accepted = center.submit(id) {
                                    switch try await handle.waitUntilFinished() {
                                    case .completed: break
                                    case .ended: throw CancellationError()
                                    }
                                }
                                (accepted ? handle : nil)?.complete(())
                            }, onDismiss: handle.dismiss)
                    }
                default: break
                }
            }
        }.environment(\.commandCenter, center).observeWindow(onEvent: { event, _ in dispatch.handleWindowEvent(event, center: center) }) { window in dispatch.attach(to: window, center: center) }
            .onChange(of: installation, initial: true) {
                center.configure(overlays: overlays, recentLimit: installation.recentLimit, storage: installation.recentStorage) {
                    [weak controller = overlays, handler = configuration.onFailure] error in
                    switch (handler, controller, mount) {
                    case (let handler?, _, _): handler(error)
                    case (nil, let controller?, let mount?) where controller.mountID == mount:
                        controller.presentHUD(
                            OverlayHUDConfiguration(LocalizedStringResource("Command Failed", bundle: .module), subtitle: "\(error.localizedDescription)", systemImage: "exclamationmark.circle"))
                    default: break
                    }
                }
            }.onChange(of: [mount, overlays?.modalEntryID]) { center.rebuild() }.onAppear { dispatch.setMounted(true, center: center) }.onDisappear { dispatch.setMounted(false, center: center) }
    }
}

struct CommandPaletteView: View {
    // --- [STATE]

    let center: CommandCenter
    let configuration: CommandPaletteConfiguration
    let onSelect: @MainActor (CommandID) -> Void
    let onDismiss: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @State private var query = ""
    @State private var highlightedID: CommandID?
    @FocusState private var searchFocused: Bool

    // --- [PRESENTATION]

    var body: some View {
        let matches = center.inventory.results(query: query, recent: center.recent, recentLimit: configuration.recentLimit, locale: locale) { command in command.id != .palette }
        let eligibleIDs = matches.map(\.id).filter(center.canSubmit)
        let height = configuration.maxHeight
        let fittedHeight = height.isFinite && height > 0 ? height : theme.panels.commandPaletteMaxHeight

        PanelSections(showsResults: true) {
            searchField(eligibleIDs: eligibleIDs)
        } results: {
            switch matches.first {
            case nil: ContentUnavailableView.search(text: query)
            case .some:
                SelectableList(
                    matches, selection: .activation(selected: Set(highlightedID.map { [$0] } ?? [])), selectionKey: \.id, isSelectable: { center.canSubmit($0.id) }, maxFittedHeight: fittedHeight,
                    highlightedID: $highlightedID, onActivate: { command in onSelect(command.id) }
                ) { command, isSelected, isHighlighted in commandRow(command, isSelected: isSelected, isHighlighted: isHighlighted) }.surface(.panel, in: theme.surfaceShape(.panel))
            }
        }.onExitCommand(perform: dismissOrClear).onChange(of: query) { highlightedID = eligibleIDs.first }.onChange(of: eligibleIDs, initial: true) {
            highlightedID = highlightedID.flatMap { eligibleIDs.contains($0) ? $0 : nil } ?? eligibleIDs.first
        }.onAppear { searchFocused = true }.padding(.top, theme.spacing.xxl)
    }

    private func commandRow(_ command: Command, isSelected: Bool, isHighlighted: Bool) -> some View {
        let presentation = command.presentation
        let badge = presentation.shortcutLabel
        return CollectionRow(Text(presentation.title), subtitle: presentation.subtitle.map { Text($0) }, isSelected: isSelected, isHighlighted: isHighlighted) {
            presentation.systemImage.map { symbol in
                Image(systemName: symbol).foregroundStyle(isSelected ? theme.colors.accent : theme.colors.secondary).frame(minWidth: theme.spacing.lg).accessibilityHidden(true)
            }
        } trailing: {
            badge.map { shortcut in
                Text(shortcut).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs)
                    .background(theme.colors[.disabledSurface], in: theme.surfaceShape(.control))
            }
        }
    }

    private func searchField(eligibleIDs: [CommandID]) -> some View {
        HStack(spacing: theme.spacing.sm) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            TextField(configuration.placeholder ?? .search, text: $query).textFieldStyle(.plain).font(theme.typography.title3).focused($searchFocused).onKeyPress(
                keys: [.upArrow, .downArrow], phases: [.down, .repeat]
            ) { press in
                let delta: RovingDelta? =
                    switch (press.key, press.modifiers.isEmpty) {
                    case (.upArrow, true): .up
                    case (.downArrow, true): .down
                    default: nil
                    }
                switch delta.flatMap({ $0.listTarget(in: eligibleIDs, current: highlightedID) }) {
                case let id?:
                    highlightedID = id
                    return .handled
                case nil: return .ignored
                }
            }.onKeyPress(.escape) {
                dismissOrClear()
                return .handled
            }.onSubmit {
                switch highlightedID.flatMap({ eligibleIDs.contains($0) ? $0 : nil }) ?? eligibleIDs.first {
                case let active?: onSelect(active)
                case nil: break
                }
            }

            query.isEmpty ? nil : FieldClearButton(label: LocalizedStringResource("Clear search", bundle: .module)) { query = "" }
        }.modifier(FieldChromeModifier(chrome: .glass, isFocused: searchFocused))
    }

    private func dismissOrClear() {
        switch query {
        case "": onDismiss()
        default: query = ""
        }
    }
}
