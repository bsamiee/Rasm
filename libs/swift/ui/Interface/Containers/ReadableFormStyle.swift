internal import Color
public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ReadableFormMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var maxWidth: CGFloat
    public var contentLimit: CGFloat?

    public init(maxWidth: CGFloat = 680, contentLimit: CGFloat? = 0.5) { (self.maxWidth, self.contentLimit) = (maxWidth.positiveFinite ?? 680, contentLimit) }
}

public struct ReadableFormStyle: FormStyle {
    let maxWidth: CGFloat?

    @Environment(\.theme) private var theme
    @Environment(\.readableFormMetrics) private var formMetrics

    public func makeBody(configuration: Configuration) -> some View {
        let resolvedMaxWidth = maxWidth?.positiveFinite ?? formMetrics.maxWidth
        let (card, padding) = (theme.surfaceShape(.card), theme.spacing.contentPadding)
        let form = VStack(alignment: .leading, spacing: theme.spacing.section) {
            ForEach(sections: configuration.content) { section in
                VStack(alignment: .leading, spacing: theme.spacing.xs) {
                    section.header.textRole(.headline).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader)
                    DividedStack(insets: EdgeInsets(top: padding, leading: padding, bottom: padding, trailing: padding)) { section.content }.clipShape(card).surface(.opaque(.raisedSurface), in: card)
                    section.footer.font(theme.typography.footnote).foregroundStyle(theme.colors.secondary)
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
