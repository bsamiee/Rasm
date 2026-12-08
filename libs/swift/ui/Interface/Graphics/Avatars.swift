public import CoreGraphics
import CryptoKit
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public nonisolated struct AvatarPerson: Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var image: Image?
    public var tint: Color?
    public var presence: AvatarPresence?

    public init(name: String, image: Image? = nil, tint: Color? = nil, presence: AvatarPresence? = nil, id: UUID = UUID()) {
        self.id = id
        self.name = name
        self.image = image
        self.tint = tint
        self.presence = presence
    }
}

public nonisolated enum AvatarPresence: Sendable {
    case online
    case away
    case busy
    case offline

    fileprivate var presentation: (symbol: String, role: InterfacePalette.Role, label: Text) {
        switch self {
            case .online: ("circle.fill", .success, Text("Online", bundle: .module))
            case .away: ("clock.fill", .warning, Text("Away", bundle: .module))
            case .busy: ("minus.circle.fill", .destructive, Text("Busy", bundle: .module))
            case .offline: ("circle", .secondary, Text("Offline", bundle: .module))
        }
    }
}

public nonisolated enum AvatarOutline: Sendable {
    case circle
    case rounded(cornerRadius: CGFloat)

    fileprivate func path(in bounds: CGRect, expanding inset: CGFloat = 0) -> Path {
        let expanded = bounds.insetBy(dx: -inset, dy: -inset)
        switch self {
            case .circle: return Circle().path(in: expanded)
            case .rounded(let radius):
                return RoundedRectangle(cornerRadius: max(0, radius + inset)).path(in: expanded)
        }
    }
}

private struct AvatarClip: Shape {
    var outline: AvatarOutline
    var presenceCutout: CGRect?
    var neighborCutout: CGRect?
    var gap: CGFloat

    func path(in rect: CGRect) -> Path {
        var result = outline.path(in: rect)
        if let presenceCutout {
            result = result.subtracting(Path(ellipseIn: presenceCutout))
        }
        if let neighborCutout {
            result = result.subtracting(outline.path(in: neighborCutout, expanding: gap))
        }
        return result
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct Avatar: View {
    @Environment(\.self) private var environment
    private let person: AvatarPerson
    private let diameter: CGFloat
    private let outline: AvatarOutline
    private let overlap: CGFloat
    private var gap: CGFloat { max(1, diameter / 24) }

    public init(_ person: AvatarPerson, diameter: CGFloat = 28, outline: AvatarOutline = .circle) {
        self.init(person, diameter: diameter, outline: outline, overlap: 0)
    }

    fileprivate init(_ person: AvatarPerson, diameter: CGFloat, outline: AvatarOutline, overlap: CGFloat) {
        self.person = person
        self.diameter = diameter.isFinite ? max(0, diameter) : 0
        self.outline = outline
        self.overlap = overlap
    }

    public var body: some View {
        let badge = person.presence?.presentation
        let badgeCenter = diameter * 0.83
        let badgeSize = diameter * 0.30
        let badgeInset = diameter - badgeCenter - badgeSize / 2
        let cutoutRadius = badgeSize / 2 + gap
        let silhouette = AvatarClip(
            outline: outline,
            presenceCutout: badge.map { _ in
                CGRect(
                    x: badgeCenter - cutoutRadius,
                    y: badgeCenter - cutoutRadius,
                    width: cutoutRadius * 2,
                    height: cutoutRadius * 2,
                )
            },
            neighborCutout: overlap > 0 ? CGRect(x: overlap - diameter, y: 0, width: diameter, height: diameter) : nil,
            gap: gap,
        )
        portrait
            .frame(width: diameter, height: diameter)
            .clipShape(silhouette)
            .overlay(alignment: .bottomTrailing) {
                if let badge {
                    Image(systemName: badge.symbol)
                        .font(.system(size: badgeSize, weight: .semibold))
                        .foregroundStyle(environment.interfaceTheme.colors[badge.role])
                        .frame(width: badgeSize, height: badgeSize)
                        .padding([.bottom, .trailing], badgeInset)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: person.name))
            .accessibilityValue(badge?.label ?? Text(verbatim: ""), isEnabled: badge != nil)
            .accessibilityAddTraits(.isImage)
    }

    @ViewBuilder
    private var portrait: some View {
        if let image = person.image {
            image.resizable().scaledToFill()
        } else {
            let name = person.name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
            let format = PersonNameComponents.FormatStyle(style: .abbreviated, locale: environment.locale)
            let initials = (try? format.parseStrategy.parse(name))?.formatted(format) ?? ""
            let tint =
                person.tint
                ?? {
                    let byte = SHA256.hash(data: Data(name.utf8)).first { _ in true } ?? 0
                    return Color(hue: Double(byte) / 256, saturation: 0.58, brightness: 0.42)
                }()
            let ink = environment.interfaceTheme.colors.foreground(.white, on: tint, in: environment)
            tint.overlay {
                Group {
                    if initials.isEmpty {
                        Image(systemName: "person.fill").accessibilityHidden(true)
                    } else {
                        Text(verbatim: initials).lineLimit(1).minimumScaleFactor(0.6)
                    }
                }
                .font(.system(size: diameter * 0.39, weight: .semibold))
                .padding(.leading, overlap > 0 ? overlap + gap : 0)
                .foregroundStyle(ink)
            }
        }
    }
}

public struct AvatarStack: View {
    private let people: [AvatarPerson]
    private let visibleLimit: Int
    private let diameter: CGFloat
    private let outline: AvatarOutline

    public init(_ people: [AvatarPerson], visibleLimit: Int = 4, diameter: CGFloat = 28, outline: AvatarOutline = .circle) {
        self.people = people
        self.visibleLimit = max(0, visibleLimit)
        self.diameter = diameter.isFinite ? max(0, diameter) : 0
        self.outline = outline
    }

    public var body: some View {
        let overlap = diameter / 4
        let visible = people.prefix(visibleLimit)
        let remaining = people.count - visible.count
        HStack(spacing: -overlap) {
            ForEach(visible.enumerated(), id: \.element.id) { entry in
                Avatar(entry.element, diameter: diameter, outline: outline, overlap: entry.offset == 0 ? 0 : overlap)
                    .zIndex(Double(visible.count - entry.offset))
            }
            if remaining > 0 {
                Text("+\(remaining)", bundle: .module)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(width: diameter, height: diameter)
                    .background(.regularMaterial, in: .circle)
                    .padding(.leading, visible.isEmpty ? 0 : overlap + 2)
                    .accessibilityLabel(Text("\(remaining) more", bundle: .module))
            }
        }
        .accessibilityElement(children: .contain)
    }
}
