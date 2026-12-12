internal import CoreTransferable
internal import Foundation
internal import SwiftUI
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

struct ListDragItem<EntityID: Hashable & Sendable>: Identifiable, Sendable, Transferable {
    enum ID: Hashable, Sendable {
        case row(UUID, EntityID)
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

    let row: ListHierarchy<Item>.Row
    let hierarchy: ListHierarchy<Item>
    let scope: UUID
    let allows: (Item, Item.ID?, Item.ID?) -> Bool
    let move: ([Item.ID], ReorderDifference<Item.ID, Item.ID?>.Destination) -> Bool
    @Environment(\.theme) private var theme
    @State private var targeted: Zone?

    // --- [DROP]

    func body(content: Content) -> some View {
        content.contentShape(.interaction, .rect).draggable(containerItemID: ListDragItem<Item.ID>.ID.row(scope, row.id)).dropDestination(for: ListDragItem<Item.ID>.self) { _, session in
            placement(in: session).map { drop in _ = move(drop.sources, drop.destination) }
            targeted = nil
        }.dropConfiguration { session in DropConfiguration(operation: placement(in: session) == nil ? .forbidden : .move) }.onDropSessionUpdated { session in
            switch session.phase {
            case .entering, .active: targeted = placement(in: session)?.zone
            default: targeted = nil
            }
        }.overlay {
            switch targeted {
            case .inside: theme.radii.concentricShape(tier: .control).stroke(theme.colors.accent, lineWidth: 2).allowsHitTesting(false).accessibilityHidden(true)
            case .above, .below:
                Color.clear.overlay(alignment: targeted == .above ? .topLeading : .bottomLeading) { Rectangle().fill(theme.colors.accent).frame(height: 2) }.allowsHitTesting(false)
                    .accessibilityHidden(true)
            case nil: EmptyView()
            }
        }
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
            switch fraction {
            case 0.25..<0.75 where row.isBranch: .inside
            case ..<0.5: .above
            default: .below
            }
        let destination: ReorderDifference<Item.ID, Item.ID?>.Destination =
            switch zone {
            case .inside: .init(position: .end, collectionID: row.id)
            case .above: .init(position: .before(row.id), collectionID: row.parent)
            case .below: hierarchy.destination(after: row, excluding: Set(proposed))
            }
        let scoped = !proposed.isEmpty && proposed.count == payload.count && fraction.isFinite
        return scoped && hierarchy.moving(proposed, to: destination, allows: allows) != nil ? (proposed, destination, zone) : nil
    }
}
