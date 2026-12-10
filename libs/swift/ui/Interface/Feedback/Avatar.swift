public import Appearance
internal import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct AvatarDescriptor: Hashable, Sendable {
    public enum Presence: String, CaseIterable, Codable, Hashable, Sendable {
        case online
        case away
        case busy
        case offline

        var traits: (role: Palette.Role, symbol: String, label: LocalizedStringResource) {
            switch self {
                case .online: (.success, "circle.fill", LocalizedStringResource("Online", bundle: .module))
                case .away: (.warning, "clock.fill", LocalizedStringResource("Away", bundle: .module))
                case .busy: (.destructive, "minus.circle.fill", LocalizedStringResource("Busy", bundle: .module))
                case .offline: (.muted, "circle", LocalizedStringResource("Offline", bundle: .module))
            }
        }
    }

    public let name: String
    public let initials: String
    public let presence: Presence?
    public let tintSeed: String

    public init(
        name: String,
        initials: String? = nil,
        presence: Presence? = nil,
        tintSeed: String? = nil,
    ) {
        self.name = name
        self.initials = initials.flatMap { value in value.isEmpty ? nil : String(value.prefix(2)).uppercased() } ?? Self.deriveInitials(from: name)
        self.presence = presence
        self.tintSeed = tintSeed ?? name
    }

    public var adaptiveTint: AdaptiveColor {
        let hue = Self.deterministicHue(for: tintSeed)
        let light = PerceptualColor(oklchLightness: 0.72, chroma: 0.11, hue: hue)
        let dark = PerceptualColor(oklchLightness: 0.44, chroma: 0.11, hue: hue)
        let lightHigh = PerceptualColor(oklchLightness: 0.62, chroma: 0.14, hue: hue)
        let darkHigh = PerceptualColor(oklchLightness: 0.52, chroma: 0.14, hue: hue)
        return AdaptiveColor(
            light: light,
            dark: dark,
            lightIncreasedContrast: lightHigh,
            darkIncreasedContrast: darkHigh,
        )
    }

    public static func deriveInitials(from name: String) -> String {
        let parts = name.split(whereSeparator: { character in character.isWhitespace || character == "-" || character == "_" })
        let letters: [Character] =
            switch parts.count {
                case 0: []
                case 1: Array(parts[0].prefix(2))
                default: [parts.first?.first, parts.last?.first].compactMap(\.self)
            }
        return String(letters).uppercased()
    }

    private static func deterministicHue(for seed: String) -> Double {
        let hash = seed.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { state, byte in
            (state ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return Double(hash % 360)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Avatar<Artwork: View>: View {
    private let descriptor: AvatarDescriptor
    private let diameter: CGFloat?
    private let artwork: Artwork
    private let hasArtwork: Bool

    @Environment(\.theme) private var theme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    public init(
        _ descriptor: AvatarDescriptor,
        diameter: CGFloat? = nil,
        @ContentBuilder artwork: () -> Artwork,
    ) {
        self.descriptor = descriptor
        self.diameter = diameter.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.artwork = artwork()
        self.hasArtwork = Artwork.self != EmptyView.self
    }

    public var body: some View {
        let size = resolvedDiameter
        let backgroundTint = descriptor.adaptiveTint
        let ink = theme.colors.foreground(theme.colors.primary, on: backgroundTint)

        ZStack {
            Circle()
                .fill(backgroundTint)
            if hasArtwork {
                artwork
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else if !descriptor.initials.isEmpty {
                Text(descriptor.initials)
                    .font(.system(size: max(9, size * 0.38), weight: .semibold, design: .rounded))
                    .foregroundStyle(ink)
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: max(10, size * 0.44)))
                    .foregroundStyle(ink)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: size, height: size)
        .hairlineBorder(theme.colors.borderSubtle, in: Circle())
        .overlay(alignment: .bottomTrailing) {
            if let presence = descriptor.presence {
                presenceBadge(presence, avatarSize: size)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(descriptor.name))
        .accessibilityValue(descriptor.presence.map { presence in Text(presence.traits.label) } ?? Text(verbatim: ""))
    }

    private var resolvedDiameter: CGFloat {
        switch (diameter, controlSize) {
            case (let explicit?, _): explicit
            case (nil, .mini): 18
            case (nil, .small): 24
            case (nil, .regular): 32
            case (nil, .large): 44
            case (nil, .extraLarge): 56
            case (nil, _): 32
        }
    }

    private func presenceBadge(_ presence: AvatarDescriptor.Presence, avatarSize: CGFloat) -> some View {
        let dotSize = max(8, (avatarSize * 0.3).rounded())
        let traits = presence.traits
        return ZStack {
            Circle()
                .fill(theme.colors.surface)
            if differentiateWithoutColor {
                Image(systemName: traits.symbol)
                    .font(.system(size: max(6, dotSize - 3)))
                    .foregroundStyle(theme.colors[traits.role])
                    .accessibilityHidden(true)
            } else {
                Circle()
                    .fill(theme.colors[traits.role])
                    .padding(1.5)
            }
        }
        .frame(width: dotSize, height: dotSize)
    }
}

extension Avatar where Artwork == EmptyView {
    public init(_ descriptor: AvatarDescriptor, diameter: CGFloat? = nil) {
        self.init(descriptor, diameter: diameter) { EmptyView() }
    }

    public init(
        name: String,
        initials: String? = nil,
        presence: AvatarDescriptor.Presence? = nil,
        diameter: CGFloat? = nil,
    ) {
        self.init(AvatarDescriptor(name: name, initials: initials, presence: presence), diameter: diameter)
    }
}

public struct AvatarStack: View {
    private let avatars: [AvatarDescriptor]
    private let maximumVisible: Int
    private let diameter: CGFloat

    @Environment(\.theme) private var theme

    public init(
        _ avatars: [AvatarDescriptor],
        maximumVisible: Int = 4,
        diameter: CGFloat = 28,
    ) {
        self.avatars = avatars
        self.maximumVisible = max(1, maximumVisible)
        self.diameter = diameter.isFinite && diameter > 0 ? diameter : 28
    }

    public var body: some View {
        let visible = Array(avatars.prefix(maximumVisible))
        let overflow = max(0, avatars.count - visible.count)
        let overlap = -(diameter * 0.28).rounded()

        HStack(spacing: overlap) {
            ForEach(Array(visible.enumerated()), id: \.offset) { _, descriptor in
                Avatar(descriptor, diameter: diameter)
                    .overlay {
                        Circle()
                            .stroke(theme.colors.surface, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
            }
            if overflow > 0 {
                Text("+\(overflow)", bundle: .module)
                    .font(.system(size: max(9, diameter * 0.34), weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.secondary)
                    .frame(width: diameter, height: diameter)
                    .background(theme.colors.raisedSurface, in: Circle())
                    .overlay {
                        Circle()
                            .stroke(theme.colors.surface, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                    .accessibilityLabel(Text("\(overflow) more", bundle: .module))
            }
        }
        .accessibilityElement(children: .contain)
    }
}
