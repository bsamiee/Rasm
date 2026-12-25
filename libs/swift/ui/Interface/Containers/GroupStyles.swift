public import Color
public import CoreFoundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ReadableFormMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var maxWidth: CGFloat
    public var contentLimit: CGFloat?

    public init(maxWidth: CGFloat = 680, contentLimit: CGFloat? = 0.5) { (self.maxWidth, self.contentLimit) = (maxWidth.positiveFinite ?? 680, contentLimit) }
}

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

public struct ReadableFormStyle: FormStyle {
    let maxWidth: CGFloat?

    @Environment(\.theme) private var theme
    @Environment(\.readableFormMetrics) private var formMetrics

    public func makeBody(configuration: Configuration) -> some View {
        let resolvedMaxWidth = maxWidth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? formMetrics.maxWidth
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

private struct LabeledRowLayout: Layout {
    private struct Part {
        let view: LayoutSubview
        let proposal: ProposedViewSize
        let dimensions: ViewDimensions

        init(_ view: LayoutSubview, width: CGFloat?, height: CGFloat?) {
            (self.view, proposal) = (view, ProposedViewSize(width: width, height: height))
            dimensions = view.dimensions(in: proposal)
        }

        var above: CGFloat { dimensions[VerticalAlignment.firstTextBaseline] }
        var below: CGFloat { dimensions.height - above }
    }

    let contentLimit: CGFloat
    let spacing: CGFloat

    private func parts(in proposal: ProposedViewSize, of subviews: Subviews) -> (label: Part, content: Part) {
        let available: CGFloat? = proposal.width.flatMap { width in width.isFinite ? max(0, width - spacing) : nil }
        let limit: CGFloat? = available.map { width in
            let narrowestLabel = subviews[0].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width
            return min(width * contentLimit, max(0, width - narrowestLabel))
        }
        let content = Part(subviews[1], width: limit, height: proposal.height)
        return (Part(subviews[0], width: available.map { width in max(0, width - content.dimensions.width) }, height: proposal.height), content)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let (label, content) = parts(in: proposal, of: subviews)
        let ideal = label.dimensions.width + spacing + content.dimensions.width
        return CGSize(width: proposal.width.flatMap { width in width.isFinite ? width : nil } ?? ideal, height: max(label.above, content.above) + max(label.below, content.below))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let (label, content) = parts(in: proposal, of: subviews)
        let baseline = bounds.minY + max(label.above, content.above)
        label.view.place(at: CGPoint(x: bounds.minX, y: baseline - label.above), proposal: label.proposal)
        content.view.place(at: CGPoint(x: bounds.maxX - content.dimensions.width, y: baseline - content.above), proposal: content.proposal)
    }
}

public struct AdaptiveLabeledContentStyle: LabeledContentStyle {
    let contentLimit: CGFloat?

    @Environment(\.theme) private var theme
    @Environment(\.prefersStackedText) private var prefersStackedText

    public func makeBody(configuration: Configuration) -> some View {
        let stacked = VStackLayout(alignment: .leading, spacing: theme.spacing.xs)
        let label = configuration.label.foregroundStyle(theme.colors.secondary)
        let content = configuration.content.foregroundStyle(theme.colors.primary)
        switch contentLimit?.positiveFinite {
        case let limit?:
            let layout = prefersStackedText ? AnyLayout(stacked) : AnyLayout(LabeledRowLayout(contentLimit: limit, spacing: theme.spacing.md))
            layout {
                VStack(alignment: .leading, spacing: theme.spacing.xxs) { label }
                HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) { content }
            }
        case nil:
            let layout = prefersStackedText ? LayoutThatFits(stacked) : LayoutThatFits(in: .horizontal, HStackLayout(alignment: .firstTextBaseline, spacing: theme.spacing.md), stacked)
            layout {
                label
                content
            }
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
            case .indicator: header(configuration) { toggle(configuration) { indicator(configuration).padding(theme.spacing.xs).contentShape(.rect) }.accessibilityLabel(Text(.options)) }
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
            configuration.label.textRole(.headline).foregroundStyle(theme.colors.primary)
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
    private let insets: EdgeInsets
    private let content: Content

    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline

    public init(axis: Axis = .vertical, spacing: CGFloat? = nil, insets: EdgeInsets = EdgeInsets(), @ContentBuilder content: () -> Content) {
        self.axis = axis
        self.spacing = spacing
        self.insets = insets
        self.content = content()
    }

    public var body: some View {
        let gap = spacing ?? theme.spacing.item
        let (layout, width, height, ends): (AnyLayout, CGFloat?, CGFloat?, (first: Edge, last: Edge)) =
            switch axis {
            case .vertical: (AnyLayout(VStackLayout(alignment: .leading, spacing: 0)), nil, hairline, (.top, .bottom))
            case .horizontal: (AnyLayout(HStackLayout(spacing: 0)), hairline, nil, (.leading, .trailing))
            }

        Group(subviews: content) { subviews in
            layout {
                ForEach(subviews) { subview in
                    let isLast = subview.id == subviews.last?.id
                    let toLines: [Edge: CGFloat] = [ends.first: subview.id == subviews.first?.id ? nil : gap, ends.last: isLast ? nil : gap].compactMapValues(\.self)
                    subview.padding(insets.replacing(toLines).replacing(subview.containerValues.rowInsets))
                    isLast
                        ? nil
                        : Rectangle().fill(theme.colors.borderSubtle).frame(width: width, height: height).padding(insets.replacing([ends.first: 0, ends.last: 0])).zIndex(-1).accessibilityHidden(true)
                }
            }
        }
    }
}

public struct GlassClusterControlGroupStyle: ControlGroupStyle {
    let axis: Axis
    let spacing: CGFloat?
    let outline: AnyShape
    let isInteractive: Bool?

    @Environment(\.theme) private var theme
    @Namespace private var cluster

    public func makeBody(configuration: Configuration) -> some View {
        let gap = spacing ?? theme.spacing.xs + theme.spacing.xxs
        let layout = AnyLayout(along: axis, spacing: gap)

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

extension ContainerValues {
    @Entry var rowInsets: [Edge: CGFloat] = [:]

    fileprivate subscript(rowInset edges: Edge.Set.RawValue) -> CGFloat? {
        get { Edge.allCases.first { Edge.Set(rawValue: edges).contains(Edge.Set($0)) }.flatMap { rowInsets[$0] } }
        set { Edge.allCases.filter { Edge.Set(rawValue: edges).contains(Edge.Set($0)) }.forEach { rowInsets[$0] = newValue } }
    }
}

extension EdgeInsets {
    func replacing(_ lengths: [Edge: CGFloat]) -> Self {
        Self(top: lengths[.top] ?? top, leading: lengths[.leading] ?? leading, bottom: lengths[.bottom] ?? bottom, trailing: lengths[.trailing] ?? trailing)
    }
}

extension View { public func rowInsets(_ edges: Edge.Set = .all, _ length: CGFloat?) -> some View { containerValue(\.[rowInset: edges.rawValue], length) } }

extension GroupBoxStyle where Self == CardGroupBoxStyle { public static func card(tier: SurfaceStyle.Tier = .opaque(.raisedSurface)) -> Self { Self(tier: tier) } }

extension FormStyle where Self == ReadableFormStyle { public static func readable(maxWidth: CGFloat? = nil) -> Self { Self(maxWidth: maxWidth) } }

extension LabeledContentStyle where Self == AdaptiveLabeledContentStyle {
    public static var adaptive: Self { adaptive() }

    public static func adaptive(contentLimit: CGFloat? = nil) -> Self { Self(contentLimit: contentLimit) }
}

extension DisclosureGroupStyle where Self == HeaderDisclosureGroupStyle {
    public static var header: Self { Self(edge: .leading, target: .header, hidesIndicator: false) }

    public static func header(edge: HorizontalEdge, target: HeaderDisclosureGroupStyle.Target = .header, hidesIndicator: Bool = false) -> Self {
        Self(edge: edge, target: target, hidesIndicator: hidesIndicator)
    }
}

extension ControlGroupStyle where Self == GlassClusterControlGroupStyle {
    public static func glassCluster(axis: Axis = .horizontal, spacing: CGFloat? = nil, in outline: some Shape = Capsule(), isInteractive: Bool? = nil) -> Self {
        Self(axis: axis, spacing: spacing, outline: AnyShape(outline), isInteractive: isInteractive)
    }
}
