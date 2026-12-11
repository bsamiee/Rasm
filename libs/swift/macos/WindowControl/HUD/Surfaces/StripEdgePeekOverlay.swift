public import AppKit
internal import Appearance
public import CoreGraphics
internal import Effects
internal import MetalPipeline
internal import Motion
internal import Interaction
public import SwiftUI
public import WindowLayout
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum StripEdgeSide: String, Hashable, Sendable {
    case leading
    case trailing

    public var rectEdge: CGRectEdge {
        switch self {
            case .leading: .minXEdge
            case .trailing: .maxXEdge
        }
    }

    public var overlayEdge: OverlayEdgeDirection {
        switch self {
            case .leading: .left
            case .trailing: .right
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct StripEdgePeekIndicator: Identifiable, Equatable, Sendable {
    public let id: String
    public let columnIndex: Int
    public let side: StripEdgeSide
    public let peekRect: CGRect
    public let offscreenWindowFrame: CGRect
    public let memberCount: Int
    public let isHovered: Bool

    public init(
        columnIndex: Int,
        side: StripEdgeSide,
        peekRect: CGRect,
        offscreenWindowFrame: CGRect,
        memberCount: Int,
        isHovered: Bool = false,
    ) {
        self.id = "\(side.rawValue)-\(columnIndex)"
        self.columnIndex = columnIndex
        self.side = side
        self.peekRect = peekRect
        self.offscreenWindowFrame = offscreenWindowFrame
        self.memberCount = memberCount
        self.isHovered = isHovered
    }
}

public struct StripEdgePeekConfiguration: Equatable, Sendable {
    public let peekSize: Double
    public let verticalMarginRatio: Double
    public let indicatorColor: SIMD4<Float>
    public let rimColor: SIMD4<Float>
    public let hdrBoost: Float

    public init(
        peekSize: Double = 1,
        verticalMarginRatio: Double = 0.08,
        indicatorColor: SIMD4<Float> = SIMD4(0.32, 0.64, 1, 0.92),
        rimColor: SIMD4<Float> = SIMD4(1, 1, 1, 0.45),
        hdrBoost: Float = 0.15,
    ) {
        self.peekSize = max(1, peekSize)
        self.verticalMarginRatio = min(max(verticalMarginRatio, 0), 0.35)
        self.indicatorColor = indicatorColor
        self.rimColor = rimColor
        self.hdrBoost = hdrBoost
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@Observable
@MainActor
public final class StripEdgePeekController<WindowID: Hashable & Sendable> {
    public var workspace: StripWorkspace<WindowID>
    public var displayFrame: CGRect
    public var otherDisplayFrames: [CGRect]
    public var gap: Double
    public var configuration: StripEdgePeekConfiguration
    public var hoveredIndicatorID: String?

    public var indicators: [StripEdgePeekIndicator] {
        StripEdgePeekGeometry.indicators(
            workspace: workspace,
            displayFrame: displayFrame,
            otherDisplayFrames: otherDisplayFrames,
            gap: gap,
            configuration: configuration,
            hoveredIndicatorID: hoveredIndicatorID,
        )
    }

    public init(
        workspace: StripWorkspace<WindowID> = StripWorkspace(),
        displayFrame: CGRect = .zero,
        otherDisplayFrames: [CGRect] = [],
        gap: Double = 12,
        configuration: StripEdgePeekConfiguration = StripEdgePeekConfiguration(),
    ) {
        self.workspace = workspace
        self.displayFrame = displayFrame
        self.otherDisplayFrames = otherDisplayFrames
        self.gap = gap
        self.configuration = configuration
    }

    @discardableResult
    public func clickToCenter(_ indicator: StripEdgePeekIndicator) -> StripWorkspace<WindowID> {
        let updated = StripEdgePeekGeometry.centerColumn(
            indicator.columnIndex,
            in: workspace,
            displayFrame: displayFrame,
            gap: gap,
        )
        workspace = updated
        return updated
    }

    public func makeSurfacePanel(
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live,
        onCentered: @escaping @MainActor (StripWorkspace<WindowID>) -> Void = { _ in },
    ) -> SurfacePanel<StripEdgePeekOverlayView<WindowID>> {
        let controller = self
        let panel = SurfacePanel(
            archetype: .hud,
            profileOverride: .hudOverlay(interactive: true),
            makePanel: makePanel,
            spaceBinder: spaceBinder,
            presenter: presenter,
        ) {
            StripEdgePeekOverlayView(controller: controller, onCentered: onCentered)
        }
        panel.setHitRegion { localPoint, _ in
            StripEdgePeekGeometry.containsHit(
                at: localPoint,
                indicators: controller.indicators,
                displayFrame: controller.displayFrame,
            )
        }
        return panel
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum StripEdgePeekGeometry: Sendable {
    public static func indicators<WindowID: Hashable & Sendable>(
        workspace: StripWorkspace<WindowID>,
        displayFrame: CGRect,
        otherDisplayFrames: [CGRect] = [],
        gap: Double = 12,
        configuration: StripEdgePeekConfiguration = StripEdgePeekConfiguration(),
        hoveredIndicatorID: String? = nil,
    ) -> [StripEdgePeekIndicator] {
        guard !workspace.columns.isEmpty, displayFrame.width > 0, displayFrame.height > 0 else {
            return []
        }

        let viewportWidth = Double(displayFrame.width)
        let widths = workspace.columnWidths(viewportWidth: viewportWidth, gap: gap)
        let offsets = Array(
            sequence(state: (index: 0, cursor: 0.0)) { state -> Double? in
                guard state.index < widths.count else { return nil }
                let start = state.cursor
                state.cursor += widths[state.index] + gap
                state.index += 1
                return start
            }
        )
        let peekWidth = CGFloat(configuration.peekSize)
        let insetY = displayFrame.height * CGFloat(configuration.verticalMarginRatio)
        let peekHeight = max(24, displayFrame.height - insetY * 2)

        return workspace.columns.enumerated().compactMap { index, column -> StripEdgePeekIndicator? in
            let colStart = offsets[index] - workspace.viewport.viewOffset
            let colEnd = colStart + widths[index]

            let side: StripEdgeSide? =
                if colEnd <= 1 {
                    .leading
                } else if colStart >= viewportWidth - 1 {
                    .trailing
                } else {
                    nil
                }
            guard let side else { return nil }

            let offscreenFrame = HiddenWindowPlacementResolver.resolve(
                offscreenEdge: side.rectEdge,
                windowSize: CGSize(width: widths[index], height: displayFrame.height),
                displayFrame: displayFrame,
                otherDisplayFrames: otherDisplayFrames,
                peekSize: configuration.peekSize,
            )
            let peekX = side == .leading ? displayFrame.minX : displayFrame.maxX - peekWidth
            let peekRect = CGRect(
                x: peekX,
                y: displayFrame.minY + insetY,
                width: peekWidth,
                height: peekHeight,
            )
            let indicatorID = "\(side.rawValue)-\(index)"
            return StripEdgePeekIndicator(
                columnIndex: index,
                side: side,
                peekRect: peekRect,
                offscreenWindowFrame: offscreenFrame,
                memberCount: column.members.count,
                isHovered: hoveredIndicatorID == indicatorID,
            )
        }
    }

    public static func centerColumn<WindowID: Hashable & Sendable>(
        _ columnIndex: Int,
        in workspace: StripWorkspace<WindowID>,
        displayFrame: CGRect,
        gap: Double = 12,
    ) -> StripWorkspace<WindowID> {
        workspace.focusingColumn(
            columnIndex,
            viewportWidth: Double(displayFrame.width),
            gap: gap,
            centerActive: true,
        )
    }

    public static func localPeekRect(for indicator: StripEdgePeekIndicator, in displayFrame: CGRect) -> CGRect {
        indicator.peekRect.flippedTopLeft(in: displayFrame)
    }

    public static func containsHit(
        at localPoint: CGPoint,
        indicators: [StripEdgePeekIndicator],
        displayFrame: CGRect,
        margin: CGFloat = 6,
    ) -> Bool {
        indicators.contains { indicator in
            localPeekRect(for: indicator, in: displayFrame)
                .insetBy(dx: -margin, dy: -margin)
                .contains(localPoint)
        }
    }

    public static func makePassInput(
        indicators: [StripEdgePeekIndicator],
        displayFrame: CGRect,
        viewport: HUDOverlayViewport,
        configuration: StripEdgePeekConfiguration = StripEdgePeekConfiguration(),
    ) -> WindowProxyPassInput {
        let instances = indicators.map { indicator in
            let localRect = localPeekRect(for: indicator, in: displayFrame)
            let cornerRadius = max(1, configuration.peekSize * 0.5)
            let peekOpacity: Float = indicator.isHovered ? 1 : 0.72
            let peekExtent = Float(max(configuration.peekSize, 4))
            let proxyFlags: WindowProxyPassFlags = indicator.isHovered ? [.hovered, .continuousCorners] : [.continuousCorners]
            return WindowProxyInstanceInput(
                bounds: localRect,
                targetBounds: localRect,
                progress: 0,
                cornerRadii: .uniform(cornerRadius),
                opacity: peekOpacity,
                edgePeekExtent: peekExtent,
                edge: indicator.side.overlayEdge,
                flags: proxyFlags,
            )
        }

        return WindowProxyPassInput(
            viewport: viewport,
            rimColor: configuration.rimColor,
            shadowColor: .zero,
            burnColor: configuration.indicatorColor,
            mode: .edgePeek,
            instances: instances,
            shadowFeather: 0,
            rimWidth: 1,
            hdrBoost: configuration.hdrBoost,
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct StripEdgePeekOverlayView<WindowID: Hashable & Sendable>: View {
    @Environment(\.theme) private var theme

    public let controller: StripEdgePeekController<WindowID>
    public let onCentered: @MainActor (StripWorkspace<WindowID>) -> Void

    public init(
        controller: StripEdgePeekController<WindowID>,
        onCentered: @escaping @MainActor (StripWorkspace<WindowID>) -> Void = { _ in },
    ) {
        self.controller = controller
        self.onCentered = onCentered
    }

    public var body: some View {
        let activeIndicators = controller.indicators
        let displayFrame = controller.displayFrame
        let displaySize = displayFrame.size
        let renderActivity: RenderActivity = activeIndicators.isEmpty ? .paused : .active

        ZStack(alignment: .topLeading) {
            HUDMetalCanvas(renderActivity: renderActivity) { graph, drawable, drawableSize, _, _, _ throws(MetalPipelineError) in
                let target = drawable.texture
                guard !activeIndicators.isEmpty,
                    let pipeline = HUDPipelineRegistry.shared.cachedPipeline(
                        for: .windowProxy(mode: .edgePeek),
                        pixelFormat: target.pixelFormat,
                        device: target.device,
                    )
                else {
                    return
                }
                let viewport = HUDOverlayViewport(
                    drawableSize: drawableSize,
                    pointSize: displaySize,
                )
                let passInput = StripEdgePeekGeometry.makePassInput(
                    indicators: activeIndicators,
                    displayFrame: displayFrame,
                    viewport: viewport,
                    configuration: controller.configuration,
                )
                try HUDPasses.encodeWindowProxies(
                    passInput,
                    texture: nil,
                    pipeline: pipeline,
                    target: target,
                    into: &graph,
                )
            }
            .allowsHitTesting(false)

            ForEach(activeIndicators) { indicator in
                let localRect = StripEdgePeekGeometry.localPeekRect(for: indicator, in: displayFrame)
                let visualWidth = indicator.isHovered ? max(localRect.width * 4, 6) : max(localRect.width, 1)

                Capsule(style: .continuous)
                    .fill(indicator.isHovered ? theme.colors.accent : theme.colors[.highlight])
                    .frame(width: visualWidth, height: max(localRect.height, 24))
                    .contentShape(Rectangle().inset(by: -6))
                    .position(x: localRect.midX, y: localRect.midY)
                    .onHoverIntent(dwell: .immediate) { admitted in
                        controller.hoveredIndicatorID =
                            switch (admitted, controller.hoveredIndicatorID == indicator.id) {
                                case (true, _): indicator.id
                                case (false, true): nil
                                case (false, false): controller.hoveredIndicatorID
                            }
                    }
                    .onTapGesture {
                        let centered = controller.clickToCenter(indicator)
                        onCentered(centered)
                    }
                    .accessibilityLabel("Center off-screen column \(indicator.columnIndex + 1)")
                    .accessibilityAddTraits(.isButton)
            }
        }
    }
}
