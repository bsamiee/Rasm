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

struct WorkbenchZoneDrop<Item: Sendable>: ViewModifier {
    let isEnabled: Bool
    let validate: (SplitDropPayload<Item>.ID, Edge?) -> Bool
    let perform: (SplitDropPayload<Item>.ID, Edge?) -> Void

    @Environment(\.layoutDirection) private var direction
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics
    @State private var preview: Edge??

    func body(content: Content) -> some View {
        content.contentShape(.rect).dropDestination(for: SplitDropPayload<Item>.self, isEnabled: isEnabled) { payloads, session in
            switch acceptedDrop(of: payloads.first?.id, in: session) {
            case let drop?: perform(drop.id, drop.edge)
            case nil: ()
            }
            preview = nil
        }.onDropSessionUpdated { session in
            let next: Edge?? =
                switch session.phase {
                case .entering, .active: acceptedDrop(of: session.localSession?.draggedItemIDs(for: SplitDropPayload<Item>.ID.self).first, in: session).map(\.edge)
                case .exiting, .ended, .dataTransferCompleted: nil
                @unknown default: nil
                }
            $preview.commit(next)
        }.dropConfiguration { session in
            let drop = acceptedDrop(of: session.localSession?.draggedItemIDs(for: SplitDropPayload<Item>.ID.self).first, in: session)
            return DropConfiguration(operation: drop != nil ? .move : .cancel)
        }.overlay { preview.map(highlight) }
    }

    private func acceptedDrop(of id: SplitDropPayload<Item>.ID?, in session: DropSession) -> (id: SplitDropPayload<Item>.ID, edge: Edge?)? {
        id.flatMap { id in
            let edge = Edge.nearest(to: session.location, in: CGRect(origin: .zero, size: session.size), band: metrics.dropBand)?.physical(in: direction)
            return validate(id, edge) ? (id, edge) : nil
        }
    }

    private func highlight(_ edge: Edge?) -> some View {
        let (width, height): (CGFloat, CGFloat) =
            switch edge?.isHorizontal {
            case true?: (metrics.dropBand, 1)
            case false?: (1, metrics.dropBand)
            case nil: (1, 1)
            }
        let opacity = metrics.dropPreviewOpacity ?? theme.controls.subtleOpacity
        return GeometryReader { proxy in
            Rectangle().fill(theme.colors.accent.swiftUIColor.opacity(opacity)).frame(width: proxy.size.width * width, height: proxy.size.height * height).frame(
                maxWidth: .infinity, maxHeight: .infinity, alignment: edge?.unitPoint.alignment ?? .center)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DragConfiguration { static var movesWithinApp: Self { Self(operationsWithinApp: .init(allowCopy: false, allowMove: true), operationsOutsideApp: .init(allowCopy: false)) } }

extension DragSession {
    func isUnderway(after previous: Bool) -> Bool {
        switch phase {
        case .initial, .active: true
        case .ended(.cancel), .ended(.forbidden), .dataTransferCompleted: false
        case .ended: previous
        @unknown default: previous
        }
    }
}

extension Edge {
    static let sides: [Self] = [.leading, .trailing, .top, .bottom]

    static func nearest(to point: CGPoint, in bounds: CGRect, band: CGFloat = WorkbenchMetrics.standard.dropBand) -> Self? {
        switch (bounds.contains(point), (point.x - bounds.minX) / bounds.width, (point.y - bounds.minY) / bounds.height) {
        case (true, ..<band, _): .leading
        case (true, (1 - band)..., _): .trailing
        case (true, _, ..<band): .top
        case (true, _, (1 - band)...): .bottom
        case (_, _, _): nil
        }
    }

    var titles: (place: LocalizedStringResource, split: LocalizedStringResource) {
        switch self {
        case .leading: (LocalizedStringResource("Leading", bundle: .module), LocalizedStringResource("Split Leading", bundle: .module))
        case .trailing: (LocalizedStringResource("Trailing", bundle: .module), LocalizedStringResource("Split Trailing", bundle: .module))
        case .top: (LocalizedStringResource("Above", bundle: .module), LocalizedStringResource("Split Above", bundle: .module))
        case .bottom: (LocalizedStringResource("Below", bundle: .module), LocalizedStringResource("Split Below", bundle: .module))
        }
    }
}

extension Sequence {
    func first(centeredPast x: CGFloat, in direction: LayoutDirection, center: (Element) -> CGFloat?) -> Element? {
        first { element in center(element).map { direction == .rightToLeft ? $0 < x : $0 > x } ?? false }
    }
}
