internal import Desktop
public import IdentifiedCollections
public import Interface
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowArrangementItem<WindowID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: WindowID
    public let title: String
    public let frame: CGRect
    public let tint: AdaptiveColor?
    public let isFocused: Bool
    public let isMinimized: Bool

    public init(id: WindowID, title: String, frame: CGRect, tint: AdaptiveColor? = nil, isFocused: Bool = false, isMinimized: Bool = false) {
        self.id = id
        self.title = title
        self.frame = frame
        self.tint = tint
        self.isFocused = isFocused
        self.isMinimized = isMinimized
    }

    public func normalizedRect(within displayFrame: CGRect) -> CGRect { DisplayFrame.normalizedRect(frame, within: displayFrame) }

    public func accessibilityDimensionsLabel(within displayFrame: CGRect) -> String {
        let normalized = normalizedRect(within: displayFrame)
        let style = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
        let widthText = Double(min(max(normalized.width, 0), 1)).formatted(style)
        let heightText = Double(min(max(normalized.height, 0), 1)).formatted(style)
        let leftText = Double(min(max(normalized.minX, 0), 1)).formatted(style)
        let topText = Double(min(max(normalized.minY, 0), 1)).formatted(style)
        return String(localized: "\(widthText) wide, \(heightText) high, \(leftText) from left, \(topText) from top")
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct HUDTileFrame: LayoutValueKey { static let defaultValue = CGRect(x: 0, y: 0, width: 1, height: 1) }

struct HUDCanvasLayout: Layout {
    let referenceSize: CGSize
    let minimumTileEdge: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let size = referenceSize.isPositiveFinite ? referenceSize : CGSize(width: 1, height: 1)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let height = proposal.height.flatMap { $0.isFinite ? $0 : nil }
        let scale =
            switch (width, height) {
            case (let width?, let height?): min(width / size.width, height / size.height)
            case (let width?, nil): width / size.width
            case (nil, let height?): height / size.height
            case (nil, nil): idealScale(for: subviews, within: CGRect(origin: .zero, size: size))
            }
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    private func idealScale(for subviews: Subviews, within reference: CGRect) -> CGFloat {
        let minimum = minimumTileEdge / min(reference.width, reference.height)
        return min(
            max(1, minimum),
            subviews.reduce(minimum) { scale, subview in
                let ideal = subview.sizeThatFits(.unspecified)
                let visible = reference.intersection(DisplayFrame.denormalizedRect(subview[HUDTileFrame.self], within: reference))
                let size = visible.isFiniteNonEmpty ? visible.size : reference.size
                return max(scale, ideal.width / size.width, ideal.height / size.height)
            })
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let minimum = CGSize(width: minimumTileEdge, height: minimumTileEdge)
        subviews.forEach { subview in
            let candidate = DisplayFrame.denormalizedRect(subview[HUDTileFrame.self], within: bounds)
            let intersection = bounds.intersection(candidate)
            let visible = intersection.isNull ? CGRect(x: candidate.midX, y: candidate.midY, width: 0, height: 0) : intersection
            let target = DisplayFrame.clampedRect(visible, to: bounds, minSize: minimum)
            subview.place(at: CGPoint(x: target.midX, y: target.midY), anchor: .center, proposal: ProposedViewSize(target.size))
        }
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

    @State private var hoveredID: WindowID?

    public init(
        displayFrame: CGRect, windows: some Sequence<WindowArrangementItem<WindowID>>, selectedID: Binding<WindowID?> = .constant(nil), emptyTitle: LocalizedStringResource = "No windows",
        onActivate: ((WindowID) -> Void)? = nil
    ) {
        self.displayFrame = displayFrame
        self.windows = IdentifiedArray(windows, uniquingIDsWith: { _, latest in latest })
        self._selectedID = selectedID
        self.onActivate = onActivate
        self.emptyTitle = emptyTitle
    }

    public var body: some View {
        HUDCanvasLayout(referenceSize: displayFrame.size, minimumTileEdge: theme.spacing.md) {
            windows.isEmpty
                ? Text(emptyTitle).font(theme.typography.callout).foregroundStyle(theme.colors.foreground(theme.colors[.muted], on: theme.colors[.canvas])).frame(
                    maxWidth: .infinity, maxHeight: .infinity
                ).environment(\.layoutDirection, layoutDirection) : nil
            ForEach(windows) { item in windowTile(for: item).environment(\.layoutDirection, layoutDirection).layoutValue(key: HUDTileFrame.self, value: item.normalizedRect(within: displayFrame)) }
        }.environment(\.layoutDirection, .leftToRight).padding(theme.spacing.sm).surface(.panel)
    }

    private func windowTile(for item: WindowArrangementItem<WindowID>) -> some View {
        let isSelected = selectedID == item.id
        let isHovered = hoveredID == item.id
        let surfaceTier: SurfaceTier? =
            switch (item.isMinimized, isSelected, isHovered || item.isFocused) {
            case (true, _, _): nil
            case (false, true, _): .accent(item.tint)
            case (false, false, true): .control(interactivity: .interactive)
            case (false, false, false): .clearPanel
            }

        return Button {
            selectedID = item.id
            onActivate?(item.id)
        } label: {
            let outline = theme.surfaceShape(.control)
            let tile = Text(item.title).font(theme.typography.caption).lineLimit(1).truncationMode(.tail).padding(.horizontal, theme.spacing.xs).frame(
                minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            switch surfaceTier {
            case nil:
                tile.foregroundStyle(theme.colors.foreground(theme.colors[.muted], on: theme.colors[.disabledSurface])).background(theme.colors[.disabledSurface], in: outline).hairlineBorder(
                    theme.colors[isSelected ? .accent : .border], in: outline
                ).contentShape([.interaction, .focusEffect], outline)
            case let tier?: tile.surface(tier, in: outline)
            }
        }.buttonStyle(.plain).onHover { hovering in hoveredID = hovering ? item.id : (hoveredID == item.id ? nil : hoveredID) }.accessibilityLabel(Text(item.title)).accessibilityValue(
            Text(item.accessibilityDimensionsLabel(within: displayFrame))
        ).accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
