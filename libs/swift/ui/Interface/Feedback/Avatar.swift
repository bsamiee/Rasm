internal import Algorithms
internal import Color
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct AvatarDescriptor: Hashable, Sendable {
    public enum Tint: Hashable, Sendable {
        case derived(seed: String? = nil)
        case custom(AdaptiveColor)
    }

    public enum Presence: String, CaseIterable, Codable, Sendable {
        case online
        case away
        case busy
        case offline

        fileprivate var traits: (role: Palette.Role, symbol: String, label: LocalizedStringResource) {
            switch self {
            case .online: (.success, "circle.fill", LocalizedStringResource("Online", bundle: .module))
            case .away: (.warning, "clock.fill", LocalizedStringResource("Away", bundle: .module))
            case .busy: (.destructive, "minus.circle.fill", LocalizedStringResource("Busy", bundle: .module))
            case .offline: (.muted, "circle", LocalizedStringResource("Offline", bundle: .module))
            }
        }
    }

    fileprivate let name: String
    fileprivate let initials: String?
    fileprivate let presence: Presence?
    fileprivate let tint: Tint

    public init(name: String, initials: String? = nil, presence: Presence? = nil, tint: Tint = .derived()) {
        let words = name.split { character in character.isWhitespace || "-_".contains(character) }
        let monogram = words.first.map { first in words.dropFirst().last.map { last in first.prefix(1) + last.prefix(1) } ?? first.prefix(2) }
        let supplied = initials.map { value in value.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { value in value.isEmpty ? nil : value.prefix(2) }
        self.name = name
        self.initials = (supplied ?? monogram)?.uppercased()
        self.presence = presence
        self.tint =
            switch tint {
            case .custom: tint
            case .derived(let seed): .derived(seed: seed ?? words.map { $0.lowercased() }.joined(separator: " "))
            }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Avatar<Artwork: View>: View {
    private let descriptor: AvatarDescriptor
    private let diameter: CGFloat?
    private let artwork: Artwork?

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    private var sizing = AvatarSizing()

    public init(_ descriptor: AvatarDescriptor, diameter: CGFloat? = nil, @ContentBuilder artwork: () -> Artwork? = { EmptyView?.none }) {
        self.descriptor = descriptor
        self.diameter = diameter
        self.artwork = artwork()
    }

    public init(_ descriptor: AvatarDescriptor, image: Image?, diameter: CGFloat? = nil) where Artwork == Image { self.init(descriptor, diameter: diameter) { image?.resizable() } }

    public var body: some View {
        let size = sizing.diameter(diameter)
        let tint: AdaptiveColor =
            switch descriptor.tint {
            case .custom(let tint): tint
            case .derived(let seed):
                {
                    let colors = theme.colors.chartSeries
                    let hash = (seed ?? "").utf8.reduce(14_695_981_039_346_656_037 as UInt64) { state, byte in (state ^ UInt64(byte)) &* 1_099_511_628_211 }
                    return colors.isEmpty ? theme.colors.accent : colors[Int(hash % UInt64(colors.count))]
                }()
            }
        let ink = theme.colors.foreground(theme.colors.primary, on: tint)

        ZStack {
            Circle().fill(tint)
            switch (artwork, descriptor.initials) {
            case (let artwork?, _): artwork.scaledToFill().frame(width: size, height: size).clipShape(Circle())
            case (nil, let initials?): Text(verbatim: initials).lineLimit(1).minimumScaleFactor(0.7).font(.system(size: size * 0.38, weight: .semibold, design: .rounded)).foregroundStyle(ink)
            case (nil, nil): Image(systemName: "person.fill").font(.system(size: size * 0.44)).foregroundStyle(ink)
            }
        }.frame(width: size, height: size).clipShape(Circle()).hairlineBorder(theme.colors.borderSubtle, in: Circle()).overlay(alignment: .bottomTrailing) {
            descriptor.presence.map { presence in
                let traits = presence.traits
                let symbol = differentiateWithoutColor ? traits.symbol : nil
                let dot = min(size, max(pixelLength, VerticalTextMetrics.snappedToPixel(size / 3, pixelLength: pixelLength)))
                return ZStack {
                    Circle().fill(theme.colors.surface)
                    switch symbol {
                    case let symbol?: Image(systemName: symbol).font(.system(size: max(pixelLength, dot - 2 * pixelLength))).accessibilityHidden(true)
                    case nil: Circle().inset(by: pixelLength)
                    }
                }.foregroundStyle(theme.colors.foreground(theme.colors[traits.role], on: theme.colors.surface, requirement: .ui)).frame(width: dot, height: dot)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(descriptor.name.isEmpty ? Text("Avatar", bundle: .module) : Text(verbatim: descriptor.name)).accessibilityValue(
            descriptor.presence.map { presence in Text(presence.traits.label) } ?? Text(verbatim: ""), isEnabled: descriptor.presence != nil)
    }
}

public struct AvatarStack<Person: Identifiable, Artwork: View>: View {
    private let people: [Person]
    private let maximumVisible: Int?
    private let diameter: CGFloat?
    private let overlap: CGFloat
    private let descriptor: (Person) -> AvatarDescriptor
    private let artwork: (Person) -> Artwork?

    @Environment(\.theme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    private var sizing = AvatarSizing()

    public init(
        _ people: some RandomAccessCollection<Person>, maximumVisible: Int? = nil, diameter: CGFloat? = nil, overlap: CGFloat = 0.28, descriptor: @escaping (Person) -> AvatarDescriptor,
        @ContentBuilder artwork: @escaping (Person) -> Artwork?
    ) {
        self.people = people.uniqued(on: \.id)
        self.maximumVisible = maximumVisible
        self.diameter = diameter
        self.overlap = overlap.isFinite ? min(1, max(0, overlap)) : 0.28
        self.descriptor = descriptor
        self.artwork = artwork
    }

    public init(_ people: some RandomAccessCollection<Person>, maximumVisible: Int? = nil, diameter: CGFloat? = nil, overlap: CGFloat = 0.28, descriptor: @escaping (Person) -> AvatarDescriptor)
    where Artwork == EmptyView { self.init(people, maximumVisible: maximumVisible, diameter: diameter, overlap: overlap, descriptor: descriptor) { _ in EmptyView?.none } }

    public var body: some View {
        let count = people.count
        let limit = min(count, max(0, maximumVisible ?? count))
        let slots = limit + (limit < count ? 1 : 0)
        let size = sizing.diameter(diameter)
        let depth = min(max(0, size - pixelLength), VerticalTextMetrics.snappedToPixel(size * overlap, pixelLength: pixelLength))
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
                        ForEach(people.prefix(visible)) { person in Avatar(descriptor(person), diameter: size) { artwork(person) } }
                        overflow > 0
                            ? Text("+\(overflow)", bundle: .module).font(theme.typography.caption.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5).padding(
                                .horizontal, pixelLength
                            ).foregroundStyle(theme.colors.secondary).frame(width: size, height: size).background(theme.colors.raisedSurface, in: shape).accessibilityLabel(
                                Text("\(overflow) more", bundle: .module)) : nil
                    }.hairlineBorder(theme.colors.surface, in: shape)
                }
            }.frame(minWidth: size, idealWidth: idealWidth, maxWidth: idealWidth, alignment: .leading).frame(height: size).accessibilityElement(children: .contain)
        }
    }
}

private struct AvatarSizing: DynamicProperty {
    @Environment(\.theme) private var theme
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
        return explicit.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? (theme.typography.font(for: metrics.role).resolve(in: fontContext).pointSize + 2 * metrics.padding)
    }
}
