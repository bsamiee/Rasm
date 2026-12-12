public import Interface
internal import Color
internal import CoreGraphics
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphNodeState: Equatable, Hashable, CaseIterable, Sendable {
    case normal
    case current
    case selected
    case inSelection

    var label: LocalizedStringResource? {
        switch self {
        case .normal: nil
        case .current: .init("Current", bundle: .module)
        case .selected: .init("Selected", bundle: .module)
        case .inSelection: .init("In Selection", bundle: .module)
        }
    }

    fileprivate var isSelectedState: Bool { self == .selected || self == .inSelection }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GraphNode<ContextMenuContent: View>: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool
    @State private var isHovered = false
    @State private var isDragging = false

    private let title: Text
    private let detail: Text?
    private let badge: Text?
    private let symbol: SymbolSource?
    private let state: GraphNodeState
    private let tag: (color: SwiftUI.Color, label: Text)?
    private let dragConfiguration: Drag.Configuration?
    private let onDrag: (@MainActor (Drag.Transition) -> Void)?
    private let action: (() -> Void)?
    private let contextMenuContent: ContextMenuContent

    public init(
        _ title: LocalizedStringResource, detail: LocalizedStringResource? = nil, badge: LocalizedStringResource? = nil, symbol: SymbolSource? = nil, state: GraphNodeState = .normal,
        tag: (color: SwiftUI.Color, label: LocalizedStringResource)? = nil, dragConfiguration: Drag.Configuration? = nil, onDrag: (@MainActor (Drag.Transition) -> Void)? = nil,
        action: (() -> Void)? = nil, @ContentBuilder contextMenu: () -> ContextMenuContent = { EmptyView() }
    ) {
        self.title = Text(title)
        self.detail = detail.map(Text.init)
        self.badge = badge.map(Text.init)
        self.symbol = symbol
        self.state = state
        self.tag = tag.map { entry in (entry.color, Text(entry.label)) }
        self.dragConfiguration = dragConfiguration
        self.onDrag = onDrag
        self.action = action
        self.contextMenuContent = contextMenu()
    }

    public var body: some View {
        let label = state.label.map(Text.init)
        interactiveCard.accessibilityAddTraits(state.isSelectedState ? .isSelected : []).accessibilityValue(label ?? Text(verbatim: ""), isEnabled: label != nil)
    }

    @ViewBuilder private var interactiveCard: some View {
        let interactive = card.onHoverIntent { admitted in isHovered = admitted }.cursorStyle(onDrag != nil ? (isDragging ? .grabActive : .grabIdle) : (action != nil ? .link : nil)).pointerDrag(
            dragConfiguration ?? Drag.Configuration(minimumDistance: 3), isEnabled: isEnabled && onDrag != nil,
            onTransition: { transition in
                isDragging = transition.phase == .active
                onDrag?(transition)
            }
        ).contextMenu { contextMenuContent }

        switch action {
        case let activate?: Button(action: activate) { interactive }.buttonStyle(.plain).focused($isFocused)
        case nil: interactive.focusable(isEnabled && onDrag != nil).focused($isFocused)
        }
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: theme.radii.control, style: .continuous)
        let surface = theme.colors.surface
        let (borderColor, stroke): (AdaptiveColor, StrokeStyle) =
            switch state {
            case .normal: (isHovered ? theme.colors.accent : theme.colors.border, StrokeStyle(lineWidth: 1))
            case .current: (theme.colors.accent, StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 3]))
            case .selected: (theme.colors.accent, StrokeStyle(lineWidth: 2))
            case .inSelection: (theme.colors.accent, StrokeStyle(lineWidth: 2, dash: [4, 3]))
            }
        let outline = theme.colors.foreground(borderColor, on: surface, requirement: .ui)
        let primaryInk = theme.colors.foreground(theme.colors.primary, on: surface, requirement: .text)
        let secondaryInk = theme.colors.foreground(theme.colors.secondary, on: surface, requirement: .text)
        let glyphSize = max(12, theme.spacing.md)
        let accentBarWidth = max(2, theme.spacing.xxs)

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                symbol.map { Glyph($0, size: glyphSize).accessibilityHidden(true) }
                title.font(.caption.weight(.semibold)).lineLimit(1)
                switch badge {
                case let badge?:
                    Spacer(minLength: theme.spacing.xs)
                    badge.font(theme.typography.caption2.monospacedDigit()).foregroundStyle(secondaryInk)
                case nil: EmptyView()
                }
            }
            detail.map { text in text.font(theme.typography.caption.monospaced()).foregroundStyle(secondaryInk).lineLimit(1).truncationMode(.middle) }
            (differentiateWithoutColor ? tag?.label : nil).map { text in text.font(theme.typography.caption2).foregroundStyle(secondaryInk).lineLimit(1) }
        }.foregroundStyle(primaryInk).padding(theme.spacing.sm).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).background(surface, in: shape).overlay(alignment: .leading) {
            tag.map { tag in
                Rectangle().fill(tag.color).frame(width: accentBarWidth).accessibilityElement(children: .ignore).accessibilityLabel(tag.label).accessibilityHidden(differentiateWithoutColor)
            }
        }.clipShape(shape).overlay { shape.strokeBorder(outline, style: stroke).allowsHitTesting(false).accessibilityHidden(true) }.selectionCue(state.isSelectedState, in: shape).focusVisibleRing(
            isFocused: isFocused, in: shape
        ).contentShape(shape).accessibilityElement(children: .combine)
    }
}
