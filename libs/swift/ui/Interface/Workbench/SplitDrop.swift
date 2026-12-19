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

// --- [MODELS] --------------------------------------------------------------------------

struct SplitDropPayload: Codable, Identifiable, Sendable, Transferable {
    let id: UUID

    static var transferRepresentation: some TransferRepresentation { CodableRepresentation(contentType: .data) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct WorkbenchZoneDrop: ViewModifier {
    let validate: (UUID, SplitDropZone) -> Bool
    let perform: (UUID, SplitDropZone) -> Void

    @Environment(\.layoutDirection) private var direction
    @Environment(\.theme) private var theme
    @Environment(\.workbenchMetrics) private var metrics
    @State private var preview: SplitDropZone?

    func body(content: Content) -> some View {
        content.contentShape(.rect).dropDestination(for: SplitDropPayload.self) { payloads, session in
            acceptedDrop(in: session, token: payloads.first?.id).map { perform($0.token, $0.zone) } ?? ()
            preview = nil
        }.onDropSessionUpdated { session in
            let next: SplitDropZone? =
                switch session.phase {
                case .entering, .active: acceptedDrop(in: session, token: session.localSession?.draggedItemIDs(for: UUID.self).first)?.zone
                case .exiting, .ended, .dataTransferCompleted: nil
                @unknown default: nil
                }
            $preview.commit(next)
        }.dropConfiguration { session in
            let drop = acceptedDrop(in: session, token: session.localSession?.draggedItemIDs(for: UUID.self).first)
            return DropConfiguration(operation: drop != nil ? .move : .cancel)
        }.overlay { preview.map(highlight) }
    }

    private func acceptedDrop(in session: DropSession, token: UUID?) -> (token: UUID, zone: SplitDropZone)? {
        token.flatMap { token in
            let zone = SplitDropZone.resolve(session, layoutDirection: direction, edgeFraction: metrics.dropZoneEdgeFraction)
            return validate(token, zone) ? (token, zone) : nil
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
