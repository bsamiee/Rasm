internal import AppKit
internal import Color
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
    public var onFailure: (@MainActor @Sendable (any Error) -> Void)?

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
            GlassEffectContainer(spacing: spacing) { primary }
            results.map { results in GlassEffectContainer(spacing: spacing) { results } }
        }
    }
}

private struct WindowCommandPalette: ViewModifier {
    private struct Installation: Equatable {
        let mount: UUID?
        let recentLimit: Int
        let recentStorage: String?
    }

    let overlays: OverlayController?
    let center: CommandCenter

    @Environment(\.theme) private var theme
    @Environment(\.commandPaletteConfiguration) private var configuration
    @State private var dispatch = CommandDispatch()

    func body(content: Content) -> some View {
        let mount = overlays?.mountID
        let installation = Installation(mount: mount, recentLimit: configuration.recentLimit, recentStorage: configuration.recentStorageKey)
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
        }.environment(\.commandCenter, center).observeWindow(
            onUpdate: {
                center.onFailure =
                    configuration.onFailure ?? { [weak controller = overlays] error in
                        switch (controller, mount) {
                        case (let controller?, let mount?) where controller.mountID == mount:
                            controller.presentHUD(
                                OverlayHUDConfiguration(LocalizedStringResource("Command Failed", bundle: .module), subtitle: "\(error.localizedDescription)", systemImage: "exclamationmark.circle"))
                        default: break
                        }
                    }
            }, onEvent: { event, _ in dispatch.handleWindowEvent(event, center: center) }
        ) { window in dispatch.attach(to: window, center: center) }.onChange(of: installation, initial: true) {
            center.configure(overlays: overlays, recentLimit: installation.recentLimit, storage: installation.recentStorage)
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
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @State private var query = ""
    @State private var highlightedID: CommandID?
    @State private var searchFocused = false
    @State private var isComposing = false

    // --- [PRESENTATION]

    var body: some View {
        let matches = center.inventory.results(query: query, recent: center.recent, recentLimit: configuration.recentLimit, locale: locale) { command in command.id != .palette }
        let order = matches.compactMap { command in center.canSubmit(command.id) ? command.id : nil }
        let eligible = Set(order)
        let activeID = activeHighlight(in: order, eligible: eligible)
        let height = configuration.maxHeight
        let fittedHeight = height.isFinite && height > 0 ? height : theme.panels.commandPaletteMaxHeight

        PanelSections {
            searchField(eligibleIDs: order, eligible: eligible)
        } results: {
            switch matches.first {
            case nil: ContentUnavailableView.search(text: query)
            case .some:
                SelectableList(
                    matches, selection: .activation(selected: activeID.map { Set([$0]) } ?? []), selectionKey: \.id, isSelectable: { eligible.contains($0.id) }, maxFittedHeight: fittedHeight,
                    highlightedID: $highlightedID, onActivate: { command in onSelect(command.id) }
                ) { command, isSelected, isHighlighted in commandRow(command, isSelected: isSelected, isHighlighted: isHighlighted) }.surface(.panel, in: theme.surfaceShape(.panel))
            }
        }.onExitCommand { (isComposing ? nil : dismissOrClear)?() }.onChange(of: query) { highlightedID = order.first }.onChange(of: order, initial: true) {
            highlightedID = activeHighlight(in: order, eligible: eligible)
        }.padding(.top, theme.spacing.xxl)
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

    private func activeHighlight(in order: [CommandID], eligible: Set<CommandID>) -> CommandID? { highlightedID.flatMap { eligible.contains($0) ? $0 : nil } ?? order.first }

    private func searchField(eligibleIDs: [CommandID], eligible: Set<CommandID>) -> some View {
        let placeholder = configuration.placeholder ?? .search
        let font = theme.typography.title3.resolve(in: fontContext).ctFont as NSFont
        let ink = NSColor(cgColor: theme.colors.resolved(for: colorScheme, contrast: contrast)[.primary].cgColor) ?? .labelColor
        return HStack(spacing: theme.spacing.sm) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            NativeSingleLineField(
                text: $query, accessibilityLabel: placeholder.resolved(in: locale), accessibilitySubrole: .searchField, font: font, textColor: ink, initiallyFocused: true, isFocused: $searchFocused,
                isComposing: $isComposing,
                commands: NativeFieldCommands(
                    onSubmit: { _ in
                        switch activeHighlight(in: eligibleIDs, eligible: eligible) {
                        case let active?:
                            onSelect(active)
                            return true
                        case nil: return false
                        }
                    },
                    onCancel: {
                        dismissOrClear()
                        return true
                    },
                    onMove: { steps, modifiers in
                        let direction: RovingDelta = steps < 0 ? .up : .down
                        switch modifiers.isEmpty ? direction.listTarget(in: eligibleIDs, current: highlightedID) : nil {
                        case let id?:
                            highlightedID = id
                            return true
                        case nil: return false
                        }
                    })
            ).overlay(alignment: .leading) {
                (query.isEmpty && !isComposing ? Text(placeholder) : nil).map { prompt in
                    prompt.font(theme.typography.title3).foregroundStyle(theme.colors.secondary).allowsHitTesting(false).accessibilityHidden(true)
                }
            }

            query.isEmpty
                ? nil
                : FieldClearButton(label: LocalizedStringResource("Clear search", bundle: .module)) {
                    query = ""
                    searchFocused = true
                }
        }.modifier(FieldChromeModifier(chrome: .glass, isFocused: searchFocused))
    }

    private func dismissOrClear() {
        switch query {
        case "": onDismiss()
        default: query = ""
        }
    }
}
