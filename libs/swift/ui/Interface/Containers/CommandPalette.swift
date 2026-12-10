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
        maxHeight: CGFloat = 360,
    ) async throws(CancellationError) -> Command<ID>? {
        let descriptor = OverlayDescriptor<Command<ID>>(
            lane: .commandPalette,
            layout: OverlayLayout(placement: .top, maxWidth: 560, maxHeight: maxHeight + 80),
            interaction: .modal(),
            requiresTwoStageEscape: true,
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
            .padding(.top, 48)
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

        PanelSections(showsResults: true) {
            searchField
        } results: {
            SelectableList(
                matches,
                selectionModel: selectionModel,
                isSelectable: \.isEnabled,
                scrollStyle: .fitted(maxHeight: maxHeight),
                onActivate: { command in
                    if command.isEnabled { onSelect(command) }
                },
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
                            .frame(width: 18)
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
            .frame(maxHeight: maxHeight)
            .surface(.panel, in: theme.radii.concentricShape(tier: .panel))
        }
        .onKeyPress(.escape) {
            if query.isEmpty {
                onDismiss()
            } else {
                query = ""
            }
            return .handled
        }
        .onAppear { searchFocused = true }
    }

    private var searchField: some View {
        HStack(spacing: theme.spacing.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(theme.colors.secondary)
                .accessibilityHidden(true)
            TextField(String(localized: placeholder), text: $query)
                .textFieldStyle(.plain)
                .font(theme.typography.title3)
                .focused($searchFocused)
            if !query.isEmpty {
                Button(LocalizedStringResource("Clear search", bundle: .module), systemImage: "xmark.circle.fill") {
                    query = ""
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, theme.spacing.md)
        .padding(.vertical, theme.spacing.sm)
        .surface(.field(isFocused: searchFocused), in: theme.radii.concentricShape(tier: .panel))
    }
}
