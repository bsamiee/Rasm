internal import Appearance
public import Foundation
public import Interaction
public import Overlays
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlayController {
    public func presentCommandPalette<ID: Hashable & Sendable>(
        inventory: CommandInventory<ID>,
        recent: [ID] = [],
        placeholder: LocalizedStringResource? = nil,
        maxWidth: CGFloat = 560,
        maxHeight: CGFloat = 360,
    ) async throws(CancellationError) -> Command<ID>? {
        let descriptor = OverlayDescriptor<Command<ID>>(
            lane: .commandPalette,
            layout: OverlayLayout(placement: .top, maxWidth: maxWidth),
            interaction: .modal(),
            transition: .scaleFade(scale: 0.96, anchor: .top),
        )
        let outcome = try await presentValue(descriptor) { handle in
            CommandPaletteView(
                inventory: inventory,
                recent: recent,
                placeholder: placeholder,
                maxHeight: maxHeight,
                onSelect: { command in handle.complete(command) },
                onDismiss: { handle.dismiss() },
            )
        }
        return outcome.value
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CommandPaletteView<ID: Hashable & Sendable>: View {
    private let inventory: CommandInventory<ID>
    private let recent: [ID]
    private let placeholder: LocalizedStringResource
    private let maxHeight: CGFloat
    private let onSelect: @MainActor (Command<ID>) -> Void
    private let onDismiss: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @State private var query = ""
    @State private var highlightedID: ID?
    @State private var selectionModel = SelectionModel<ID>(allowsMultipleSelection: false, allowsEmptySelection: false)
    @FocusState private var searchFocused: Bool

    public init(
        inventory: CommandInventory<ID>,
        recent: [ID] = [],
        placeholder: LocalizedStringResource? = nil,
        maxHeight: CGFloat = 360,
        onSelect: @escaping @MainActor (Command<ID>) -> Void,
        onDismiss: @escaping @MainActor () -> Void = {},
    ) {
        self.inventory = inventory
        self.recent = recent
        self.placeholder = placeholder ?? .search
        self.maxHeight = maxHeight.isFinite && maxHeight > 0 ? maxHeight : 360
        self.onSelect = onSelect
        self.onDismiss = onDismiss
    }

    public var body: some View {
        let matches = inventory.results(query: query, recent: recent, locale: locale)
        let eligible = matches.filter(\.isEnabled)

        PanelSections(showsResults: true) {
            searchField(eligible: eligible)
        } results: {
            SelectableList(
                matches,
                selectionModel: selectionModel,
                isSelectable: \.isEnabled,
                maxFittedHeight: maxHeight,
                highlightedID: $highlightedID,
                onActivate: onSelect,
            ) { command, isSelected, isHighlighted in
                CollectionRow(
                    Text(command.title),
                    subtitle: command.subtitle.map { subtitle in Text(subtitle) },
                    isSelected: isSelected,
                    isHighlighted: isHighlighted,
                    isEnabled: command.isEnabled,
                ) {
                    if let systemImage = command.systemImage {
                        Image(systemName: systemImage)
                            .foregroundStyle(isSelected ? theme.colors.accent : theme.colors.secondary)
                            .frame(minWidth: theme.spacing.lg)
                            .accessibilityHidden(true)
                    }
                } trailing: {
                    if let badgeText = command.shortcut.map(ShortcutDisplayFormatter.format) ?? command.physicalShortcut.map(ShortcutDisplayFormatter.format) {
                        Text(badgeText)
                            .font(theme.typography.caption)
                            .monospacedDigit()
                            .foregroundStyle(theme.colors.secondary)
                            .padding(.horizontal, theme.spacing.xs)
                            .padding(.vertical, theme.spacing.xxs)
                            .background(theme.colors[.disabledSurface], in: theme.radii.concentricShape(tier: .control))
                    }
                }
            }
            .surface(.panel, in: theme.radii.concentricShape(tier: .panel))
        }
        .onExitCommand(perform: dismissOrClear)
        .onChange(of: query) { highlightedID = eligible.first?.id }
        .onChange(of: highlightedID, initial: true) { _, id in
            if let id {
                selectionModel.replaceSelection(with: [id])
            } else {
                selectionModel.reconcile(validIDs: [])
            }
        }
        .onAppear { searchFocused = true }
        .padding(.top, theme.spacing.xxl)
        .trackFocusModality()
    }

    private func searchField(eligible: [Command<ID>]) -> some View {
        HStack(spacing: theme.spacing.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(theme.colors.secondary)
                .accessibilityHidden(true)
            TextField(placeholder, text: $query)
                .textFieldStyle(.plain)
                .font(theme.typography.title3)
                .focused($searchFocused)
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                    guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]),
                        let next = selectionModel.moveListFocus(press.key == .upArrow ? .up : .down, in: eligible.map(\.id), current: highlightedID)
                    else { return .ignored }
                    highlightedID = next
                    return .handled
                }
                .onKeyPress(.escape) {
                    dismissOrClear()
                    return .handled
                }
                .onSubmit {
                    let command = eligible.first { candidate in candidate.id == highlightedID } ?? eligible.first
                    if let command { onSelect(command) }
                }
            if !query.isEmpty {
                FieldClearButton(label: LocalizedStringResource("Clear search", bundle: .module)) { query = "" }
            }
        }
        .modifier(FieldChromeModifier(chrome: .glass, isFocused: searchFocused))
    }

    private func dismissOrClear() {
        if query.isEmpty {
            onDismiss()
        } else {
            query = ""
        }
    }
}
