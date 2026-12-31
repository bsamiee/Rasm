internal import Color
internal import Desktop
public import IdentifiedCollections
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WindowArrangementItem<WindowID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: WindowID
    public let title: String
    public let frame: CGRect
    public var tint: AdaptiveColor? = nil
    public var isFocused: Bool = false
    public var isMinimized: Bool = false

    public func normalizedRect(within displayFrame: CGRect) -> CGRect { frame.normalized(in: displayFrame) }

    public func accessibilityDimensionsLabel(within displayFrame: CGRect) -> String {
        let normalized = normalizedRect(within: displayFrame)
        let style = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
        func percent(_ value: CGFloat) -> String { Double(value.isFinite ? value : 0).formatted(style) }
        return String(localized: "\(percent(normalized.width)) wide, \(percent(normalized.height)) high, \(percent(normalized.minX)) from left, \(percent(normalized.minY)) from top", bundle: .module)
    }
}

struct HUDTileFrame: LayoutValueKey { static let defaultValue = CGRect(x: 0, y: 0, width: 1, height: 1) }

struct HUDCanvasLayout: Layout {
    let referenceSize: CGSize
    let minimumTileEdge: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let size = referenceSize.isPositiveFinite ? referenceSize : CGSize(width: 1, height: 1)
        let proposed = proposal.replacingUnspecifiedDimensions(by: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
        let fit = min(proposed.width / size.width, proposed.height / size.height)
        let scale = fit.clamped(fallback: idealScale(for: subviews, within: CGRect(origin: .zero, size: size)))
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let minimum = CGSize(width: minimumTileEdge, height: minimumTileEdge)
        subviews.forEach { subview in
            let candidate = subview[HUDTileFrame.self].denormalized(in: bounds)
            let intersection = bounds.intersection(candidate)
            let visible = intersection.isNull ? CGRect(x: candidate.midX, y: candidate.midY, width: 0, height: 0) : intersection
            let target = visible.clamped(to: bounds, minSize: minimum)
            subview.place(at: CGPoint(x: target.midX, y: target.midY), anchor: .center, proposal: ProposedViewSize(target.size))
        }
    }

    private func idealScale(for subviews: Subviews, within reference: CGRect) -> CGFloat {
        let minimum = minimumTileEdge / min(reference.width, reference.height)
        return min(
            max(1, minimum),
            subviews.reduce(minimum) { scale, subview in
                let ideal = subview.sizeThatFits(.unspecified)
                let visible = reference.intersection(subview[HUDTileFrame.self].denormalized(in: reference))
                let size = visible.isFiniteNonEmpty ? visible.size : reference.size
                return max(scale, ideal.width / size.width, ideal.height / size.height)
            })
    }
}

public struct WindowArrangementPreview<WindowID: Hashable & Sendable>: View {
    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection

    public let displayFrame: CGRect
    public let windows: IdentifiedArrayOf<WindowArrangementItem<WindowID>>
    @Binding public var selectedID: WindowID?
    public let onActivate: ((WindowID) -> Void)?
    public let emptyTitle: LocalizedStringResource
    public var minimumTileEdge: CGFloat?
    public var hoverDwell: HoverDwell

    @State private var hoveredID: WindowID?

    public init(
        displayFrame: CGRect, windows: some Sequence<WindowArrangementItem<WindowID>>, selectedID: Binding<WindowID?> = .constant(nil), emptyTitle: LocalizedStringResource? = nil,
        minimumTileEdge: CGFloat? = nil, hoverDwell: HoverDwell = .immediate, onActivate: ((WindowID) -> Void)? = nil
    ) {
        self.displayFrame = displayFrame
        self.windows = IdentifiedArray(windows, uniquingIDsWith: { _, latest in latest })
        _selectedID = selectedID
        (self.minimumTileEdge, self.hoverDwell, self.onActivate) = (minimumTileEdge, hoverDwell, onActivate)
        self.emptyTitle = emptyTitle ?? LocalizedStringResource("No windows", bundle: .module)
    }

    public var body: some View {
        HUDCanvasLayout(referenceSize: displayFrame.size, minimumTileEdge: minimumTileEdge?.clamped(fallback: theme.spacing.md) ?? theme.spacing.md) {
            Group {
                windows.isEmpty ? Text(emptyTitle).font(theme.typography.callout).foregroundStyle(theme.colors.foreground(theme.colors[.muted])).frame(maxWidth: .infinity, maxHeight: .infinity) : nil
                ForEach(windows) { item in windowTile(for: item).layoutValue(key: HUDTileFrame.self, value: item.normalizedRect(within: displayFrame)) }
            }.environment(\.layoutDirection, layoutDirection)
        }.environment(\.layoutDirection, .leftToRight).padding(theme.spacing.sm).surface(.panel)
    }

    private func windowTile(for item: WindowArrangementItem<WindowID>) -> some View {
        let isSelected = selectedID == item.id
        let outline = theme.surfaceShape(.control)
        let idle: SurfaceStyle.Tier = hoveredID == item.id || item.isFocused ? .control(isInteractive: true) : .clearPanel
        let surfaceTier: SurfaceStyle.Tier? = item.isMinimized ? nil : isSelected ? .accent(item.tint) : idle

        return Button {
            selectedID = item.id
            onActivate?(item.id)
        } label: {
            let tile = Text(item.title).font(theme.typography.caption).lineLimit(1).truncationMode(.tail).padding(.horizontal, theme.spacing.xs).frame(
                minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            switch surfaceTier {
            case nil:
                tile.foregroundStyle(theme.colors.foreground(theme.colors[.muted], on: theme.colors[.disabledSurface])).background(theme.colors[.disabledSurface], in: outline).hairlineBorder(
                    theme.colors[isSelected ? .accent : .border], in: outline
                ).contentShape([.interaction, .focusEffect], outline)
            case let tier?: tile.surface(tier, in: outline)
            }
        }.buttonStyle(.plain).onHoverIntent(item.id, tracking: $hoveredID, in: outline, dwell: hoverDwell).accessibilityLabel(Text(item.title)).accessibilityValue(
            Text(item.accessibilityDimensionsLabel(within: displayFrame))
        ).accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
