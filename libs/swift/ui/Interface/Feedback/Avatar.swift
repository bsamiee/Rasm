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
}

public enum Presence: String, CaseIterable, Codable, Sendable {
    case online
    case away
    case busy
    case offline

    fileprivate var traits: (role: SolvedColorScheme.Role, symbol: String, label: LocalizedStringResource) {
        switch self {
        case .online: (.success, "circle.fill", LocalizedStringResource("Online", bundle: .module))
        case .away: (.warning, "clock.fill", LocalizedStringResource("Away", bundle: .module))
        case .busy: (.destructive, "minus.circle.fill", LocalizedStringResource("Busy", bundle: .module))
        case .offline: (.muted, "circle", LocalizedStringResource("Offline", bundle: .module))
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

    @Environment(\.theme) private var theme
    @Environment(\.theme.avatar) private var metrics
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

    private var monogram: String { initials ?? (try? PersonNameComponents(name))?.formatted(.name(style: .abbreviated).locale(locale)) ?? name.prefix(2).uppercased(with: locale) }

    private var derivedTint: AdaptiveColor {
        let colors = theme.colors.chartSeries
        let hash = (seed ?? name).lowercased().utf8.reduce(14_695_981_039_346_656_037 as UInt64) { state, byte in (state ^ UInt64(byte)) &* 1_099_511_628_211 }
        return colors.isEmpty ? theme.colors.accent : colors[Int(hash % UInt64(colors.count))]
    }

    public var body: some View {
        let size = sizing.diameter(diameter)
        let tint = tint ?? derivedTint
        let ink = theme.colors.foreground(theme.colors.primary, on: tint)

        ZStack {
            Circle().fill(tint)
            switch (artwork, monogram) {
            case (let artwork?, _): artwork.scaledToFill().frame(width: size, height: size).clipShape(Circle())
            case (nil, ""): Image(systemName: "person.fill").font(.system(size: size * metrics.placeholderSymbolScale)).foregroundStyle(ink)
            case (nil, let monogram):
                Text(verbatim: monogram).lineLimit(1).minimumScaleFactor(metrics.initialsMinimumScaleFactor).font(.system(size: size * metrics.initialsFontScale, weight: .semibold, design: .rounded))
                    .foregroundStyle(ink)
            }
        }.frame(width: size, height: size).clipShape(Circle()).hairlineBorder(theme.colors.borderSubtle, in: Circle()).overlay(alignment: .bottomTrailing) {
            presence.map { presence in
                let traits = presence.traits
                let symbol = differentiateWithoutColor ? traits.symbol : nil
                let dot = min(size, max(hairline, (size * metrics.presenceIndicatorScale).rounded(toPixel: pixelLength)))
                return ZStack {
                    Circle().fill(theme.colors.surface)
                    switch symbol {
                    case let symbol?: Image(systemName: symbol).font(.system(size: max(hairline, dot - 2 * hairline))).accessibilityHidden(true)
                    case nil: Circle().inset(by: hairline)
                    }
                }.foregroundStyle(theme.colors.foreground(theme.colors[traits.role], on: theme.colors.surface, requirement: .ui)).frame(width: dot, height: dot)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(name.isEmpty ? Text("Avatar", bundle: .module) : Text(verbatim: name)).accessibilityValue(
            presence.map { presence in Text(presence.traits.label) } ?? Text(verbatim: ""), isEnabled: presence != nil)
    }
}

public struct AvatarStack<Person: Identifiable, Content: View>: View {
    private let people: [Person]
    private let maximumVisible: Int?
    private let diameter: CGFloat?
    private let overlap: CGFloat?
    private let content: (Person) -> Content

    @Environment(\.theme) private var theme
    @Environment(\.theme.avatar) private var metrics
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
        let count = people.count
        let limit = min(count, max(0, maximumVisible ?? count))
        let slots = limit + (limit < count ? 1 : 0)
        let size = sizing.diameter(diameter)
        let depth = min(max(0, size - pixelLength), (size * (overlap ?? metrics.stackOverlap)).rounded(toPixel: pixelLength))
        let step = size - depth
        let idealWidth = size + CGFloat(max(0, slots - 1)) * step

        switch count {
        case 0: EmptyView()
        default:
            GeometryReader { geometry in
                let available = (max(0, geometry.size.width - size) / step).rounded(.down) + 1
                let fitting = Int(min(CGFloat(slots), available))
                let visible = fitting < count ? min(limit, fitting - 1) : limit
                let overflow = count - visible
                let shape = Circle()

                HStack(spacing: -depth) {
                    Group {
                        ForEach(people.prefix(visible)) { person in content(person) }
                        overflow > 0
                            ? Text("+\(overflow)", bundle: .module).font(theme.typography.caption.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(
                                metrics.overflowMinimumScaleFactor
                            ).padding(.horizontal, pixelLength).foregroundStyle(theme.colors.secondary).frame(width: size, height: size).background(theme.colors.raisedSurface, in: shape)
                                .accessibilityLabel(Text("\(overflow) more", bundle: .module)) : nil
                    }.hairlineBorder(theme.colors.surface, in: shape)
                }
            }.frame(minWidth: size, idealWidth: idealWidth, maxWidth: idealWidth, alignment: .leading).frame(height: size).environment(\.avatarDiameter, size).accessibilityElement(children: .contain)
        }
    }
}

private struct AvatarSizing: DynamicProperty {
    @Environment(\.theme) private var theme
    @Environment(\.avatarDiameter) private var inherited
    @Environment(\.controlSize) private var controlSize
    @Environment(\.fontResolutionContext) private var fontContext

    func diameter(_ explicit: CGFloat?) -> CGFloat {
        let spacing = theme.spacing
        let metrics: (role: Typography.Role, padding: CGFloat) =
            switch controlSize {
            case .mini: (.caption2, spacing.xs)
            case .small: (.caption, spacing.sm)
            case .large: (.title3, spacing.md)
            case .extraLarge: (.title2, spacing.lg)
            case .regular, _: (.body, spacing.sm)
            }
        return explicit ?? inherited ?? (theme.typography.font(for: metrics.role).resolve(in: fontContext).pointSize + 2 * metrics.padding)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var avatarDiameter: CGFloat? }
