public import CoreGraphics
internal import Desktop
public import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphOverview: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.resolvedTheme) private var resolvedTheme
    private let nodes: [(frame: CGRect, highlighted: Bool)]
    private let bounds: CGRect?
    private let limits: CanvasLimits
    @Binding private var viewport: CanvasViewport

    public init(nodes: [(frame: CGRect, highlighted: Bool)], bounds: CGRect?, viewport: Binding<CanvasViewport>, limits: CanvasLimits = .unlimited) {
        self.nodes = nodes
        self.bounds = bounds
        self.limits = limits
        _viewport = viewport
    }

    public var body: some View {
        let size = graphStyle.node.overviewSize
        let nodeColor = resolvedTheme.palette[.border].swiftUIColor
        let selectedColor = resolvedTheme.palette[.accent].swiftUIColor
        let viewportStroke = resolvedTheme.palette[.primary].swiftUIColor
        let shape = RoundedRectangle(cornerRadius: resolvedTheme.radii.control, style: .continuous)

        let overview = CanvasViewport().resized(to: size, backingScale: 1)
        let projection = bounds.flatMap { overview.fitted(to: $0, policy: CanvasFit(margin: graphStyle.node.overviewMargin, maximumScale: .infinity)) }
        return SwiftUI.Canvas { graphics, _ in
            projection.map { fitted in
                nodes.forEach { node in graphics.fill(Path(node.frame.applying(fitted.worldToViewport)), with: .color(node.highlighted ? selectedColor : nodeColor)) }
                let visible = viewport.visibleWorldBounds()
                (!visible.isNull ? visible : nil).map { graphics.stroke(Path($0.applying(fitted.worldToViewport)), with: .color(viewportStroke), lineWidth: 1) }
            }
        }.frame(width: size.width, height: size.height).background(resolvedTheme.palette[.panel].swiftUIColor, in: shape).hairlineBorder(resolvedTheme.palette[.border].swiftUIColor, in: shape)
            .contentShape(Rectangle()).gesture(
                DragGesture(minimumDistance: 0).onChanged { value in
                    projection.map { viewport = viewport.centering(on: value.location.applying($0.viewportToWorld)).constrained(to: limits.region(around: bounds)) }
                }
            ).accessibilityElement(children: .ignore).accessibilityLabel(Text("Graph Overview", bundle: .module))
    }
}

public struct GraphCanvas<NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable, NodeContent: View>: View {
    private struct DraggingNode {
        let id: NodeID
        let grip: CGSize
        let previewOrigin: CGPoint
        let guides: [CanvasAlignmentGuide]
    }

    private struct ConnectingDraft {
        let sourcePortID: PortID
        let pointerWorld: CGPoint
        let snappedPortID: PortID?
    }

    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Binding private var model: GraphModel<NodeID, PortID, EdgeID, PortKind>
    @Binding private var viewport: CanvasViewport
    @State private var routeCache = GraphRouteCache<EdgeID>()
    @State private var draggingNode: DraggingNode?
    @State private var connectingDraft: ConnectingDraft?
    @State private var keyboardPendingPortID: PortID?
    @FocusState private var canvasFocused: Bool

    private let policy: GraphConnectionPolicy<PortKind>
    private let limits: CanvasLimits
    private let requestedFit: CanvasFit?
    private let showsOverview: Bool
    private let draftStyle: GraphEdgeStyle
    private let connectionStyle: @MainActor (PortID, PortID) -> GraphEdgeStyle
    private let makeEdgeID: @MainActor (PortID, PortID) -> EdgeID
    private let onConnectionRejected: (@MainActor (GraphConnectionRejection) -> Void)?
    private let nodeContent: (GraphNodeSpec<NodeID, PortID, PortKind>, GraphNodeState, Bool) -> NodeContent

    public init(
        model: Binding<GraphModel<NodeID, PortID, EdgeID, PortKind>>, viewport: Binding<CanvasViewport>, policy: GraphConnectionPolicy<PortKind> = .standard, limits: CanvasLimits = .unlimited,
        fit: CanvasFit? = nil, showsOverview: Bool = false, draftStyle: GraphEdgeStyle = .bezier(),
        connectionStyle: @escaping @MainActor (PortID, PortID) -> GraphEdgeStyle = { _, _ in .obstacleAware() }, makeEdgeID: @escaping @MainActor (PortID, PortID) -> EdgeID,
        onConnectionRejected: (@MainActor (GraphConnectionRejection) -> Void)? = nil,
        @ViewBuilder nodeContent: @escaping (GraphNodeSpec<NodeID, PortID, PortKind>, GraphNodeState, _ isReadable: Bool) -> NodeContent
    ) {
        _model = model
        _viewport = viewport
        self.policy = policy
        self.limits = limits
        requestedFit = fit
        self.showsOverview = showsOverview
        self.draftStyle = draftStyle
        self.connectionStyle = connectionStyle
        self.makeEdgeID = makeEdgeID
        self.onConnectionRejected = onConnectionRejected
        self.nodeContent = nodeContent
    }

    // --- [PRESENTATION]

    public var body: some View {
        let previewOrigins: [NodeID: CGPoint] = draggingNode.map { [$0.id: $0.previewOrigin] } ?? [:]
        let requests = Dictionary(
            uniqueKeysWithValues: model.edges.compactMap { edge in model.routeRequest(for: edge, edgeStyle: graphStyle.edge, previewOrigins: previewOrigins).map { (edge.id, $0) } })
        let contentBounds = model.contentBounds
        let alignmentColor = theme.colors.accent.color(for: colorScheme, contrast: contrast).swiftUIColor

        ZStack(alignment: .bottomTrailing) {
            InfiniteCanvas(
                viewport: $viewport, contentBounds: contentBounds, limits: limits, fit: requestedFit ?? CanvasFit(margin: theme.spacing.lg, followsContent: false), navigation: .all,
                onSelection: { _ in
                    model.setSelection([])
                    model.setSelectedEdges([])
                    keyboardPendingPortID = nil
                }
            ) { activeViewport in
                let activeWorld = activeViewport.visibleWorldBounds(margin: graphStyle.node.visibilityMargin)
                let isReadable = activeViewport.scale >= graphStyle.node.readableZoomThreshold
                let visibleNodes = model.visibleNodeIDs(in: activeViewport, margin: graphStyle.node.visibilityMargin)
                let visibleSpecs = (visibleNodes + previewOrigins.keys.filter { !visibleNodes.contains($0) }).compactMap { model.node(for: $0) }
                let visibleEdges = model.visibleEdgeIDs(in: activeViewport, requests: requests, routeCache: routeCache, margin: graphStyle.node.visibilityMargin)
                ForEach(model.groups) { group in
                    switch model.groupBounds(for: group) {
                    case let rect? where !activeWorld.isNull && rect.intersects(activeWorld):
                        RoundedRectangle(cornerRadius: theme.radii.panel, style: .continuous).fill(theme.colors.panel.color(for: colorScheme, contrast: contrast).swiftUIColor.opacity(0.35)).overlay {
                            RoundedRectangle(cornerRadius: theme.radii.panel, style: .continuous).strokeBorder(theme.colors.border, lineWidth: 1)
                        }.overlay(alignment: .topLeading) { Text(group.title).font(theme.typography.caption2).padding(theme.spacing.xs) }.allowsHitTesting(false).canvasPlacement(.bounds(rect))
                    default: EmptyView()
                    }
                }

                ForEach(visibleEdges, id: \.self) { id in
                    switch requests[id] {
                    case let request?:
                        let outcome = routeCache.cachedOutcome(for: id, request: request) ?? GraphEdgeRouter.preview(request)
                        placedEdge(request, outcome: outcome, viewport: activeViewport, isSelected: model.selectedEdges.contains(id)) {
                            model.setSelectedEdges([id])
                            model.setSelection([])
                        }
                    case nil: EmptyView()
                    }
                }

                switch (connectingDraft, connectingDraft.flatMap { model.portPlacements[$0.sourcePortID] }) {
                case (let draft?, let source?):
                    let target = draft.snappedPortID.flatMap { model.portPlacements[$0] }
                    let request = GraphRouteRequest(
                        start: source.center, end: target?.center ?? draft.pointerWorld, startEdge: source.edge, endEdge: target?.edge ?? .leading, startTangent: source.tangent,
                        endTangent: target?.tangent, style: draftStyle, edgeStyle: graphStyle.edge)
                    placedEdge(request, outcome: GraphEdgeRouter.preview(request), viewport: activeViewport, isSelected: true)
                default: EmptyView()
                }

                ForEach(visibleSpecs) { spec in
                    let origin = previewOrigins[spec.id] ?? spec.frame.origin
                    let displayFrame = CGRect(origin: origin, size: spec.frame.size)
                    let nodeState: GraphNodeState =
                        switch (model.selection.contains(spec.id), model.focusedNodeID == spec.id) {
                        case (true, _): model.selection.count > 1 ? .inSelection : .selected
                        case (false, true): .current
                        case (false, false): .normal
                        }
                    nodeContent(spec, nodeState, isReadable).graphConnections(for: PortID.self) { measured in
                        let offsets = measured.mapValues { placement in
                            GraphPortPlacement(center: CGPoint(x: placement.center.x / activeViewport.scale, y: placement.center.y / activeViewport.scale), edge: placement.edge)
                        }
                        Color.clear.onChange(of: offsets, initial: true) { _, updated in model.applyMeasuredPorts(updated, in: spec.id) }.onChange(
                            of: offsets.keys.contains { model.awaitsMeasurement(of: $0, in: spec.id) }
                        ) { _, isAwaited in (isAwaited ? offsets : nil).map { model.applyMeasuredPorts($0, in: spec.id) } }
                    }.pointerDrag(
                        Drag.Configuration(minimumDistance: graphStyle.node.dragMinimumDistance, cancelsOnEscape: true), coordinateSpace: .canvasViewport,
                        onTransition: { transition in handleNodeDrag(spec: spec, transition: transition, viewport: activeViewport) }
                    ).canvasPlacement(.bounds(displayFrame))

                    ForEach(isReadable ? spec.ports : []) { descriptor in
                        let geometry = model.portPlacements[descriptor.id]
                        let center = geometry.map { CGPoint(x: $0.center.x + (origin.x - spec.frame.origin.x), y: $0.center.y + (origin.y - spec.frame.origin.y)) }
                        switch center {
                        case let point?:
                            let isConnected = model.edgeCount(for: descriptor.id) > 0
                            let highlighted = connectingDraft?.snappedPortID == descriptor.id || keyboardPendingPortID == descriptor.id || model.focusedPortID == descriptor.id
                            GraphPortView(
                                descriptor.port(isConnected: isConnected), isHighlighted: highlighted, coordinateSpace: .canvasViewport, activation: .action { handlePortActivate(descriptor.id) },
                                onDrag: { transition in handlePortDrag(from: descriptor.id, transition: transition, viewport: activeViewport) }, onDetach: { _ = model.detachAll(for: descriptor.id) }
                            ).canvasPlacement(.point(point, anchor: .center))
                        case nil: EmptyView()
                        }
                    }
                }

                ForEach(draggingNode?.guides ?? [], id: \.self) { guide in
                    let lineRect: CGRect =
                        switch guide.axis {
                        case .vertical: CGRect(x: guide.coordinate - 0.5, y: guide.span.lowerBound, width: 1, height: max(1, guide.span.upperBound - guide.span.lowerBound))
                        case .horizontal: CGRect(x: guide.span.lowerBound, y: guide.coordinate - 0.5, width: max(1, guide.span.upperBound - guide.span.lowerBound), height: 1)
                        }
                    Rectangle().fill(alignmentColor).allowsHitTesting(false).accessibilityHidden(true).canvasPlacement(.bounds(lineRect))
                }
            }.focusable(true, interactions: .edit).focused($canvasFocused).onKeyPress { handleKeyPress($0) }.task(id: requests) {
                let updated = await routeCache.resolving(requests)
                (Task.isCancelled ? nil : updated).map { routeCache = $0 }
            }

            showsOverview
                ? GraphOverview(nodes: model.nodes.map { ($0.frame, $0.isPinned || model.selection.contains($0.id)) }, bounds: contentBounds, viewport: $viewport, limits: limits).padding(
                    theme.spacing.sm) : nil
        }
    }

    private func placedEdge(_ request: GraphRouteRequest, outcome: GraphRouteOutcome, viewport: CanvasViewport, isSelected: Bool, action: (() -> Void)? = nil) -> some View {
        let bounds = outcome.route?.boundingBox ?? request.extent
        let edgeStyle = graphStyle.edge
        let padding = max(edgeStyle.minimumHitWidth, edgeStyle.lineWidth * edgeStyle.hitWidthMultiplier) / viewport.scale
        let envelope = bounds.insetBy(dx: -padding, dy: -padding)
        let local = CGAffineTransform(translationX: -envelope.minX, y: -envelope.minY).concatenating(CGAffineTransform(scaleX: viewport.scale, y: viewport.scale))
        return GraphEdge(
            outcome: outcome.applying(local), fallbackStart: request.start.applying(local), fallbackEnd: request.end.applying(local), isSelected: isSelected, isViewportScaled: true, action: action
        ).canvasPlacement(.bounds(envelope))
    }

    // --- [INPUT]

    private func handleNodeDrag(spec: GraphNodeSpec<NodeID, PortID, PortKind>, transition: Drag.Transition, viewport: CanvasViewport) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?):
            let anchor = spec.frame.origin.applying(viewport.worldToViewport)
            let grip = draggingNode.flatMap { $0.id == spec.id ? $0.grip : nil } ?? CGSize(width: sample.startLocation.x - anchor.x, height: sample.startLocation.y - anchor.y)
            let rawOrigin = CGPoint(x: sample.location.x - grip.width, y: sample.location.y - grip.height).applying(viewport.viewportToWorld)
            let snapped = model.alignmentSnap(moving: spec.id, proposedOrigin: rawOrigin, in: viewport, tolerance: graphStyle.node.alignmentTolerance)
            draggingNode = DraggingNode(id: spec.id, grip: grip, previewOrigin: snapped.origin, guides: snapped.guides)
        case (.ended, _):
            switch draggingNode {
            case let finished? where finished.id == spec.id:
                draggingNode = nil
                model.moveNode(spec.id, to: finished.previewOrigin, recordUndo: true)
            default: draggingNode = nil
            }
        case (.cancelled, _), (.pending, _): draggingNode = nil
        default: ()
        }
    }

    private func handlePortDrag(from portID: PortID, transition: Drag.Transition, viewport: CanvasViewport) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?):
            let worldPointer = sample.location.applying(viewport.viewportToWorld)
            let snapped = model.snapPort(near: sample.location, from: portID, in: viewport, retaining: connectingDraft?.snappedPortID, policy: policy, radii: graphStyle.port.snapViewportRadii)
            connectingDraft = ConnectingDraft(sourcePortID: portID, pointerWorld: worldPointer, snappedPortID: snapped?.portID)
        case (.ended, _):
            let draft = connectingDraft.take()
            switch draft?.snappedPortID {
            case let targetPortID?: connect(portID, to: targetPortID)
            case nil: ()
            }
        case (.cancelled, _), (.pending, _): connectingDraft = nil
        default: ()
        }
    }

    private func handlePortActivate(_ portID: PortID) {
        model.setFocus(node: model.ownerNodeID(for: portID), port: portID)
        switch keyboardPendingPortID {
        case nil: keyboardPendingPortID = portID
        case portID?: keyboardPendingPortID = nil
        case let first?:
            keyboardPendingPortID = nil
            connect(first, to: portID)
        }
    }

    private func connect(_ source: PortID, to target: PortID) {
        switch model.connect(id: makeEdgeID(source, target), from: source, to: target, style: connectionStyle(source, target), policy: policy) {
        case .success: ()
        case .failure(let reason): onConnectionRejected?(reason)
        }
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        switch (press.key, press.modifiers) {
        case (.escape, _):
            let hadActive = draggingNode != nil || connectingDraft != nil || keyboardPendingPortID != nil
            draggingNode = nil
            connectingDraft = nil
            keyboardPendingPortID = nil
            return hadActive ? .handled : .ignored
        case (.tab, let modifiers) where modifiers.contains(.option):
            let nextPort = model.nextFocusablePort(from: model.focusedPortID, direction: modifiers.contains(.shift) ? -1 : 1, wrapping: false)
            model.setFocus(node: nextPort.flatMap { model.ownerNodeID(for: $0) }, port: nextPort)
            return nextPort != nil ? .handled : .ignored
        case (.tab, let modifiers):
            let nextNode = model.nextFocusableNode(from: model.focusedNodeID, direction: modifiers.contains(.shift) ? -1 : 1, wrapping: false)
            model.setFocus(node: nextNode)
            nextNode.map { model.setSelection([$0]) }
            return nextNode != nil ? .handled : .ignored
        case (.return, _), (.space, _):
            switch model.focusedPortID {
            case let portID?:
                handlePortActivate(portID)
                return .handled
            case nil:
                switch model.focusedNodeID {
                case let nodeID?:
                    model.setSelection([nodeID])
                    return .handled
                case nil: return .ignored
                }
            }
        case (.delete, _), (.deleteForward, _):
            switch (!model.selectedEdges.isEmpty, model.focusedPortID) {
            case (true, _): return model.detach(model.selectedEdges) > 0 ? .handled : .ignored
            case (false, let portID?): return model.detachAll(for: portID) > 0 ? .handled : .ignored
            case (false, nil): return .ignored
            }
        case (KeyEquivalent("z"), let modifiers) where modifiers.contains(.command):
            let handled = modifiers.contains(.shift) ? model.redo() : model.undo()
            return handled ? .handled : .ignored
        default: return .ignored
        }
    }
}
