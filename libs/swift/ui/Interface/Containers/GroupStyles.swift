public import Appearance
public import CoreFoundation
internal import Motion
internal import Observation
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class DisclosureExpansion<ID: Hashable & Sendable> {
    // --- [STATE]

    public private(set) var expandedIDs: Set<ID>

    public init(expandedIDs: Set<ID> = []) {
        self.expandedIDs = expandedIDs
    }

    // --- [EXPANSION]

    public func isExpanded(_ id: ID) -> Bool {
        expandedIDs.contains(id)
    }

    public func setExpanded(_ expanded: Bool, for id: ID) {
        if expanded {
            expandedIDs.insert(id)
        } else {
            expandedIDs.remove(id)
        }
    }

    public func toggle(_ id: ID) {
        setExpanded(!expandedIDs.contains(id), for: id)
    }

    public func expandAll(_ ids: some Sequence<ID>) {
        expandedIDs.formUnion(ids)
    }

    public func collapseAll() {
        expandedIDs.removeAll()
    }

    public func binding(for id: ID) -> Binding<Bool> {
        Binding(
            get: { self.expandedIDs.contains(id) },
            set: { expanded in self.setExpanded(expanded, for: id) },
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GroupBoxStyle where Self == CardGroupBoxStyle {
    public static var card: Self { Self() }

    public static func card(tier: SurfaceTier = .opaque(.raisedSurface)) -> Self {
        Self(tier: tier)
    }
}

extension FormStyle where Self == ReadableFormStyle {
    public static var readable: Self { Self() }

    public static func readable(maxWidth: CGFloat = 680) -> Self {
        Self(maxWidth: maxWidth)
    }
}

extension LabeledContentStyle where Self == AdaptiveLabeledContentStyle {
    public static var adaptive: Self { Self() }
}

extension DisclosureGroupStyle where Self == HeaderDisclosureGroupStyle {
    public static var header: Self { Self() }
}

extension ControlGroupStyle where Self == GlassClusterControlGroupStyle {
    public static var glassCluster: Self { Self() }

    public static func glassCluster(
        axis: Axis = .horizontal,
        spacing: CGFloat = 6,
        shape: ControlShape = .capsule,
        isInteractive: Bool = true,
    ) -> Self {
        Self(axis: axis, spacing: spacing, shape: shape, isInteractive: isInteractive)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CardGroupBoxStyle: GroupBoxStyle {
    // --- [STATE]

    private let tier: SurfaceTier

    @Environment(\.theme) private var theme

    public init(tier: SurfaceTier = .opaque(.raisedSurface)) {
        self.tier = tier
    }

    // --- [BODY]

    public func makeBody(configuration: Configuration) -> some View {
        let shape = theme.radii.concentricShape(tier: .card)

        VStack(alignment: .leading, spacing: theme.spacing.item) {
            configuration.label
                .font(theme.typography.headline)
                .foregroundStyle(theme.colors.primary)
            configuration.content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(theme.spacing.contentPadding)
        .surface(tier, in: shape)
    }
}

public struct ReadableFormStyle: FormStyle {
    // --- [STATE]

    private let maxWidth: CGFloat

    @Environment(\.theme) private var theme

    public init(maxWidth: CGFloat = 680) {
        self.maxWidth = maxWidth.isFinite && maxWidth > 0 ? maxWidth : 680
    }

    // --- [BODY]

    public func makeBody(configuration: Configuration) -> some View {
        let shape = theme.radii.concentricShape(tier: .card)

        Group(sections: configuration.content) { sections in
            VStack(alignment: .leading, spacing: theme.spacing.section) {
                ForEach(sections) { section in
                    VStack(alignment: .leading, spacing: theme.spacing.xs) {
                        if !section.header.isEmpty {
                            section.header
                                .font(theme.typography.headline)
                                .foregroundStyle(theme.colors.primary)
                        }
                        DividedStack(spacing: theme.spacing.item) {
                            section.content
                        }
                        .padding(theme.spacing.contentPadding)
                        .surface(.opaque(.raisedSurface), in: shape)
                        if !section.footer.isEmpty {
                            section.footer
                                .font(theme.typography.footnote)
                                .foregroundStyle(theme.colors.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

public struct AdaptiveLabeledContentStyle: LabeledContentStyle {
    // --- [STATE]

    @Environment(\.theme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init() {}

    // --- [BODY]

    public func makeBody(configuration: Configuration) -> some View {
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? LayoutThatFits(VStackLayout(alignment: .leading, spacing: theme.spacing.xs))
            : LayoutThatFits(
                in: .horizontal,
                HStackLayout(alignment: .firstTextBaseline, spacing: theme.spacing.md),
                VStackLayout(alignment: .leading, spacing: theme.spacing.xs),
            )

        layout {
            configuration.label
                .foregroundStyle(theme.colors.secondary)
            configuration.content
                .foregroundStyle(theme.colors.primary)
        }
    }
}

public struct HeaderDisclosureGroupStyle: DisclosureGroupStyle {
    // --- [STATE]

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.layoutDirection) private var layoutDirection

    public init() {}

    // --- [BODY]

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Button {
                let animation = theme.motion.animation(for: .snappy, policy: motionPolicy)
                withAnimation(animation) {
                    configuration.isExpanded.toggle()
                }
            } label: {
                HStack(spacing: theme.spacing.xs) {
                    Image(systemName: "chevron.forward")
                        .font(theme.typography.caption)
                        .foregroundStyle(theme.colors.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? (layoutDirection == .rightToLeft ? -90 : 90) : 0))
                        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: configuration.isExpanded)
                        .accessibilityHidden(true)
                    configuration.label
                        .font(theme.typography.headline)
                        .foregroundStyle(theme.colors.primary)
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if configuration.isExpanded {
                configuration.content
                    .padding(.leading, theme.spacing.md)
            }
        }
    }
}

public struct DividedStack<Content: View>: View {
    // --- [STATE]

    private let axis: Axis
    private let spacing: CGFloat
    private let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength

    public init(
        axis: Axis = .vertical,
        spacing: CGFloat = 8,
        @ContentBuilder content: () -> Content,
    ) {
        self.axis = axis
        self.spacing = spacing.isFinite ? max(0, spacing) : 8
        self.content = content()
    }

    // --- [BODY]

    public var body: some View {
        Group(subviews: content) { subviews in
            let lastID = subviews.last?.id
            let layout =
                switch axis {
                    case .vertical: AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
                    case .horizontal: AnyLayout(HStackLayout(alignment: .center, spacing: spacing))
                }
            layout {
                ForEach(subviews) { subview in
                    subview
                    if subview.id != lastID {
                        Rectangle()
                            .fill(theme.colors.borderSubtle)
                            .frame(
                                width: axis == .horizontal ? pixelLength : nil,
                                height: axis == .vertical ? pixelLength : nil,
                            )
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }
}

public struct GlassClusterControlGroupStyle: ControlGroupStyle {
    // --- [STATE]

    private let axis: Axis
    private let spacing: CGFloat
    private let shape: ControlShape
    private let isInteractive: Bool

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Namespace private var clusterNamespace

    public init(
        axis: Axis = .horizontal,
        spacing: CGFloat = 6,
        shape: ControlShape = .capsule,
        isInteractive: Bool = true,
    ) {
        self.axis = axis
        self.spacing = spacing.isFinite ? max(0, spacing) : 6
        self.shape = shape
        self.isInteractive = isInteractive
    }

    // --- [BODY]

    @ContentBuilder
    public func makeBody(configuration: Configuration) -> some View {
        switch shape {
            case .automatic, .rounded:
                cluster(configuration, in: theme.radii.concentricShape(tier: .control))
            case .capsule: cluster(configuration, in: Capsule())
            case .circle: cluster(configuration, in: Circle())
        }
    }

    private func cluster(_ configuration: Configuration, in outline: some Shape) -> some View {
        let layout =
            switch axis {
                case .horizontal: AnyLayout(HStackLayout(spacing: spacing))
                case .vertical: AnyLayout(VStackLayout(spacing: spacing))
            }

        return GlassEffectContainer(spacing: spacing) {
            Group(subviews: configuration.content) { subviews in
                layout {
                    ForEach(subviews) { subview in
                        subview
                            .buttonStyle(.plain)
                            .padding(.horizontal, theme.spacing.sm)
                            .padding(.vertical, theme.spacing.xs)
                            .glassEffect(.regular.interactive(isEnabled && isInteractive), in: outline)
                            .glassEffectUnion(id: "glass-cluster", namespace: clusterNamespace)
                            .contentShape([.interaction, .focusEffect], outline)
                    }
                }
            }
        }
    }
}
