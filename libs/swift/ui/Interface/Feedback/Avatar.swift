internal import Appearance
internal import Color
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct AvatarDescriptor: Hashable, Sendable {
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
    private let tintSeed: String

    public init(name: String, initials: String? = nil, presence: Presence? = nil, tintSeed: String? = nil) {
        let words = name.split { character in character.isWhitespace || "-_".contains(character) }
        let monogram = words.dropFirst().last.map { last in words[0].prefix(1) + last.prefix(1) } ?? words.first?.prefix(2)
        self.name = name
        self.initials = (initials.flatMap { letters in letters.isEmpty ? nil : letters.prefix(2) } ?? monogram)?.uppercased()
        self.presence = presence
        self.tintSeed = tintSeed ?? name
    }

    fileprivate var tint: AdaptiveColor {
        let hash = tintSeed.utf8.reduce(14_695_981_039_346_656_037 as UInt64) { state, byte in (state ^ UInt64(byte)) &* 1_099_511_628_211 }
        let shade = { (lightness: Double, chroma: Double) in PerceptualColor(oklchLightness: lightness, chroma: chroma, hue: Double(hash % 360)) }
        return AdaptiveColor(light: shade(0.72, 0.11), dark: shade(0.44, 0.11), lightIncreasedContrast: shade(0.62, 0.14), darkIncreasedContrast: shade(0.52, 0.14))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Avatar<Artwork: View>: View {
    private let descriptor: AvatarDescriptor
    private let diameter: CGFloat?
    private let artwork: Artwork?

    @Environment(\.theme) private var theme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    public init(_ descriptor: AvatarDescriptor, diameter: CGFloat? = nil, @ContentBuilder artwork: () -> Artwork? = { EmptyView?.none }) {
        self.descriptor = descriptor
        self.diameter = diameter.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.artwork = artwork()
    }

    public var body: some View {
        let size: CGFloat =
            switch (diameter, controlSize) {
            case (let diameter?, _): diameter
            case (nil, .mini): 18
            case (nil, .small): 24
            case (nil, .large): 44
            case (nil, .extraLarge): 56
            case (nil, _): 32
            }
        let tint = descriptor.tint
        let ink = theme.colors.foreground(theme.colors.primary, on: tint)

        ZStack {
            Circle().fill(tint)
            switch (artwork, descriptor.initials) {
            case (let artwork?, _): artwork.scaledToFill().frame(width: size, height: size).clipShape(Circle())
            case (nil, let initials?): Text(initials).font(.system(size: max(9, size * 0.38), weight: .semibold, design: .rounded)).foregroundStyle(ink)
            case (nil, nil): Image(systemName: "person.fill").font(.system(size: max(10, size * 0.44))).foregroundStyle(ink)
            }
        }.frame(width: size, height: size).hairlineBorder(theme.colors.borderSubtle, in: Circle()).overlay(alignment: .bottomTrailing) {
            descriptor.presence.map { presence in
                let traits = presence.traits
                let symbol = differentiateWithoutColor ? traits.symbol : nil
                let dot = max(8, (size * 0.3).rounded())
                return ZStack {
                    Circle().fill(theme.colors.surface)
                    switch symbol {
                    case let symbol?: Image(systemName: symbol).font(.system(size: max(6, dot - 3))).accessibilityHidden(true)
                    case nil: Circle().padding(1.5)
                    }
                }.foregroundStyle(theme.colors[traits.role]).frame(width: dot, height: dot)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(Text(descriptor.name)).accessibilityValue(
            descriptor.presence.map { presence in Text(presence.traits.label) } ?? Text(verbatim: ""))
    }
}

public struct AvatarStack: View {
    private let avatars: [AvatarDescriptor]
    private let maximumVisible: Int
    private let diameter: CGFloat

    @Environment(\.theme) private var theme

    public init(_ avatars: [AvatarDescriptor], maximumVisible: Int = 4, diameter: CGFloat = 28) {
        self.avatars = avatars
        self.maximumVisible = max(1, maximumVisible)
        self.diameter = diameter.isFinite && diameter > 0 ? diameter : 28
    }

    public var body: some View {
        let overflow = avatars.dropFirst(maximumVisible).count

        HStack(spacing: -(diameter * 0.28).rounded()) {
            Group {
                ForEach(avatars.prefix(maximumVisible).enumerated(), id: \.offset) { _, descriptor in Avatar(descriptor, diameter: diameter) }
                overflow > 0
                    ? Text("+\(overflow)", bundle: .module).font(.system(size: max(9, diameter * 0.34), weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(theme.colors.secondary)
                        .frame(width: diameter, height: diameter).background(theme.colors.raisedSurface, in: Circle()).accessibilityLabel(Text("\(overflow) more", bundle: .module)) : nil
            }.overlay { Circle().stroke(theme.colors.surface, lineWidth: 2).allowsHitTesting(false) }
        }.accessibilityElement(children: .contain)
    }
}
