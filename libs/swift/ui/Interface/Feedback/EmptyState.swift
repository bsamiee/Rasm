public import SwiftUI

// --- [TYPES] -----------------------------------------------------------------------------

public enum CompactEmptyStatePlacement: Sendable {
    case centered
    case inline
}

// --- [MODELS] ----------------------------------------------------------------------------

public struct CompactEmptyState<Label: View, Description: View, Actions: View>: View {
    private let placement: CompactEmptyStatePlacement
    private let label: Label
    private let description: Description
    private let actions: Actions
    @Environment(\.interfaceTheme) private var theme

    public init(
        _ placement: CompactEmptyStatePlacement = .centered,
        @ContentBuilder label: () -> Label,
        @ContentBuilder description: () -> Description = { EmptyView() },
        @ContentBuilder actions: () -> Actions = { EmptyView() },
    ) {
        self.placement = placement
        self.label = label()
        self.description = description()
        self.actions = actions()
    }

    public var body: some View {
        switch placement {
            case .centered:
                VStack(spacing: theme.metrics.itemSpacing) {
                    message(alignment: .center)
                    actions
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(theme.metrics.contentPadding ?? 12)
            case .inline:
                let flow = theme.metrics.itemSpacing.map { spacing -> FlowLayout in FlowLayout(spacing: spacing) } ?? FlowLayout()
                Group(subviews: actions) { resolved in
                    if resolved.isEmpty {
                        message(alignment: .leading)
                    } else {
                        AdaptiveRowLayout {
                            message(alignment: .leading)
                            flow { resolved }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func message(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment) {
            label
                .accessibilityAddTraits(.isHeader)
            description
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
