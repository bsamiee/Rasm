public import Appearance
public import Foundation
internal import Motion
internal import Observation
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class DisclosureExpansion<ID: Hashable & Sendable> {
    public private(set) var expandedIDs: Set<ID>

    public init(expandedIDs: Set<ID> = []) {
        self.expandedIDs = expandedIDs
    }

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

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CardGroupBoxStyle: GroupBoxStyle {
    private let tier: SurfaceTier

    @Environment(\.theme) private var theme

    public init(tier: SurfaceTier = .opaque(.raisedSurface)) {
        self.tier = tier
    }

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
    private let maxWidth: CGFloat

    @Environment(\.theme) private var theme

    public init(maxWidth: CGFloat = 680) {
        self.maxWidth = maxWidth.isFinite && maxWidth > 0 ? maxWidth : 680
    }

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
    @Environment(\.theme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init() {}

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
                .frame(maxWidth: .infinity, alignment: .leading)
            configuration.content
                .foregroundStyle(theme.colors.primary)
        }
    }
}

public struct HeaderDisclosureGroupStyle: DisclosureGroupStyle {
    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Button {
                let animation = theme.motion.animation(for: .snappy, policy: motionPolicy)
                withAnimation(animation) {
                    configuration.isExpanded.toggle()
                }
            } label: {
                HStack(spacing: theme.spacing.xs) {
                    Image(systemName: "chevron.right")
                        .font(theme.typography.caption)
                        .foregroundStyle(theme.colors.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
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

public struct CompactEmptyState<Actions: View>: View {
    private let title: LocalizedStringResource
    private let systemImage: String
    private let description: LocalizedStringResource?
    private let actions: Actions

    @Environment(\.theme) private var theme

    public init(
        _ title: LocalizedStringResource,
        systemImage: String,
        description: LocalizedStringResource? = nil,
        @ContentBuilder actions: () -> Actions = { EmptyView() },
    ) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
        self.actions = actions()
    }

    public var body: some View {
        ContentUnavailableView {
            Label {
                Text(title)
                    .font(theme.typography.headline)
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(theme.colors.secondary)
            }
        } description: {
            if let description {
                Text(description)
                    .font(theme.typography.callout)
                    .foregroundStyle(theme.colors.secondary)
            }
        } actions: {
            actions
        }
        .padding(theme.spacing.contentPadding)
    }
}
