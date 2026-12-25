internal import CoreTransferable
internal import Foundation
internal import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

enum SplitDropZone: Hashable, CaseIterable, Sendable {
    case leading
    case trailing
    case top
    case bottom
    case center

    var placement: SplitPlacement? {
        switch self {
        case .leading: .leading
        case .trailing: .trailing
        case .top: .top
        case .bottom: .bottom
        case .center: nil
        }
    }

    var menuTitle: LocalizedStringResource {
        switch self {
        case .leading: LocalizedStringResource("Leading", bundle: .module)
        case .trailing: LocalizedStringResource("Trailing", bundle: .module)
        case .top: LocalizedStringResource("Above", bundle: .module)
        case .bottom: LocalizedStringResource("Below", bundle: .module)
        case .center: LocalizedStringResource("Swap", bundle: .module)
        }
    }

    static func clampedEdgeFraction(_ fraction: CGFloat) -> CGFloat { fraction.isFinite ? min(max(fraction, 0.05), 0.45) : WorkbenchMetrics.standard.dropZoneEdgeFraction }

    static func resolve(point: CGPoint, in bounds: CGRect, edgeFraction: CGFloat = WorkbenchMetrics.standard.dropZoneEdgeFraction) -> Self {
        let horizontal = (point.x - bounds.minX) / bounds.width
        let vertical = (point.y - bounds.minY) / bounds.height
        let band = clampedEdgeFraction(edgeFraction)
        return switch (bounds.contains(point), horizontal, vertical) {
        case (true, ..<band, _): .leading
        case (true, (1 - band)..., _): .trailing
        case (true, _, ..<band): .top
        case (true, _, (1 - band)...): .bottom
        default: .center
        }
    }

    @MainActor fileprivate static func resolve(_ session: DropSession, layoutDirection: LayoutDirection, edgeFraction: CGFloat) -> Self {
        let zone = resolve(point: session.location, in: CGRect(origin: .zero, size: session.size), edgeFraction: edgeFraction)
        return switch (layoutDirection, zone) {
        case (.rightToLeft, .leading): .trailing
        case (.rightToLeft, .trailing): .leading
        default: zone
        }
    }
}

struct SplitDropPayload: Codable, Identifiable, Sendable, Transferable {
    let id: UUID

    static var transferRepresentation: some TransferRepresentation { CodableRepresentation(for: Self.self, contentType: .data).visibility(.ownProcess) }
}

struct WorkbenchZoneDrop: ViewModifier {
    let isEnabled: Bool
    let validate: (UUID, SplitDropZone) -> Bool
    let perform: (UUID, SplitDropZone) -> Void

    @Environment(\.layoutDirection) private var direction
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics
    @State private var preview: SplitDropZone?

    func body(content: Content) -> some View {
        content.contentShape(.rect).dropDestination(for: SplitDropPayload.self, isEnabled: isEnabled) { payloads, session in
            switch acceptedDrop(of: payloads.first?.id, in: session) {
            case let drop?: perform(drop.id, drop.zone)
            case nil: ()
            }
            preview = nil
        }.onDropSessionUpdated { session in
            let next: SplitDropZone? =
                switch session.phase {
                case .entering, .active: acceptedDrop(of: session.localSession?.draggedItemIDs(for: UUID.self).first, in: session)?.zone
                case .exiting, .ended, .dataTransferCompleted: nil
                @unknown default: nil
                }
            $preview.commit(next)
        }.dropConfiguration { session in
            let drop = acceptedDrop(of: session.localSession?.draggedItemIDs(for: UUID.self).first, in: session)
            return DropConfiguration(operation: drop != nil ? .move : .cancel)
        }.overlay { preview.map(highlight) }
    }

    private func acceptedDrop(of id: UUID?, in session: DropSession) -> (id: UUID, zone: SplitDropZone)? {
        id.flatMap { id in
            let zone = SplitDropZone.resolve(session, layoutDirection: direction, edgeFraction: metrics.dropZoneEdgeFraction)
            return validate(id, zone) ? (id, zone) : nil
        }
    }

    private func highlight(_ zone: SplitDropZone) -> some View {
        let band = SplitDropZone.clampedEdgeFraction(metrics.dropZoneEdgeFraction)
        let (width, height, alignment): (CGFloat, CGFloat, Alignment) =
            switch zone {
            case .leading: (band, 1, .leading)
            case .trailing: (band, 1, .trailing)
            case .top: (1, band, .top)
            case .bottom: (1, band, .bottom)
            case .center: (1, 1, .center)
            }
        let opacity = metrics.dropPreviewOpacity ?? theme.controls.subtleOpacity
        return GeometryReader { proxy in
            Rectangle().fill(theme.colors.accent.swiftUIColor.opacity(opacity)).frame(width: proxy.size.width * width, height: proxy.size.height * height).frame(
                maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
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

extension Sequence {
    func first(centeredPast x: CGFloat, in direction: LayoutDirection, center: (Element) -> CGFloat?) -> Element? {
        first { element in center(element).map { direction == .rightToLeft ? $0 < x : $0 > x } ?? false }
    }
}
