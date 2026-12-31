public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct HeaderDisclosureGroupStyle: DisclosureGroupStyle {
    public enum Target: Hashable, Sendable {
        case header
        case indicator
    }

    private enum Part { case toggle, content }

    let edge: HorizontalEdge
    let target: Target
    let hidesIndicator: Bool
    let symbol: String
    let heading: Typography.Role

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection

    @State private var isHovered = false

    @FocusState private var focused: Part?

    @AccessibilityFocusState private var spoken: Part?

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            switch target {
            case .header: toggle(configuration) { header(configuration) { indicator(configuration) }.contentShape(.rect) }
            case .indicator: header(configuration) { toggle(configuration) { indicator(configuration).padding(theme.spacing.xs).contentShape(.rect) }.accessibilityLabel(Text(.options)) }
            }

            configuration.isExpanded
                ? configuration.content.padding(.leading, theme.spacing.md).focused($focused, equals: .content).accessibilityElement(children: .contain).accessibilityFocused($spoken, equals: .content)
                : nil
        }.onHoverIntent { isHovered = $0 }
    }

    private func toggle(_ configuration: Configuration, @ContentBuilder label: () -> some View) -> some View {
        let state: LocalizedStringResource = configuration.isExpanded ? .expanded : .collapsed
        let opening: KeyEquivalent = layoutDirection == .rightToLeft ? .leftArrow : .rightArrow
        return Button {
            expand(!configuration.isExpanded, configuration)
        } label: {
            label()
        }.buttonStyle(.plain).focused($focused, equals: .toggle).accessibilityFocused($spoken, equals: .toggle).accessibilityAddTraits(target == .header ? .isHeader : []).accessibilityValue(
            Text(state)
        ).onFieldKey([.leftArrow, .rightArrow], phases: .down) { press in
            press.heldModifiers.isEmpty && (press.key == opening) != configuration.isExpanded && expand(press.key == opening, configuration)
        }
    }

    @discardableResult private func expand(_ isExpanded: Bool, _ configuration: Configuration) -> Bool {
        (focused, spoken) = isExpanded ? (focused, spoken) : (focused.map { _ in .toggle }, spoken.map { _ in .toggle })
        withAnimation(theme.motion.animation(.snappy, policy: motionPolicy, fallback: .cut)) { configuration.isExpanded = isExpanded }
        return true
    }

    private func header(_ configuration: Configuration, @ContentBuilder indicator: () -> some View) -> some View {
        HStack(spacing: theme.spacing.xs) {
            edge == .leading ? indicator() : nil
            configuration.label.textRole(heading).foregroundStyle(theme.colors.primary)
            Spacer(minLength: 0)
            edge == .trailing ? indicator() : nil
        }
    }

    private func indicator(_ configuration: Configuration) -> some View {
        SystemSymbol(symbol).resolved.image.font(theme.typography.caption).foregroundStyle(theme.colors.secondary).rotationEffect(configuration.isExpanded ? .degrees(90) : .zero)
            .flipsForRightToLeftLayoutDirection(true).motionAnimation(.micro, value: configuration.isExpanded).opacity(
                hidesIndicator && !isHovered && focused != .toggle && spoken != .toggle && !configuration.isExpanded ? 0 : 1
            ).accessibilityHidden(target == .header)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DisclosureGroupStyle where Self == HeaderDisclosureGroupStyle {
    public static var header: Self { header(edge: .leading) }

    public static func header(
        edge: HorizontalEdge, target: HeaderDisclosureGroupStyle.Target = .header, hidesIndicator: Bool = false, symbol: String = "chevron.right", heading: Typography.Role = .headline
    ) -> Self { Self(edge: edge, target: target, hidesIndicator: hidesIndicator, symbol: symbol, heading: heading) }
}
