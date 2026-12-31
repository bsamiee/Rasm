internal import Foundation
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct WorkbenchPaneView<Pane: Hashable & Sendable>: View {
    let content: Subview?
    let isActive: Bool
    let isClosing: Bool
    let onActivate: @MainActor () -> Void
    let onClose: @MainActor () -> Void
    let onMoveFocus: @MainActor (MoveCommandDirection) -> Void
    let drag: @MainActor () -> SplitDropPayload<Pane>
    let isDragging: Bool
    let onDrag: @MainActor (DragSession) -> Void
    let acceptsDrop: @MainActor (SplitDropPayload<Pane>.ID, Edge?) -> Bool
    let onDrop: @MainActor (SplitDropPayload<Pane>.ID, Edge?) -> Void
    let destinations: [(id: Pane, title: LocalizedStringResource)]
    let canMove: @MainActor (Pane, Edge?) -> Bool
    let move: @MainActor (Pane, Edge?) -> Void

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics

    @FocusState private var isHeaderFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            (content?.containerValues.workbenchPane).map(header)
            Group {
                switch content {
                case let content?: content
                case nil: ProgressView(LocalizedStringResource.loading)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.focusable(interactions: .activate).focusSection().onMoveCommand(perform: onMoveFocus).modifier(WorkbenchZoneDrop<Pane>(isEnabled: isDragging, validate: acceptsDrop, perform: onDrop))
    }

    private func header(_ panel: WorkbenchPaneDescriptor) -> some View {
        let closeTitle = panel.closeTitle
        let isHeaderActive = isActive && appearsActive
        let edges: [Edge?] = Edge.sides.map(Optional.some) + [nil]
        return HStack(spacing: metrics.header.itemSpacing.length(or: theme.spacing.sm)) {
            Button(action: onActivate) { WorkbenchPaneLabel(panel: panel, spacing: metrics.header.labelSpacing).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect) }.buttonStyle(
                .plain
            ).focused($isHeaderFocused).focusEffectDisabled().focusVisibleRing(isFocused: isHeaderFocused).draggable(SplitDropPayload<Pane>.self) { drag() }.dragConfiguration(.movesWithinApp)
                .onDragSessionUpdated(onDrag)

            if panel.isPinned {
                Image(systemName: "pin.fill").accessibilityLabel(Text(.pinned))
            } else {
                Button(action: onClose) { Image(systemName: "xmark").accessibilityLabel(Text(closeTitle)) }.buttonStyle(.borderless).help(Text(closeTitle)).disabled(isClosing)
            }
        }.font(theme.typography.caption).padding(.horizontal, metrics.header.horizontalPadding.length(or: theme.spacing.sm)).padding(
            .vertical, metrics.header.verticalPadding.length(or: theme.spacing.xs)
        ).surface(.material(.bar), in: Rectangle()).foregroundStyle(isHeaderActive ? theme.colors.primary : theme.colors.secondary).opacity(appearsActive ? 1 : theme.controls.inactiveOpacity)
            .contextMenu {
                panel.isPinned ? nil : Button(closeTitle, action: onClose).disabled(isClosing)
                destinations.isEmpty
                    ? nil
                    : Menu(LocalizedStringResource.movePanel) {
                        ForEach(destinations, id: \.id) { target in
                            Menu(target.title) {
                                ForEach(edges.filter { canMove(target.id, $0) }, id: \.self) { edge in Button(edge?.titles.place ?? LocalizedStringResource.swap) { move(target.id, edge) } }
                            }
                        }
                    }
            }
    }
}
