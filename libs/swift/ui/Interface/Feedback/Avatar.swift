internal import Algorithms
internal import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct AvatarMetrics: Hashable, Sendable {
    public var initialsFontScale: CGFloat = 0.38
    public var initialsMinimumScaleFactor: CGFloat = 0.7
    public var placeholderSymbolScale: CGFloat = 0.44
    public var presenceIndicatorScale: CGFloat = 1.0 / 3.0
    public var stackOverlap: CGFloat = 0.28
    public var overflowMinimumScaleFactor: CGFloat = 0.5
    public var corners: CornerRadii.Tier = .pill
    public var presenceAnchor: UnitPoint = .bottomTrailing
    public var placeholderSymbol: String = "person.fill"
    public var initialsDesign: Font.Design = .rounded
    public var fallbackLength: Int = 2
    public var presence: [Presence: StatusStyle] = [:]

    public subscript(_ state: Presence) -> StatusStyle {
        get { presence[state] ?? state.style }
        set { presence[state] = newValue }
    }
}

public enum Presence: String, CaseIterable, Codable, Sendable {
    case online
    case away
    case busy
    case offline

    fileprivate var style: StatusStyle {
        switch self {
        case .online: StatusStyle(role: .success, symbol: .init("circle.fill"), label: .online)
        case .away: StatusStyle(role: .warning, symbol: .init("clock.fill"), label: .away)
        case .busy: StatusStyle(role: .destructive, symbol: .init("minus.circle.fill"), label: .busy)
        case .offline: StatusStyle(role: .muted, symbol: .init("circle"), label: .offline)
        }
    }
}

public struct Avatar<Artwork: View>: View {
    private let name: String
    private let initials: String?
    private let presence: Presence?
    private let tint: AdaptiveColor?
    private let seed: String?
    private let diameter: CGFloat?
    private let artwork: Artwork?

    @Environment(\.locale) private var locale
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    private var sizing = AvatarSizing()

    public init(
        _ name: String, initials: String? = nil, presence: Presence? = nil, tint: AdaptiveColor? = nil, seed: String? = nil, diameter: CGFloat? = nil,
        @ContentBuilder artwork: () -> Artwork? = { EmptyView?.none }
    ) {
        self.name = name
        self.initials = initials
        self.presence = presence
        self.tint = tint
        self.seed = seed
        self.diameter = diameter
        self.artwork = artwork()
    }

    public init(_ name: String, image: Image?, initials: String? = nil, presence: Presence? = nil, tint: AdaptiveColor? = nil, seed: String? = nil, diameter: CGFloat? = nil) where Artwork == Image {
        self.init(name, initials: initials, presence: presence, tint: tint, seed: seed, diameter: diameter) { image?.resizable() }
    }

    private var monogram: String {
        initials ?? (try? PersonNameComponents(name))?.formatted(.name(style: .abbreviated).locale(locale)) ?? name.prefix(max(0, sizing.theme.avatar.fallbackLength)).uppercased(with: locale)
    }

    private var derivedTint: AdaptiveColor {
        let colors = sizing.theme.colors.chartSeries
        let hash: UInt64 = (seed ?? name).lowercased().utf8.reduce(14_695_981_039_346_656_037) { state, byte in (state ^ UInt64(byte)) &* 1_099_511_628_211 }
        return colors.isEmpty ? sizing.theme.colors.accent : colors[Int(hash % UInt64(colors.count))]
    }

    public var body: some View {
        let theme = sizing.theme
        let metrics = theme.avatar
        let presence = presence.map { metrics[$0] }
        let size = sizing.diameter(diameter)
        let tint = tint ?? derivedTint
        let ink = theme.colors.foreground(theme.colors.primary, on: tint)
        let shape = theme.surfaceShape(metrics.corners)

        ZStack {
            shape.fill(tint)
            switch (artwork, artwork == nil ? monogram : "") {
            case (let artwork?, _): artwork.scaledToFill().frame(width: size, height: size)
            case (nil, ""): SystemSymbol(metrics.placeholderSymbol).resolved.image.font(.system(size: size * metrics.placeholderSymbolScale)).foregroundStyle(ink).accessibilityHidden(true)
            case (nil, let monogram):
                Text(verbatim: monogram).lineLimit(1).minimumScaleFactor(metrics.initialsMinimumScaleFactor).font(
                    .system(size: size * metrics.initialsFontScale, weight: .semibold, design: metrics.initialsDesign)
                ).foregroundStyle(ink)
            }
        }.frame(width: size, height: size).clipShape(shape).hairlineBorder(theme.colors.borderSubtle, in: shape).overlay(alignment: metrics.presenceAnchor.alignment) {
            presence.map { traits in
                let symbol = differentiateWithoutColor ? traits.symbol : nil
                let dot = min(size, max(hairline, (size * metrics.presenceIndicatorScale).rounded(toPixel: pixelLength)))
                return ZStack {
                    Circle().fill(theme.colors.surface)
                    switch symbol {
                    case let symbol?: symbol.resolved.image.font(.system(size: max(hairline, dot - 2 * hairline))).accessibilityHidden(true)
                    case nil: Circle().inset(by: hairline)
                    }
                }.foregroundStyle(theme.colors.foreground(theme.colors[traits.role], on: theme.colors.surface, requirement: .ui)).frame(width: dot, height: dot)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(name.isEmpty ? Text(.avatar) : Text(verbatim: name)).accessibilityValue(
            presence.map { Text($0.label) } ?? Text(verbatim: ""), isEnabled: presence != nil)
    }
}

public struct AvatarStack<Person: Identifiable, Content: View>: View {
    private let people: [Person]
    private let maximumVisible: Int?
    private let diameter: CGFloat?
    private let overlap: CGFloat?
    private let content: (Person) -> Content

    @Environment(\.pixelLength) private var pixelLength

    private var sizing = AvatarSizing()

    public init(_ people: some RandomAccessCollection<Person>, maximumVisible: Int? = nil, diameter: CGFloat? = nil, overlap: CGFloat? = nil, @ContentBuilder content: @escaping (Person) -> Content) {
        self.people = people.uniqued(on: \.id)
        self.maximumVisible = maximumVisible
        self.diameter = diameter
        self.overlap = overlap
        self.content = content
    }

    public var body: some View {
        let theme = sizing.theme
        let metrics = theme.avatar
        let count = people.count
        let limit = min(count, max(0, maximumVisible ?? count))
        let slots = limit + (limit < count ? 1 : 0)
        let size = sizing.diameter(diameter)
        let share = min(1, overlap?.nonnegativeFinite ?? metrics.stackOverlap.nonnegativeFinite ?? 0)
        let step = max(pixelLength, size - (size * share).rounded(toPixel: pixelLength))

        switch count {
        case 0: EmptyView()
        default:
            AvatarStrip(diameter: size, step: step, slots: slots) {
                GeometryReader { geometry in
                    let available = (max(0, geometry.size.width - size) / step).rounded(.down) + 1
                    let fitting = min(slots, Int(exactly: available) ?? slots)
                    let visible = fitting < count ? min(limit, fitting - 1) : limit
                    let overflow = count - visible
                    let shape = theme.surfaceShape(metrics.corners)

                    HStack(spacing: step - size) {
                        Group {
                            ForEach(people.prefix(visible)) { person in content(person) }
                            overflow > 0
                                ? Text("+\(overflow)", bundle: .module).font(theme.typography.caption.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(
                                    metrics.overflowMinimumScaleFactor
                                ).padding(.horizontal, pixelLength).foregroundStyle(theme.colors.secondary).frame(width: size, height: size).background(theme.colors.raisedSurface, in: shape)
                                    .accessibilityLabel(Text("\(overflow) more", bundle: .module)) : nil
                        }.hairlineBorder(theme.colors.surface, in: shape)
                    }
                }
            }.environment(\.avatarDiameter, size).accessibilityElement(children: .contain)
        }
    }
}

private struct AvatarStrip: Layout {
    let diameter: CGFloat
    let step: CGFloat
    let slots: Int

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        let ideal = diameter + CGFloat(slots - 1) * step
        return CGSize(width: max(diameter, min(ideal, proposal.width ?? ideal)), height: diameter)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

private struct AvatarSizing: DynamicProperty {
    @Environment(\.theme) var theme
    @Environment(\.avatarDiameter) private var inherited
    @Environment(\.controlSize) private var controlSize
    @Environment(\.fontResolutionContext) private var fontContext

    func diameter(_ explicit: CGFloat?) -> CGFloat { explicit?.positiveFinite ?? inherited?.positiveFinite ?? naturalDiameter }

    private var naturalDiameter: CGFloat {
        let spacing = theme.spacing
        let metrics: (role: Typography.Role, padding: CGFloat) =
            switch controlSize {
            case .mini: (.caption2, spacing.xs)
            case .small: (.caption, spacing.sm)
            case .large: (.title3, spacing.md)
            case .extraLarge: (.title2, spacing.lg)
            case .regular, _: (.body, spacing.sm)
            }
        let size = theme.typography.font(for: metrics.role).resolve(in: fontContext).pointSize
        return (size + 2 * metrics.padding).positiveFinite ?? size
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var avatarDiameter: CGFloat? }
