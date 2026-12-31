public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CardGroupBoxStyle: GroupBoxStyle {
    let tier: SurfaceStyle.Tier?
    let corners: CornerRadii.Tier
    let titleRole: Typography.Role

    @Environment(\.theme) private var theme

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            configuration.label.textRole(titleRole).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader)
            configuration.content.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(theme.spacing.contentPadding).surface(tier, in: theme.surfaceShape(corners))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GroupBoxStyle where Self == CardGroupBoxStyle {
    public static func card(tier: SurfaceStyle.Tier? = .opaque(.raisedSurface), corners: CornerRadii.Tier = .card, titleRole: Typography.Role = .headline) -> Self {
        Self(tier: tier, corners: corners, titleRole: titleRole)
    }
}
