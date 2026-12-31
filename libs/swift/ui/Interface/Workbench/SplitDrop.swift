internal import CoreTransferable
internal import Foundation
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

struct SplitDropPayload<Item: Sendable>: Codable, Identifiable, Sendable, Transferable {
    let id: Tagged<Item, UUID>

    static var transferRepresentation: some TransferRepresentation { CodableRepresentation(for: Self.self, contentType: .data).visibility(.ownProcess) }
}

struct SplitDrag: Equatable {
    private var session: DragSession.ID?

    var isUnderway: Bool { session != nil }

    mutating func follow(_ update: DragSession) {
        session =
            switch update.phase {
            case .initial, .active: update.id
            case .ended(.cancel), .ended(.forbidden), .dataTransferCompleted: session == update.id ? nil : session
            case .ended: session
            @unknown default: session
            }
    }
}

struct WorkbenchZoneDrop<Item: Sendable>: ViewModifier {
    private struct Drop: Equatable {
        let id: SplitDropPayload<Item>.ID
        let edge: Edge?
    }

    let isEnabled: Bool
    let validate: (SplitDropPayload<Item>.ID, Edge?) -> Bool
    let perform: (SplitDropPayload<Item>.ID, Edge?) -> Void

    @Environment(\.layoutDirection) private var direction
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics.dropZone) private var metrics

    @State private var preview: Drop?

    func body(content: Content) -> some View {
        content.contentShape(.rect).dropDestination(for: SplitDropPayload<Item>.self, isEnabled: isEnabled) { payloads, session in
            preview = nil
            switch admitted(payloads.map(\.id), in: session) {
            case let drop?: perform(drop.id, drop.edge)
            case nil: ()
            }
        }.onDropSessionUpdated { session in
            let next: Drop? =
                switch session.phase {
                case .entering, .active: admitted(session)
                case .exiting, .ended, .dataTransferCompleted: nil
                @unknown default: nil
                }
            $preview.commit(next)
        }.dropConfiguration { session in DropConfiguration(operation: admitted(session) == nil ? .cancel : .move) }.overlay { preview.map { highlight($0.edge) } }
    }

    private func admitted(_ session: DropSession) -> Drop? { admitted(session.localSession?.draggedItemIDs(for: SplitDropPayload<Item>.ID.self) ?? [], in: session) }

    private func admitted(_ ids: [SplitDropPayload<Item>.ID], in session: DropSession) -> Drop? {
        let bounds = CGRect(origin: .zero, size: session.size)
        let item = ids.count == 1 && bounds.contains(session.location) ? ids.first : nil
        return item.flatMap { id in
            let edge = Edge.nearest(to: session.location, in: bounds, band: metrics.band)?.physical(in: direction)
            return validate(id, edge) ? Drop(id: id, edge: edge) : nil
        }
    }

    private func highlight(_ edge: Edge?) -> some View {
        let isAcross = edge.map(\.isHorizontal)
        let (width, height): (CGFloat, CGFloat) = (isAcross == true ? metrics.band : 1, isAcross == false ? metrics.band : 1)
        return GeometryReader { proxy in
            Rectangle().fill(theme.colors.accent.swiftUIColor.opacity(metrics.opacity(or: theme.controls.subtleOpacity))).frame(width: proxy.size.width * width, height: proxy.size.height * height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge?.unitPoint.alignment ?? .center)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DragConfiguration { static var movesWithinApp: Self { Self(operationsWithinApp: .init(allowCopy: false, allowMove: true), operationsOutsideApp: .init(allowCopy: false)) } }

extension Edge {
    static let sides: [Self] = [.leading, .trailing, .top, .bottom]

    var titles: (place: LocalizedStringResource, split: LocalizedStringResource) {
        switch self {
        case .leading: (LocalizedStringResource.leading, LocalizedStringResource.splitLeading)
        case .trailing: (LocalizedStringResource.trailing, LocalizedStringResource.splitTrailing)
        case .top: (LocalizedStringResource.above, LocalizedStringResource.splitAbove)
        case .bottom: (LocalizedStringResource.below, LocalizedStringResource.splitBelow)
        }
    }

    static func nearest(to point: CGPoint, in bounds: CGRect, band: CGFloat = WorkbenchMetrics.standard.dropZone.band) -> Self? {
        switch (bounds.contains(point), (point.x - bounds.minX) / bounds.width, (point.y - bounds.minY) / bounds.height) {
        case (true, ..<band, _): .leading
        case (true, (1 - band)..., _): .trailing
        case (true, _, ..<band): .top
        case (true, _, (1 - band)...): .bottom
        case (_, _, _): nil
        }
    }
}

extension Sequence {
    func first(centeredPast x: CGFloat, in direction: LayoutDirection, center: (Element) -> CGFloat?) -> Element? {
        first { element in center(element).map { direction == .rightToLeft ? $0 < x : $0 > x } ?? false }
    }
}
