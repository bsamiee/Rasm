public import Appearance
public import OrderedCollections
public import SwiftUI
internal import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowArrangementItem<WindowID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: WindowID
    public let title: String
    public let frame: CGRect
    public let tint: AdaptiveColor?
    public let isFocused: Bool
    public let isMinimized: Bool

    public init(
        id: WindowID,
        title: String,
        frame: CGRect,
        tint: AdaptiveColor? = nil,
        isFocused: Bool = false,
        isMinimized: Bool = false,
    ) {
        self.id = id
        self.title = title
        self.frame = frame
        self.tint = tint
        self.isFocused = isFocused
        self.isMinimized = isMinimized
    }

    public func normalizedRect(within displayFrame: CGRect) -> CGRect {
        DisplayFrame.normalizedRect(frame, within: displayFrame)
    }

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

private struct NormalizedFrameLayoutKey: LayoutValueKey {
    static let defaultValue: CGRect = .zero
}

private struct WindowArrangementCanvasLayout: Layout {
    private static let defaultCanvasSize = CGSize(width: 280, height: 175)
    private static let minimumTileDimension: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? Self.defaultCanvasSize.width, height: proposal.height ?? Self.defaultCanvasSize.height)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        for subview in subviews {
            let norm = subview[NormalizedFrameLayoutKey.self]
            let candidate = DisplayFrame.denormalizedRect(norm, within: bounds)
            let intersection = bounds.intersection(candidate)
            let visible = intersection.isNull ? CGRect(origin: CGPoint(x: candidate.midX, y: candidate.midY), size: .zero) : intersection
            let targetRect = DisplayFrame.clampedRect(
                visible,
                to: bounds,
                minSize: CGSize(width: Self.minimumTileDimension, height: Self.minimumTileDimension),
            )
            subview.place(
                at: targetRect.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(targetRect.size),
            )
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct WindowArrangementPreview<WindowID: Hashable & Sendable>: View {
    private static var minimumAspectRatio: CGFloat { 0.5 }

    @Environment(\.theme) private var theme

    public let displayFrame: CGRect
    public let windows: OrderedDictionary<WindowID, WindowArrangementItem<WindowID>>
    @Binding public var selectedID: WindowID?
    public let onActivate: ((WindowID) -> Void)?
    public let emptyTitle: LocalizedStringResource

    @State private var hoveredID: WindowID?

    public init(
        displayFrame: CGRect,
        windows: some Sequence<WindowArrangementItem<WindowID>>,
        selectedID: Binding<WindowID?> = .constant(nil),
        emptyTitle: LocalizedStringResource = "No windows",
        onActivate: ((WindowID) -> Void)? = nil,
    ) {
        self.displayFrame = displayFrame
        self.windows = OrderedDictionary(windows.map { item in (item.id, item) }, uniquingKeysWith: { _, latest in latest })
        self._selectedID = selectedID
        self.onActivate = onActivate
        self.emptyTitle = emptyTitle
    }

    private var aspectRatio: CGFloat {
        let height = displayFrame.height > 0 ? displayFrame.height : 1
        return max(Self.minimumAspectRatio, displayFrame.width / height)
    }

    public var body: some View {
        Group {
            switch windows.isEmpty {
                case true:
                    Text(emptyTitle)
                        .font(theme.typography.callout)
                        .foregroundStyle(theme.colors.foreground(theme.colors[.muted], on: theme.colors[.canvas]))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case false:
                    WindowArrangementCanvasLayout {
                        ForEach(windows.values) { item in
                            windowTile(for: item)
                                .layoutValue(key: NormalizedFrameLayoutKey.self, value: item.normalizedRect(within: displayFrame))
                        }
                    }
            }
        }
        .aspectRatio(aspectRatio, contentMode: .fit)
        .padding(theme.spacing.sm)
        .surface(.panel)
    }

    private func windowTile(for item: WindowArrangementItem<WindowID>) -> some View {
        let isSelected = selectedID == item.id
        let isHovered = hoveredID == item.id
        let surfaceTier: SurfaceTier =
            switch (isSelected, isHovered || item.isFocused) {
                case (true, _):
                    .accent(item.tint)
                case (false, true):
                    .control(interactivity: .interactive)
                case (false, false):
                    .clearPanel
            }

        return Button {
            selectedID = item.id
            onActivate?(item.id)
        } label: {
            let outline = theme.radii.concentricShape(tier: .control)
            let tile = Text(item.title)
                .font(theme.typography.caption)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, theme.spacing.xs)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            switch item.isMinimized {
                case true:
                    tile
                        .foregroundStyle(theme.colors.foreground(theme.colors[.muted], on: theme.colors[.disabledSurface]))
                        .background(theme.colors[.disabledSurface], in: outline)
                        .hairlineBorder(theme.colors[isSelected ? .accent : .border], in: outline)
                        .contentShape([.interaction, .focusEffect], outline)
                case false:
                    tile.surface(surfaceTier, in: outline)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredID = hovering ? item.id : (hoveredID == item.id ? nil : hoveredID)
        }
        .accessibilityLabel(Text(item.title))
        .accessibilityValue(Text(item.accessibilityDimensionsLabel(within: displayFrame)))
    }
}
