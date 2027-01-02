internal import Color
public import CoreGraphics
private import Darwin
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RadialLayout: Layout, Equatable {
    enum Place: LayoutValueKey { static let defaultValue: CGSize? = nil }

    public var radius: CGFloat
    public var metrics: RadialMenuStyle.Metrics = .standard
    public var angle: Angle = .zero
    public var spacing: Angle? = nil

    private var distance: CGFloat { radius.nonnegativeFinite ?? 0 }

    public func offset(at index: Int, count: Int, layoutDirection: LayoutDirection = .leftToRight) -> CGSize {
        let slots = 0..<max(0, count)
        let sector = metrics.sector(at: index, count: slots.count)
        let turn = spacing.map { $0 * (Double(index) - Double(slots.count - 1) / 2) } ?? .degrees(sector.angle)
        let radians = (angle + turn).radians
        let radius = metrics.rings.isEmpty || metrics.radius == 0 ? distance : distance * metrics.radius(in: sector.band) / metrics.radius
        let horizontal = layoutDirection == .rightToLeft ? -radius : radius
        return slots.contains(index) && radians.isFinite ? CGSize(width: sin(radians) * horizontal, height: -cos(radians) * radius) : .zero
    }

    public func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let diameter = 2 * distance
        let largest = subviews.reduce(CGSize.zero) { largest, view in
            let size = view.sizeThatFits(.unspecified)
            return CGSize(width: max(largest.width, size.width), height: max(largest.height, size.height))
        }
        return CGSize(width: diameter + largest.width, height: diameter + largest.height)
    }

    public func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.enumerated().forEach { index, view in
            let shift = view[Place.self] ?? offset(at: index, count: subviews.count)
            view.place(at: CGPoint(x: bounds.midX + shift.width, y: bounds.midY + shift.height), anchor: .center, proposal: .unspecified)
        }
    }
}

struct RadialMenuContent<Items: View, Center: View>: View {
    private let presentation: RadialMenuStyle.Presentation
    private let outline: DirectionalShape
    private let items: Items
    private let center: Center

    @Environment(\.theme.radialMenu) private var style
    @Environment(\.layoutDirection) private var direction
    @Environment(\.hairlineWidth) private var hairline

    init(_ presentation: RadialMenuStyle.Presentation, outline: some Shape = Circle(), @ContentBuilder items: () -> Items, @ContentBuilder center: () -> Center = { EmptyView() }) {
        self.outline = DirectionalShape(outline)
        (self.presentation, self.items, self.center) = (presentation, items(), center())
    }

    var body: some View {
        let (dash, surface) = presentation == .pointer ? (style.pointerDash, style.surface) : (style.dash, style.previewSurface)
        let radius = style.radius(for: presentation)
        let track = StrokeStyle(lineWidth: style.lineWidth?.nonnegativeFinite ?? hairline, dash: dash)
        ZStack {
            outline.stroke(.theme(style.outline), style: track).frame(width: 2 * radius, height: 2 * radius).surface(surface, in: outline).allowsHitTesting(false).accessibilityHidden(true)
            center
            RadialLayout(radius: radius, metrics: style.metrics) { items }.environment(\.layoutDirection, style.layoutDirection ?? direction)
        }
    }
}

struct RadialSlotLabelStyle: LabelStyle {
    let isSelected: Bool
    let isEmpty: Bool
    let level: Double?

    func makeBody(configuration: Configuration) -> some View {
        RadialSlotFace(isSelected: isSelected, isEmpty: isEmpty, level: level?.unitFraction, icon: configuration.icon, title: configuration.title)
    }
}

private struct RadialSlotFace<Icon: View, Title: View>: View {
    let isSelected: Bool
    let isEmpty: Bool
    let level: Double?
    let icon: Icon
    let title: Title

    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.isEnabled) private var isEnabled

    @State private var isHovered = false

    var body: some View {
        let style = theme.radialMenu
        let state: ControlState = [isSelected ? .selected : [], isHovered && isEnabled ? .hovered : []]
        let isLit = !state.isEmpty
        let isVacant = isEmpty && !isLit
        let outline = isLit ? style.fill[state] : style.outline
        let shape = theme.surfaceShape(style.itemCorners)
        let border = StrokeStyle(lineWidth: style.lineWidth?.nonnegativeFinite ?? hairline, dash: isVacant ? style.dash : [])
        let symbol = icon.font(.system(size: style.symbolSize)).foregroundStyle(.theme(style.ink[state])).frame(width: style.slotDiameter, height: style.slotDiameter)
        let face = symbol.background { isVacant ? nil : shape.fill(.theme(style.fill[state])) }.overlay { shape.stroke(.theme(outline), style: border) }
        face.overlay { gauge }.overlay(alignment: .bottom) { isLit ? tag : nil }.contentShape(shape).onHoverIntent(in: shape, isPaused: !isEnabled) { isHovered = $0 }.accessibilityLabel { _ in title }
    }

    private var gauge: some View {
        let width = theme.radialMenu.levelWidth
        return level.map { level in Circle().inset(by: width / 2).trim(from: 0, to: level).rotation(theme.radialMenu.levelStart).stroke(.theme(.accent), lineWidth: width).accessibilityHidden(true) }
    }

    private var tag: some View {
        let style = theme.radialMenu
        let text = title.textRole(style.labelText).fontWeight(.medium).lineLimit(1).fixedSize().foregroundStyle(.theme(style.ink[.selected]))
        let capsule = text.padding(style.labelPadding).background(.theme(style.fill[.selected]), in: theme.surfaceShape(style.labelCorners))
        return capsule.alignmentGuide(.bottom) { size in size[.top] - style.labelSpacing }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    func radialSector(_ sector: RadialSector<some Hashable & Sendable>) -> some View { layoutValue(key: RadialLayout.Place.self, value: CGSize(width: sector.center.x, height: sector.center.y)) }
}

extension LabelStyle where Self == RadialSlotLabelStyle {
    static func radialSlot(isSelected: Bool = false, isEmpty: Bool = false, level: Double? = nil) -> Self { Self(isSelected: isSelected, isEmpty: isEmpty, level: level) }
}
