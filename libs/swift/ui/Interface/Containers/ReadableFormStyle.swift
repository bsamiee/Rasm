public import Color
public import CoreGraphics
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ReadableFormMetrics: Hashable, Sendable {
    public static let standard = Self()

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
        let resolvedMaxWidth = maxWidth?.positiveFinite ?? formMetrics.maxWidth.positiveFinite ?? ReadableFormMetrics.standard.maxWidth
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var readableFormMetrics: ReadableFormMetrics = .standard }

extension FormStyle where Self == ReadableFormStyle { public static func readable(maxWidth: CGFloat? = nil) -> Self { Self(maxWidth: maxWidth) } }
