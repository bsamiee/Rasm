public import CoreFoundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ReadableFormMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var maxWidth: CGFloat

    public init(maxWidth: CGFloat = 680) { self.maxWidth = maxWidth.isFinite && maxWidth > 0 ? maxWidth : 680 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var readableFormMetrics: ReadableFormMetrics = .standard }

extension Set {
    public subscript(contains member: Element) -> Bool {
        get { contains(member) }
        set { formSymmetricDifference(contains(member) == newValue ? [] : [member]) }
    }
}

extension GroupBoxStyle where Self == CardGroupBoxStyle { public static func card(tier: SurfaceTier = .opaque(.raisedSurface)) -> Self { Self(tier: tier) } }

extension FormStyle where Self == ReadableFormStyle { public static func readable(maxWidth: CGFloat? = nil) -> Self { Self(maxWidth: maxWidth) } }

extension LabeledContentStyle where Self == AdaptiveLabeledContentStyle { public static var adaptive: Self { Self() } }

extension DisclosureGroupStyle where Self == HeaderDisclosureGroupStyle { public static var header: Self { Self() } }

extension ControlGroupStyle where Self == GlassClusterControlGroupStyle {
    public static func glassCluster(axis: Axis = .horizontal, spacing: CGFloat? = nil, shape: ControlShape = .capsule, interactivity: SurfaceInteractivity = .automatic) -> Self {
        Self(axis: axis, spacing: spacing, shape: shape, interactivity: interactivity)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CardGroupBoxStyle: GroupBoxStyle {
    let tier: SurfaceTier

    @Environment(\.theme) private var theme

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            configuration.label.font(theme.typography.headline).foregroundStyle(theme.colors.primary)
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
                    section.header.font(theme.typography.headline).foregroundStyle(theme.colors.primary)
                    DividedStack { section.content }.padding(theme.spacing.contentPadding).surface(.opaque(.raisedSurface), in: theme.surfaceShape(.card))
                    section.footer.font(theme.typography.footnote).foregroundStyle(theme.colors.secondary)
                }
            }
        }.frame(maxWidth: resolvedMaxWidth, alignment: .leading).frame(maxWidth: .infinity)
    }
}

public struct AdaptiveLabeledContentStyle: LabeledContentStyle {
    @Environment(\.theme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public func makeBody(configuration: Configuration) -> some View {
        let stacked = VStackLayout(alignment: .leading, spacing: theme.spacing.xs)
        let layout = dynamicTypeSize.isAccessibilitySize ? LayoutThatFits(stacked) : LayoutThatFits(in: .horizontal, HStackLayout(alignment: .firstTextBaseline, spacing: theme.spacing.md), stacked)

        layout {
            configuration.label.foregroundStyle(theme.colors.secondary)
            configuration.content.foregroundStyle(theme.colors.primary)
        }
    }
}

public struct HeaderDisclosureGroupStyle: DisclosureGroupStyle {
    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Button {
                withAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy)) { configuration.isExpanded.toggle() }
            } label: {
                HStack(spacing: theme.spacing.xs) {
                    Image(systemName: "chevron.right").font(theme.typography.caption).foregroundStyle(theme.colors.secondary).rotationEffect(configuration.isExpanded ? .degrees(90) : .zero)
                        .flipsForRightToLeftLayoutDirection(true).motionAnimation(.micro, value: configuration.isExpanded).accessibilityHidden(true)
                    configuration.label.font(theme.typography.headline).foregroundStyle(theme.colors.primary)
                    Spacer(minLength: 0)
                }.contentShape(.rect)
            }.buttonStyle(.plain)

            configuration.isExpanded ? configuration.content.padding(.leading, theme.spacing.md) : nil
        }
    }
}

public struct DividedStack<Content: View>: View {
    private let axis: Axis
    private let spacing: CGFloat?
    private let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.effectiveColorSchemeContrast) private var contrast

    public init(axis: Axis = .vertical, spacing: CGFloat? = nil, @ContentBuilder content: () -> Content) {
        self.axis = axis
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        let gap = spacing ?? theme.spacing.item
        let hairline = hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast)
        let (layout, width, height): (AnyLayout, CGFloat?, CGFloat?) =
            switch axis {
            case .vertical: (AnyLayout(VStackLayout(alignment: .leading, spacing: gap)), nil, hairline)
            case .horizontal: (AnyLayout(HStackLayout(spacing: gap)), hairline, nil)
            }

        Group(subviews: content) { subviews in
            layout {
                ForEach(subviews) { subview in
                    subview
                    subview.id == subviews.last?.id ? nil : Rectangle().fill(theme.colors.borderSubtle).frame(width: width, height: height).accessibilityHidden(true)
                }
            }
        }
    }
}

public struct GlassClusterControlGroupStyle: ControlGroupStyle {
    let axis: Axis
    let spacing: CGFloat?
    let shape: ControlShape
    let interactivity: SurfaceInteractivity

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
                ForEach(subviews: configuration.content) { subview in
                    subview.buttonStyle(.plain).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs).surface(.control(interactivity: interactivity), in: outline)
                        .glassEffectUnion(id: cluster, namespace: cluster)
                }
            }
        }
    }
}
