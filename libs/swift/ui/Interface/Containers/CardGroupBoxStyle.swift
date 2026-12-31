public import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CardGroupBoxStyle: GroupBoxStyle {
    let tier: SurfaceStyle.Tier

    @Environment(\.theme) private var theme

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            configuration.label.textRole(.headline).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader)
            configuration.content.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(theme.spacing.contentPadding).surface(tier, in: theme.surfaceShape(.card))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GroupBoxStyle where Self == CardGroupBoxStyle { public static func card(tier: SurfaceStyle.Tier = .opaque(.raisedSurface)) -> Self { Self(tier: tier) } }
