public import Color
public import CoreGraphics
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ReadableFormMetrics: Hashable, Sendable {
    public var maxWidth: CGFloat = 680
    public var contentLimit: CGFloat? = 0.5
    public var contentPadding: CGFloat? = nil
    public var rowSpacing: CGFloat? = nil
    public var dividerColor: SolvedColorScheme.Role = .borderSubtle
    public var sectionSurface: SurfaceStyle.Tier? = .opaque(.raisedSurface)
    public var corners: CornerRadii.Tier = .card
    public var heading: Typography.Role = .headline
    public var footnote: Typography.Role = .footnote
}

public struct ReadableFormStyle: FormStyle {
    let maxWidth: CGFloat?

    @Environment(\.theme) private var theme
    @Environment(\.readableFormMetrics) private var formMetrics

    public func makeBody(configuration: Configuration) -> some View {
        let resolvedMaxWidth = maxWidth?.positiveFinite ?? formMetrics.maxWidth.positiveFinite ?? ReadableFormMetrics().maxWidth
        let (card, padding) = (theme.surfaceShape(formMetrics.corners), formMetrics.contentPadding?.nonnegativeFinite ?? theme.spacing.contentPadding)
        let insets = EdgeInsets(top: padding, leading: padding, bottom: padding, trailing: padding)
        let form = VStack(alignment: .leading, spacing: theme.spacing.section) {
            ForEach(sections: configuration.content) { section in
                VStack(alignment: .leading, spacing: theme.spacing.xs) {
                    section.header.textRole(formMetrics.heading).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader)
                    DividedStack(spacing: formMetrics.rowSpacing, insets: insets, dividerColor: formMetrics.dividerColor) { section.content }.clipShape(card).surface(
                        formMetrics.sectionSurface, in: card)
                    section.footer.textRole(formMetrics.footnote).foregroundStyle(theme.colors.secondary)
                }
            }
        }.frame(maxWidth: resolvedMaxWidth, alignment: .leading).frame(maxWidth: .infinity)
        switch formMetrics.contentLimit {
        case let limit?: form.labeledContentStyle(.adaptive(contentLimit: limit))
        case nil: form
        }
    }
}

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

public struct GlassClusterControlGroupStyle: ControlGroupStyle {
    let axis: Axis
    let spacing: CGFloat?
    let outline: DirectionalShape
    let isInteractive: Bool?

    @Environment(\.buttonMetrics) private var metrics

    @Namespace private var cluster

    public func makeBody(configuration: Configuration) -> some View {
        let gap = spacing ?? metrics.padding.height
        let layout = AnyLayout(along: axis, spacing: gap)

        GlassEffectContainer(spacing: gap) {
            layout {
                ForEach(subviews: configuration.content) { subview in
                    subview.buttonStyle(.plain).padding(.horizontal, metrics.padding.width).padding(.vertical, metrics.padding.height).surface(.control(isInteractive: isInteractive), in: outline)
                        .glassEffectUnion(id: cluster, namespace: cluster)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var readableFormMetrics = ReadableFormMetrics() }

extension FormStyle where Self == ReadableFormStyle { public static func readable(maxWidth: CGFloat? = nil) -> Self { Self(maxWidth: maxWidth) } }

extension GroupBoxStyle where Self == CardGroupBoxStyle {
    public static func card(tier: SurfaceStyle.Tier? = .opaque(.raisedSurface), corners: CornerRadii.Tier = .card, titleRole: Typography.Role = .headline) -> Self {
        Self(tier: tier, corners: corners, titleRole: titleRole)
    }
}

extension ControlGroupStyle where Self == GlassClusterControlGroupStyle {
    public static func glassCluster(axis: Axis = .horizontal, spacing: CGFloat? = nil, in outline: some Shape = Capsule(), isInteractive: Bool? = nil) -> Self {
        Self(axis: axis, spacing: spacing, outline: DirectionalShape(outline), isInteractive: isInteractive)
    }
}
