public import Color
public import CoreFoundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ReadableFormMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var maxWidth: CGFloat

    public init(maxWidth: CGFloat = 680) { self.maxWidth = maxWidth.positiveFinite ?? 680 }
}

public struct CardGroupBoxStyle: GroupBoxStyle {
    let tier: SurfaceStyle.Tier

    @Environment(\.theme) private var theme

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            configuration.label.font(theme.typography.headline).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader)
            configuration.content.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(theme.spacing.contentPadding).surface(tier, in: theme.surfaceShape(.card))
    }
}

public struct ReadableFormStyle: FormStyle {
    let maxWidth: CGFloat?

    @Environment(\.theme) private var theme
    @Environment(\.readableFormMetrics) private var formMetrics

    public func makeBody(configuration: Configuration) -> some View {
        let resolvedMaxWidth = maxWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? formMetrics.maxWidth
        VStack(alignment: .leading, spacing: theme.spacing.section) {
            ForEach(sections: configuration.content) { section in
                VStack(alignment: .leading, spacing: theme.spacing.xs) {
                    section.header.font(theme.typography.headline).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader)
                    DividedStack { section.content }.padding(theme.spacing.contentPadding).surface(.opaque(.raisedSurface), in: theme.surfaceShape(.card))
                    section.footer.font(theme.typography.footnote).foregroundStyle(theme.colors.secondary)
                }
            }
        }.frame(maxWidth: resolvedMaxWidth, alignment: .leading).frame(maxWidth: .infinity)
    }
}

public struct AdaptiveLabeledContentStyle: LabeledContentStyle {
    @Environment(\.theme) private var theme
    @Environment(\.prefersStackedText) private var prefersStackedText

    public func makeBody(configuration: Configuration) -> some View {
        let stacked = VStackLayout(alignment: .leading, spacing: theme.spacing.xs)
        let layout = prefersStackedText ? LayoutThatFits(stacked) : LayoutThatFits(in: .horizontal, HStackLayout(alignment: .firstTextBaseline, spacing: theme.spacing.md), stacked)

        layout {
            configuration.label.foregroundStyle(theme.colors.secondary)
            configuration.content.foregroundStyle(theme.colors.primary)
        }
    }
}

public struct HeaderDisclosureGroupStyle: DisclosureGroupStyle {
    public enum Target: Hashable, Sendable {
        case header
        case indicator
    }

    let edge: HorizontalEdge
    let target: Target
    let hidesIndicator: Bool

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var isHovered = false

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            switch target {
            case .header: toggle(configuration) { header(configuration) { indicator(configuration) }.contentShape(.rect) }
            case .indicator:
                header(configuration) { toggle(configuration) { indicator(configuration).padding(theme.spacing.xs).contentShape(.rect) }.accessibilityLabel(Text("Options", bundle: .module)) }
            }

            configuration.isExpanded ? configuration.content.padding(.leading, theme.spacing.md) : nil
        }.onHoverIntent { isHovered = $0 }
    }

    private func toggle(_ configuration: Configuration, @ContentBuilder label: () -> some View) -> some View {
        let state: LocalizedStringResource = configuration.isExpanded ? .expanded : .collapsed
        let opening: KeyEquivalent = layoutDirection == .rightToLeft ? .leftArrow : .rightArrow
        return Button {
            expand(!configuration.isExpanded, configuration)
        } label: {
            label()
        }.buttonStyle(.plain).accessibilityAddTraits(target == .header ? .isHeader : []).accessibilityValue(Text(state)).onKeyPress(keys: [.leftArrow, .rightArrow], phases: .down) { press in
            switch (press.heldModifiers.isEmpty, press.key == opening) {
            case (true, let expands) where expands != configuration.isExpanded:
                expand(expands, configuration)
                return .handled
            default: return .ignored
            }
        }
    }

    private func expand(_ isExpanded: Bool, _ configuration: Configuration) { withAnimation(theme.motion.animation(.snappy, policy: motionPolicy)) { configuration.isExpanded = isExpanded } }

    private func header(_ configuration: Configuration, @ContentBuilder indicator: () -> some View) -> some View {
        HStack(spacing: theme.spacing.xs) {
            edge == .leading ? indicator() : nil
            configuration.label.font(theme.typography.headline).foregroundStyle(theme.colors.primary)
            Spacer(minLength: 0)
            edge == .trailing ? indicator() : nil
        }
    }

    private func indicator(_ configuration: Configuration) -> some View {
        Image(systemName: "chevron.right").font(theme.typography.caption).foregroundStyle(theme.colors.secondary).rotationEffect(configuration.isExpanded ? .degrees(90) : .zero)
            .flipsForRightToLeftLayoutDirection(true).motionAnimation(.micro, value: configuration.isExpanded).opacity(hidesIndicator && !isHovered && !configuration.isExpanded ? 0 : 1)
            .accessibilityHidden(target == .header)
    }
}

public struct DividedStack<Content: View>: View {
    private let axis: Axis
    private let spacing: CGFloat?
    private let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline

    public init(axis: Axis = .vertical, spacing: CGFloat? = nil, @ContentBuilder content: () -> Content) {
        self.axis = axis
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        let gap = spacing ?? theme.spacing.item
        let (layout, width, height): (AnyLayout, CGFloat?, CGFloat?) =
            switch axis {
            case .vertical: (AnyLayout(VStackLayout(alignment: .leading, spacing: gap)), nil, hairline)
            case .horizontal: (AnyLayout(HStackLayout(spacing: gap)), hairline, nil)
            }

        Group(subviews: content) { subviews in
            layout {
                ForEach(subviews) { subview in
                    subview
                    subview.id == subviews.last?.id ? nil : Rectangle().fill(theme.colors.borderSubtle).frame(width: width, height: height).zIndex(-1).accessibilityHidden(true)
                }
            }
        }
    }
}

public struct GlassClusterControlGroupStyle: ControlGroupStyle {
    let axis: Axis
    let spacing: CGFloat?
    let shape: ControlShape
    let isInteractive: Bool?

    @Environment(\.theme) private var theme
    @Namespace private var cluster

    public func makeBody(configuration: Configuration) -> some View {
        let gap = spacing ?? theme.spacing.xs + theme.spacing.xxs
        let layout = AnyLayout(along: axis, spacing: gap)
        let outline =
            switch shape {
            case .automatic, .rounded: AnyShape(theme.surfaceShape(.control))
            case .capsule: AnyShape(Capsule())
            case .circle: AnyShape(Circle())
            }

        GlassEffectContainer(spacing: gap) {
            layout {
                ForEach(subviews: configuration.content.buttonStyle(.plain)) { subview in
                    subview.padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(.control(isInteractive: isInteractive), in: outline).glassEffectUnion(
                        id: cluster, namespace: cluster
                    ).glassEffectID(subview.id.hashValue, in: cluster)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var readableFormMetrics: ReadableFormMetrics = .standard }

extension Optional where Wrapped: Hashable {
    public subscript(equals member: Wrapped) -> Bool {
        get { self == member }
        set { self = newValue ? member : self == member ? nil : self }
    }
}

extension GroupBoxStyle where Self == CardGroupBoxStyle { public static func card(tier: SurfaceStyle.Tier = .opaque(.raisedSurface)) -> Self { Self(tier: tier) } }

extension FormStyle where Self == ReadableFormStyle { public static func readable(maxWidth: CGFloat? = nil) -> Self { Self(maxWidth: maxWidth) } }

extension LabeledContentStyle where Self == AdaptiveLabeledContentStyle { public static var adaptive: Self { Self() } }

extension DisclosureGroupStyle where Self == HeaderDisclosureGroupStyle {
    public static var header: Self { Self(edge: .leading, target: .header, hidesIndicator: false) }

    public static func header(edge: HorizontalEdge, target: HeaderDisclosureGroupStyle.Target = .header, hidesIndicator: Bool = false) -> Self {
        Self(edge: edge, target: target, hidesIndicator: hidesIndicator)
    }
}

extension ControlGroupStyle where Self == GlassClusterControlGroupStyle {
    public static func glassCluster(axis: Axis = .horizontal, spacing: CGFloat? = nil, shape: ControlShape = .capsule, isInteractive: Bool? = nil) -> Self {
        Self(axis: axis, spacing: spacing, shape: shape, isInteractive: isInteractive)
    }
}
