internal import Color
internal import Desktop
internal import IdentifiedCollections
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

    func normalizedRect(within displayFrame: CGRect) -> CGRect { frame.normalized(in: displayFrame) }

    fileprivate func accessibilityDimensionsLabel(within displayFrame: CGRect) -> String {
        let normalized = normalizedRect(within: displayFrame)
        let style = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
        func percent(_ value: CGFloat) -> String { Double(value.isFinite ? value : 0).formatted(style) }
        return String(localized: "\(percent(normalized.width)) wide, \(percent(normalized.height)) high, \(percent(normalized.minX)) from left, \(percent(normalized.minY)) from top", bundle: .module)
    }
}

public struct WindowArrangementPreview<WindowID: Hashable & Sendable>: View {
    @Environment(\.theme) private var theme
    @Environment(\.layoutDirection) private var layoutDirection

    private let displayFrame: CGRect
    private let windows: IdentifiedArrayOf<WindowArrangementItem<WindowID>>
    @Binding private var selectedID: WindowID?
    private let onActivate: ((WindowID) -> Void)?
    private let emptyTitle: LocalizedStringResource
    private let minimumTileEdge: CGFloat?
    private let hoverDwell: HoverDwell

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
        let edge = minimumTileEdge?.clamped(fallback: theme.spacing.md) ?? theme.spacing.md
        ProportionalFrameLayout(referenceSize: displayFrame.size, minimumSize: CGSize(width: edge, height: edge)) {
            Group {
                windows.isEmpty ? Text(emptyTitle).font(theme.typography.callout).foregroundStyle(theme.colors.foreground(theme.colors[.muted])).frame(maxWidth: .infinity, maxHeight: .infinity) : nil
                ForEach(windows) { item in windowTile(for: item).proportionalFrame(item.normalizedRect(within: displayFrame)) }
            }.environment(\.layoutDirection, layoutDirection)
        }.environment(\.layoutDirection, .leftToRight).padding(theme.spacing.sm).surface(.panel)
    }

    private func windowTile(for item: WindowArrangementItem<WindowID>) -> some View {
        let isSelected = selectedID == item.id
        let outline = theme.surfaceShape(.control)
        let idle: SurfaceStyle.Tier = hoveredID == item.id || item.isFocused ? .control(isInteractive: true) : .clearPanel
        let tier: SurfaceStyle.Tier = item.isMinimized ? .opaque(.disabledSurface) : isSelected ? .accent(item.tint) : idle

        return Button {
            selectedID = item.id
            onActivate?(item.id)
        } label: {
            Text(item.title).font(theme.typography.caption).lineLimit(1).truncationMode(.tail).padding(.horizontal, theme.spacing.xs).frame(
                minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity
            ).surface(tier, in: outline).hairlineBorder(theme.colors[.accent], in: outline, widthMultiplier: isSelected ? 1 : 0).contentShape([.interaction, .focusEffect], outline)
        }.buttonStyle(.plain).onHoverIntent(item.id, tracking: $hoveredID, in: outline, dwell: hoverDwell).accessibilityLabel(Text(item.title)).accessibilityValue(
            Text(item.accessibilityDimensionsLabel(within: displayFrame))
        ).accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
