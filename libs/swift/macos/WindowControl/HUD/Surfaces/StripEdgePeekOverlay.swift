internal import Algorithms
internal import AppKit
internal import Appearance
internal import CoreGraphics
internal import Foundation
internal import Interaction
internal import ShaderLayout
internal import SwiftUI
internal import WindowLayout
internal import WindowServer
internal import Windowing

// --- [MODELS] --------------------------------------------------------------------------

struct StripEdgePeek: Hashable, Sendable {
    let column: UUID
    let index: Int
    let edge: HorizontalEdge
}

struct StripEdgePeekConfiguration: Equatable, Sendable {
    var peekSize: CGFloat = 1
    var verticalMarginRatio: CGFloat = 0.08
    var hitOutset: CGFloat = 6
    var style = WindowProxyPassInput(rimColor: SIMD4(1, 1, 1, 0.45), shadowColor: .zero, burnColor: SIMD4(0.32, 0.64, 1, 0.92), mode: .edgePeek, shadowFeather: 0, rimWidth: 1)

    var clamped: Self { Self(peekSize: max(1, peekSize), verticalMarginRatio: min(max(verticalMarginRatio, 0), 0.35), hitOutset: hitOutset, style: style) }

    func band(along edge: HorizontalEdge, of size: CGSize, width: CGFloat) -> CGRect {
        let height = max(24, size.height * (1 - 2 * verticalMarginRatio))
        let x: CGFloat =
            switch edge {
            case .leading: 0
            case .trailing: size.width - width
            }
        return CGRect(x: x, y: (size.height - height) / 2, width: width, height: height)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor final class StripEdgePeekOverlayController {
    private let configuration: StripEdgePeekConfiguration
    private let onCenter: @MainActor (UUID) -> Void
    private let panel: SurfacePanel<StripEdgePeekOverlayView?>

    var isVisible: Bool { panel.isPresented }

    init(
        configuration: StripEdgePeekConfiguration = StripEdgePeekConfiguration(), makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, presenter: SurfacePanelPresenter = .live, onCenter: @escaping @MainActor (UUID) -> Void
    ) {
        self.configuration = configuration.clamped
        self.onCenter = onCenter
        self.panel = SurfacePanel(archetype: .hud, profileOverride: .hudOverlay(interactive: true), makePanel: makePanel, spaceBinder: spaceBinder, presenter: presenter) {
            StripEdgePeekOverlayView?.none
        }
    }

    func show(_ peeks: [StripEdgePeek], on display: CGRect) {
        let reach = peeks.map { peek in configuration.band(along: peek.edge, of: display.size, width: configuration.peekSize).insetBy(dx: -configuration.hitOutset, dy: -configuration.hitOutset) }
        panel.setHitRegion { point, _ in reach.contains { band in band.contains(point) } }
        panel.updateContent(StripEdgePeekOverlayView(peeks: peeks, size: display.size, configuration: configuration, onCenter: onCenter))
        panel.show(at: .frame(display.applying(.quartzToAppKit)))
    }

    func hide() { panel.dismiss(animated: false) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StripWorkspace {
    func edgePeeks(in bounds: CGRect, gap: Double) -> [StripEdgePeek] {
        let (minX, maxX) = (Double(bounds.minX), Double(bounds.maxX))
        return zip(columns.indexed(), columnTracks(viewportWidth: bounds.width, gap: gap, from: minX - viewport.viewOffset)).compactMap { column, span -> StripEdgePeek? in
            let edge: HorizontalEdge? =
                switch span.start {
                case ...(minX + 1 - span.length): .leading
                case (maxX - 1)...: .trailing
                default: nil
                }
            return edge.map { side in StripEdgePeek(column: column.element.id, index: column.index, edge: side) }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct StripEdgePeekOverlayView: View {
    @Environment(\.theme) private var theme
    @State private var hovered: Set<UUID> = []

    let peeks: [StripEdgePeek]
    let size: CGSize
    let configuration: StripEdgePeekConfiguration
    let onCenter: @MainActor (UUID) -> Void

    var body: some View {
        let highlighted = hovered
        ZStack(alignment: .topLeading) {
            HUDMetalCanvas { _, _, _ in
                var pass = configuration.style
                pass.instances = peeks.map { peek -> WindowProxyInstanceInput in
                    let band = configuration.band(along: peek.edge, of: size, width: configuration.peekSize)
                    let lit = highlighted.contains(peek.column)
                    let edge: rasm_edge_direction =
                        switch peek.edge {
                        case .leading: .left
                        case .trailing: .right
                        }
                    return WindowProxyInstanceInput(
                        bounds: band, targetBounds: band, progress: 0, cornerRadii: .uniform(max(1, configuration.peekSize / 2)), opacity: lit ? 1 : 0.72,
                        edgePeekExtent: Float(max(configuration.peekSize, 4)), edge: edge, flags: lit ? [.hovered, .continuous_corners] : .continuous_corners)
                }
                return [.windowProxies(pass)]
            }.allowsHitTesting(false)
            ForEach(peeks, id: \.column) { peek in
                let lit = hovered.contains(peek.column)
                let band = configuration.band(along: peek.edge, of: size, width: lit ? max(configuration.peekSize * 4, 6) : configuration.peekSize)
                Capsule(style: .continuous).fill(lit ? theme.colors.accent : theme.colors[.highlight]).frame(width: band.width, height: band.height).contentShape(
                    Rectangle().inset(by: -configuration.hitOutset)
                ).position(x: band.midX, y: band.midY).onHoverIntent { admitted in hovered = admitted ? hovered.union([peek.column]) : hovered.subtracting([peek.column]) }.onTapGesture {
                    onCenter(peek.column)
                }.accessibilityLabel("Center off-screen column \(peek.index + 1)").accessibilityAddTraits(.isButton)
            }
        }
    }
}
