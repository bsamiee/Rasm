internal import Appearance
internal import CoreGraphics
internal import Foundation
internal import Interaction
public import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphNodeState: Equatable, Hashable, CaseIterable, Sendable {
    case normal
    case current
    case selected
    case inSelection

    fileprivate var label: Text? {
        switch self {
            case .normal: nil
            case .current: Text(.current)
            case .selected: Text("Selected", bundle: .module)
            case .inSelection: Text("In Selection", bundle: .module)
        }
    }

    fileprivate var isSelectedState: Bool {
        self == .selected || self == .inSelection
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GraphNode<ContextMenuContent: View>: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @State private var isDragging = false

    private let title: Text
    private let detail: Text?
    private let badge: Text?
    private let symbol: SymbolSource?
    private let state: GraphNodeState
    private let tag: (color: Color, label: Text)?
    private let dragConfiguration: Drag.Configuration?
    private let onDrag: (@MainActor (Drag.Transition) -> Void)?
    private let action: (() -> Void)?
    private let contextMenuContent: ContextMenuContent
    private let hasContextMenu: Bool

    public init(
        _ title: Text,
        detail: Text? = nil,
        badge: Text? = nil,
        symbol: SymbolSource? = nil,
        state: GraphNodeState = .normal,
        tag: (color: Color, label: Text)? = nil,
        dragConfiguration: Drag.Configuration? = nil,
        onDrag: (@MainActor (Drag.Transition) -> Void)? = nil,
        action: (() -> Void)? = nil,
        @ContentBuilder contextMenu: () -> ContextMenuContent = { EmptyView() },
    ) {
        self.title = title
        self.detail = detail
        self.badge = badge
        self.symbol = symbol
        self.state = state
        self.tag = tag
        self.dragConfiguration = dragConfiguration
        self.onDrag = onDrag
        self.action = action
        self.contextMenuContent = contextMenu()
        self.hasContextMenu = ContextMenuContent.self != EmptyView.self
    }

    public var body: some View {
        let label = state.label
        interactiveCard
            .accessibilityAddTraits(state.isSelectedState ? .isSelected : [])
            .accessibilityValue(label ?? Text(verbatim: ""), isEnabled: label != nil)
    }

    @ViewBuilder
    private var interactiveCard: some View {
        let interactive =
            card
            .onAdmittedHover { admitted in
                isHovered = admitted
            }
            .cursorStyle(onDrag != nil ? (isDragging ? .grabActive : .grabIdle) : (action != nil ? .link : nil))
            .pointerDrag(
                dragConfiguration ?? Drag.Configuration(minimumDistance: 3),
                isEnabled: isEnabled && onDrag != nil,
                onTransition: { transition in
                    isDragging = transition.phase == .active
                    onDrag?(transition)
                },
            )
            .contextMenu {
                if hasContextMenu {
                    contextMenuContent
                }
            }

        if let action {
            Button(action: action) { interactive }
                .buttonStyle(.plain)
        } else {
            interactive
        }
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: theme.radii.control, style: .continuous)
        let surface = theme.colors.surface
        let (borderColor, stroke): (AdaptiveColor, StrokeStyle) =
            switch state {
                case .normal:
                    (isHovered ? theme.colors.accent : theme.colors.border, StrokeStyle(lineWidth: 1))
                case .current:
                    (theme.colors.accent, StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 3]))
                case .selected:
                    (theme.colors.accent, StrokeStyle(lineWidth: 2))
                case .inSelection:
                    (theme.colors.accent, StrokeStyle(lineWidth: 2, dash: [4, 3]))
            }
        let outline = theme.colors.foreground(borderColor, on: surface, requirement: .ui)
        let primaryInk = theme.colors.foreground(theme.colors.primary, on: surface, requirement: .text)
        let secondaryInk = theme.colors.foreground(theme.colors.secondary, on: surface, requirement: .text)

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                if let symbol { Glyph(symbol, size: 14) }
                title.font(.caption.weight(.semibold)).lineLimit(1)
                if let badge {
                    Spacer(minLength: theme.spacing.xs)
                    badge.font(.caption2.monospacedDigit()).foregroundStyle(secondaryInk)
                }
            }
            if let detail {
                detail.font(.caption.monospaced()).foregroundStyle(secondaryInk).lineLimit(1).truncationMode(.middle)
            }
            if let tag, differentiateWithoutColor {
                tag.label.font(.caption2).foregroundStyle(secondaryInk).lineLimit(1)
            }
        }
        .foregroundStyle(primaryInk)
        .padding(theme.spacing.sm)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(surface, in: shape)
        .overlay(alignment: .leading) {
            if let tag {
                Rectangle()
                    .fill(tag.color)
                    .frame(width: 3)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(tag.label)
                    .accessibilityHidden(differentiateWithoutColor)
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(outline, style: stroke)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .selectionCue(state.isSelectedState, in: shape)
        .contentShape(shape)
        .accessibilityElement(children: .combine)
    }
}
