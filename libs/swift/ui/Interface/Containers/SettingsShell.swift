internal import Appearance
public import Foundation
internal import Interaction
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct SettingsPaneDescriptor: Identifiable, Equatable, Sendable {
    public let id: AnyHashableSendable
    public let title: LocalizedStringResource
    public let systemImage: String
    public let subtitle: LocalizedStringResource?
    public let keywords: [String]

    public init<ID: Hashable & Sendable>(
        id: ID,
        title: LocalizedStringResource,
        systemImage: String,
        subtitle: LocalizedStringResource? = nil,
        keywords: [String] = [],
    ) {
        self.id = AnyHashableSendable(id)
        self.title = title
        self.systemImage = systemImage
        self.subtitle = subtitle
        self.keywords = keywords
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContainerValues {
    @Entry public var settingsPane: SettingsPaneDescriptor?
}

extension View {
    public func settingsPane<ID: Hashable & Sendable>(
        id: ID,
        title: LocalizedStringResource,
        systemImage: String,
        subtitle: LocalizedStringResource? = nil,
        keywords: [String] = [],
    ) -> some View {
        containerValue(
            \.settingsPane,
            SettingsPaneDescriptor(
                id: id,
                title: title,
                systemImage: systemImage,
                subtitle: subtitle,
                keywords: keywords,
            ),
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SettingsShell<Selection: Hashable & Sendable, Content: View>: View {
    @Binding private var selection: Selection
    private let sidebarWidth: CGFloat
    private let isSearchable: Bool
    private let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength

    @State private var query = ""
    @State private var selectionModel = SelectionModel<AnyHashableSendable>(
        allowsMultipleSelection: false,
        allowsEmptySelection: false,
    )

    public init(
        selection: Binding<Selection>,
        sidebarWidth: CGFloat = 220,
        isSearchable: Bool = true,
        @ContentBuilder content: () -> Content,
    ) {
        _selection = selection
        self.sidebarWidth = sidebarWidth.isFinite && sidebarWidth > 0 ? sidebarWidth : 220
        self.isSearchable = isSearchable
        self.content = content()
    }

    public var body: some View {
        let selectedKey = AnyHashableSendable(selection)

        Group(sections: content) { sections in
            let entries: [SettingsPaneDescriptor] = sections.flatMap { section in
                section.content.compactMap(\.containerValues.settingsPane)
            }
            let activePaneSubview =
                sections.lazy
                .flatMap(\.content)
                .first { subview in subview.containerValues.settingsPane?.id == selectedKey }
                ?? sections.first?.content.first

            HStack(spacing: 0) {
                sidebar(entries: entries, selectedKey: selectedKey)
                    .frame(width: sidebarWidth)
                    .background(theme.colors.surface)

                Rectangle()
                    .fill(theme.colors.borderSubtle)
                    .frame(width: pixelLength)
                    .accessibilityHidden(true)

                ScrollHost {
                    Group {
                        if let activePaneSubview {
                            activePaneSubview
                                .padding(theme.spacing.xl)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.colors.canvas)
            }
            .onChange(of: selectedKey, initial: true) { _, key in
                if !selectionModel.isSelected(key) {
                    selectionModel.replaceSelection(with: [key])
                }
            }
        }
    }

    private func sidebar(entries: [SettingsPaneDescriptor], selectedKey: AnyHashableSendable) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            if isSearchable {
                FieldControl(
                    .search,
                    text: $query,
                    mode: .search(prompt: Text(.search), showsClearButton: true),
                    chrome: .glass,
                )
                .padding([.horizontal, .top], theme.spacing.sm)
            }

            SelectableList(
                entries,
                selectionModel: selectionModel,
                query: query,
                candidate: { descriptor in
                    SearchableCandidate(
                        title: String(localized: descriptor.title),
                        keywords: descriptor.keywords,
                        subtitle: descriptor.subtitle.map { subtitle in String(localized: subtitle) },
                    )
                },
                onSelectionChange: { selected in
                    guard let chosen = selected.first,
                        chosen != selectedKey,
                        let typed = chosen.unwrap(as: Selection.self)
                    else { return }
                    selection = typed
                },
            ) { descriptor, isSelected, isHighlighted in
                CollectionRow(
                    Text(descriptor.title),
                    subtitle: descriptor.subtitle.map { subtitle in Text(subtitle) },
                    isSelected: isSelected,
                    isHighlighted: isHighlighted,
                ) {
                    Image(systemName: descriptor.systemImage)
                        .foregroundStyle(isSelected ? theme.colors.accent : theme.colors.secondary)
                        .frame(width: 18)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}
