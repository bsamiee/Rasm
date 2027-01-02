private import CasePathsCore
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct RadialMenuConfiguration<ID: Hashable & Codable & Sendable, Lighting: Codable & Equatable & Sendable>: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Label: Codable, Hashable, Sendable {
        public var systemImage: String
        public var title: String
    }

    public var style: RadialMenuStyle.Sectors? = nil
    public var slots: [ID: Label] = [:]
    public var center: Label? = nil
    public var isHidden: Bool = false
    public var lighting: Lighting? = nil

    public func sectors(in theme: Theme, hairline: CGFloat) -> RadialMenuStyle.Sectors {
        var result = (style ?? theme.radialMenu.sectors).clamped
        result.borderWidth = result.borderWidth ?? hairline
        return result
    }

    @MainActor public func label(for id: ID?, fallback: RadialMenuLabel?) -> RadialMenuLabel? {
        let item = id.map { slots[$0] } ?? center
        return item.map { item in
            let icon = SystemSymbol(item.systemImage).isAvailable ? RadialMenuLabel.Icon.symbol(.system(item.systemImage)) : fallback?.icon
            return RadialMenuLabel(Text(verbatim: item.title), icon: icon, role: fallback?.role, level: fallback?.level)
        } ?? fallback
    }
}

public enum RadialMenuPart<ID: Hashable & Sendable>: Equatable, Sendable {
    case ring
    case slot(ID, isLit: Bool)
    case step(Int)
    case tick(Int)
    case ripple(Double, toward: Angle)
    case pointer
    case backdrop
    case centerOutline
    case center
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct RadialMenuOverlay<ID: Hashable & Sendable, Background: View>: View {
    @Init(.ignore) @Environment(\.theme) private var theme
    @Init(.ignore) @Environment(\.motionPolicy) private var motion
    @Init(.ignore) @State private var entered = false

    @Init(.public) private let tracking: RadialMenuSession<ID>.Tracking
    @Init(.public) private let isSelected: Bool
    @Init(.public) private let label: @MainActor (ID?) -> RadialMenuLabel?
    @Init(.public) private let activate: @MainActor (ID) -> Void
    @Init(.public) private let center: (title: Text, action: @MainActor () -> Void)?
    @Init(.public) private let background: Background

    public var body: some View {
        let style = theme.radialMenu.sectors
        let metrics = tracking.metrics
        let sectors = tracking.sectors
        let selected = tracking.selected?.id
        let thickness = min(metrics.outerRadius, style.thickness)
        let showsIcons = style.labels != .hidden
        let side = min(theme.spacing.xl, metrics.outerRadius * 2)
        let active = selected == nil ? label(nil) : tracking.selected.flatMap(title)
        let caption = active?.title ?? Text(verbatim: "")
        let glyph = RadialMenuSymbol(icon: active?.icon, side: side, ratio: style.glyphScaleRatio).contentTransition(.symbolEffect(.replace)).symbolEffect(
            .drawOn, isActive: isSelected && selected == nil && motion.permitsMotion
        ).foregroundStyle(theme.colors.primary).opacity(showsIcons ? 1 : 0)
        ZStack {
            background.allowsHitTesting(false).accessibilityHidden(true)
            showsIcons
                ? RadialLayout(radius: metrics.radius, metrics: metrics) {
                    ForEach(sectors) { sector in
                        RadialMenuSymbol(icon: title(sector)?.icon, side: thickness, ratio: style.glyphScaleRatio).foregroundStyle(
                            isSelected && selected == sector.id ? theme.colors.primary : theme.colors.secondary
                        ).radialSector(sector)
                    }
                }.allowsHitTesting(false).accessibilityHidden(true) : nil
            isSelected && style.labels == .symbolsAndTitle
                ? caption.font(theme.typography.caption.weight(.medium)).foregroundStyle(theme.colors.primary).lineLimit(1).minimumScaleFactor(style.minimumTitleScale).frame(
                    maxWidth: 2 * (metrics.outerRadius - thickness)
                ).offset(y: metrics.commitRadius + theme.spacing.xs).allowsHitTesting(false).accessibilityHidden(true) : nil
            switch center {
            case let center?:
                Button(action: center.action) { glyph.frame(width: 2 * metrics.commitRadius, height: 2 * metrics.commitRadius).contentShape(Circle()) }.buttonStyle(.plain).accessibilityLabel(
                    center.title
                ).accessibilityValue(caption)
            case nil: glyph.accessibilityLabel(caption).allowsHitTesting(false)
            }
        }.accessibilityActions {
            ForEach(sectors) { sector in
                (tracking.isLatched && sector.isEnabled ? title(sector)?.title : nil).map { title in
                    Button {
                        activate(sector.id)
                    } label: {
                        title
                    }
                }
            }
        }.scaleEffect(entered || !motion.permitsMotion ? 1 : CGFloat(style.entryScale)).opacity(entered ? 1 : 0).motionAnimation(theme.radialMenu.entrance, value: entered).onAppear { entered = true }
    }

    private func title(_ sector: RadialSector<ID>) -> RadialMenuLabel? {
        label(sector.id) ?? (sector.hasSubmenu ? RadialMenuLabel(Text("Submenu", bundle: .module), icon: .symbol(.system(theme.radialMenu.submenuSymbol.name))) : nil)
    }
}

struct RadialMenuSymbol: View {
    let icon: RadialMenuLabel.Icon?
    let side: CGFloat
    let ratio: CGFloat
    @Environment(\.theme) private var theme

    var body: some View {
        switch icon {
        case nil: EmptyView()
        case .symbol(let source)?: Glyph(source, size: side * ratio).fontWeight(.semibold).accessibilityHidden(true)
        case .region(let region)?:
            Canvas { context, size in
                let stroke = theme.radialMenu.sectors.previewLineWidth ?? theme.spacing.xxs / 2
                let bounds = CGRect(origin: .zero, size: size).insetBy(dx: stroke, dy: stroke)
                let outline = Path(roundedRect: bounds, cornerRadius: theme.radialMenu.sectors.previewCornerRadius ?? theme.radii.control / 2)
                context.fill(Path { path in path.addRect(region.denormalized(in: bounds).intersection(bounds)) }, with: .foreground)
                context.stroke(outline, with: .foreground, lineWidth: stroke)
            }.frame(width: side, height: side * ratio)
        }
    }
}
