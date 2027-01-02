private import CasePathsCore
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct HeaderDisclosureGroupStyle: DisclosureGroupStyle {
    public enum Target: Hashable, Sendable {
        case header
        case indicator

        fileprivate var traits: (toggle: AccessibilityTraits, label: AccessibilityTraits, hidesIndicator: Bool) {
            switch self {
            case .header: (.isHeader, [], true)
            case .indicator: ([], .isHeader, false)
            }
        }
    }

    private enum Part { case toggle, content }

    let edge: HorizontalEdge
    let target: Target
    let hidesIndicator: Bool
    let symbol: SystemSymbol?
    let heading: Typography.Role

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.disclosureIndentation) private var indentation
    @Environment(\.disclosureSymbol) private var defaultSymbol

    @State private var isHovered = false

    @FocusState private var focused: Part?

    @AccessibilityFocusState private var spoken: Part?

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            switch target {
            case .header: toggle(configuration) { header(configuration) { indicator(configuration) }.contentShape(.rect) }
            case .indicator: header(configuration) { toggle(configuration) { indicator(configuration).disclosureControl(in: theme) }.accessibilityLabel { _ in configuration.label } }
            }

            configuration.isExpanded
                ? configuration.content.padding(.leading, indentation?.nonnegativeFinite ?? theme.spacing.md).focused($focused, equals: .content).accessibilityElement(children: .contain)
                    .accessibilityFocused($spoken, equals: .content) : nil
        }.onHoverIntent { isHovered = $0 }
    }

    private func toggle(_ configuration: Configuration, @ContentBuilder label: () -> some View) -> some View {
        let opening: KeyEquivalent = layoutDirection == .rightToLeft ? .leftArrow : .rightArrow
        return Button {
            expand(!configuration.isExpanded, configuration)
        } label: {
            label()
        }.buttonStyle(.plain).focused($focused, equals: .toggle).accessibilityFocused($spoken, equals: .toggle).accessibilityAddTraits(target.traits.toggle).accessibilityValue(
            configuration.isExpanded ? Text(.expanded) : Text(.collapsed)
        ).onFieldKey([.leftArrow, .rightArrow], phases: .down) { press in
            isEnabled && press.heldModifiers.isEmpty && (press.key == opening) != configuration.isExpanded && expand(press.key == opening, configuration)
        }
    }

    @discardableResult private func expand(_ isExpanded: Bool, _ configuration: Configuration) -> Bool {
        withAnimation(theme.motion.animation(.snappy, policy: motionPolicy, fallback: .cut)) { configuration.isExpanded = isExpanded }
        let accepted = configuration.isExpanded == isExpanded
        (focused, spoken) = accepted && !isExpanded ? (focused.map { _ in .toggle }, spoken.map { _ in .toggle }) : (focused, spoken)
        return accepted
    }

    private func header(_ configuration: Configuration, @ContentBuilder indicator: () -> some View) -> some View {
        HStack(spacing: theme.spacing.xs) {
            edge == .leading ? indicator() : nil
            configuration.label.textRole(heading).foregroundStyle(theme.colors.primary).accessibilityAddTraits(target.traits.label)
            Spacer(minLength: 0)
            edge == .trailing ? indicator() : nil
        }
    }

    private func indicator(_ configuration: Configuration) -> some View {
        (symbol ?? defaultSymbol).disclosureIndicator(isExpanded: configuration.isExpanded, in: theme).opacity(
            hidesIndicator && !isHovered && focused != .toggle && spoken != .toggle && !configuration.isExpanded ? 0 : 1
        ).accessibilityHidden(target.traits.hidesIndicator)
    }
}

private struct DisclosureInset: ViewModifier {
    let isReserved: Bool

    @Environment(\.disclosureSymbol) private var symbol
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        HStack(spacing: theme.spacing.xs) {
            isReserved ? symbol.disclosureIndicator(isExpanded: false, in: theme).disclosureControl(in: theme).hidden().accessibilityHidden(true) : nil
            content
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SystemSymbol {
    @MainActor func disclosureIndicator(isExpanded: Bool, in theme: Theme) -> some View {
        resolved.image.font(theme.typography.caption).foregroundStyle(theme.colors.secondary).rotationEffect(isExpanded ? .degrees(90) : .zero).flipsForRightToLeftLayoutDirection(true)
            .motionAnimation(.micro, value: isExpanded)
    }
}

extension View {
    fileprivate func disclosureControl(in theme: Theme) -> some View { padding(theme.spacing.xs).contentShape(.rect) }

    func disclosureInset(_ isReserved: Bool) -> some View { modifier(DisclosureInset(isReserved: isReserved)) }
}

extension EnvironmentValues {
    @Entry public var disclosureSymbol: SystemSymbol = SystemSymbol("chevron.right")
    @Entry public var disclosureIndentation: CGFloat?
    @Entry public var reservesDisclosure: Bool?
}

extension DisclosureGroupStyle where Self == HeaderDisclosureGroupStyle {
    public static func header(
        edge: HorizontalEdge = .leading, target: HeaderDisclosureGroupStyle.Target = .header, hidesIndicator: Bool = false, symbol: SystemSymbol? = nil, heading: Typography.Role = .headline
    ) -> Self { Self(edge: edge, target: target, hidesIndicator: hidesIndicator, symbol: symbol, heading: heading) }
}
