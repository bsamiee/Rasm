internal import CoreTransferable
internal import Foundation
internal import SwiftUI
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

struct ListDragItem<EntityID: Hashable & Sendable>: Identifiable, Sendable, Transferable {
    enum ID: Hashable, Sendable {
        case row(Namespace.ID, EntityID)
        case transferred
    }

    let id: ID

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: .data, exporting: { _ in Data() }, importing: { _ in Self(id: .transferred) }).visibility(.ownProcess)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct ListDropTarget<Item: Identifiable & Sendable>: ViewModifier where Item.ID: Sendable {
    // --- [STATE]

    private enum Zone {
        case above
        case inside
        case below
    }

    let row: ListHierarchy<Item>.Row?
    let hierarchy: ListHierarchy<Item>
    let scope: Namespace.ID
    let allows: (Item, Item.ID?, Item.ID?) -> Bool
    let move: ([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Bool
    @Environment(\.theme) private var theme
    @Environment(\.effectiveColorSchemeContrast) private var colorSchemeContrast
    @State private var targeted: Zone?

    // --- [DROP]

    func body(content: Content) -> some View {
        let indicatorWidth = theme.controls.focusRingWidth(for: colorSchemeContrast)
        content.contentShape(.interaction, .rect).dropDestination(for: ListDragItem<Item.ID>.self) { _, session in
            _ = placement(in: session).map { move($0.sources, $0.destination) }
            targeted = nil
        }.dropConfiguration { session in DropConfiguration(operation: admittedZone(in: session) == nil ? .forbidden : .move) }.onDropSessionUpdated { session in
            switch session.phase {
            case .entering, .active: targeted = admittedZone(in: session)
            default: targeted = nil
            }
        }.overlay {
            switch targeted {
            case .inside: theme.surfaceShape(.control).stroke(theme.colors.accent, lineWidth: indicatorWidth).allowsHitTesting(false).accessibilityHidden(true)
            case .above, .below:
                Color.clear.overlay(alignment: targeted == .below && row != nil ? .bottomLeading : .topLeading) { Rectangle().fill(theme.colors.accent).frame(height: indicatorWidth) }
                    .allowsHitTesting(false).accessibilityHidden(true)
            case nil: EmptyView()
            }
        }
    }

    private func admittedZone(in session: DropSession) -> Zone? {
        placement(in: session).flatMap { drop in hierarchy.moving(drop.sources, to: drop.destination, allows: allows).map { _ in drop.zone } }
    }

    private func placement(in session: DropSession) -> (sources: [Item.ID], destination: ReorderDifference<Item.ID, Item.ID?>.Destination, zone: Zone)? {
        let payload = session.localSession?.draggedItemIDs(for: ListDragItem<Item.ID>.ID.self) ?? []
        let proposed = payload.compactMap { id -> Item.ID? in
            switch id {
            case .row(let origin, let entity) where origin == scope: entity
            default: nil
            }
        }
        let fraction = session.location.y / session.size.height
        let zone: Zone =
            switch (row?.isBranch, fraction) {
            case (true?, 0.25..<0.75): .inside
            case (_?, ..<0.5): .above
            default: .below
            }
        let destination: ReorderDifference<Item.ID, Item.ID?>.Destination =
            switch (row, zone) {
            case (nil, _): .init(position: .end, collectionID: nil)
            case (let row?, .inside): .init(position: .end, collectionID: row.id)
            case (let row?, .above): .init(position: .before(row.id), collectionID: row.parent)
            case (let row?, .below): hierarchy.destination(after: row, excluding: Set(proposed))
            }
        let scoped = !proposed.isEmpty && proposed.count == payload.count && session.size.height.isFinite && session.size.height > 0 && fraction.isFinite
        return scoped ? (proposed, destination, zone) : nil
    }
}
