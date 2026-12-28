internal import Accessibility
internal import Algorithms
internal import AppKit
internal import Color
internal import ColorUI
public import CoreGraphics
internal import Desktop
public import Foundation
public import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct GraphMap: View, Equatable {
    let plain: [CGRect]
    let highlighted: [CGRect]
    let transform: CGAffineTransform
    let colors: [SwiftUI.Color]

    var body: some View {
        SwiftUI.Canvas { graphics, _ in zip([plain, highlighted], colors).forEach { frames, color in graphics.fill(Path { path in path.addRects(frames, transform: transform) }, with: .color(color)) }
        }
    }
}

public struct GraphOverview: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.theme.radii.control) private var cornerRadius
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
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let overview = CanvasViewport().resized(to: size, backingScale: 1)
        let projection = bounds.flatMap { overview.fitted(to: $0, policy: CanvasFit(margin: graphStyle.node.overviewMargin, maximumScale: .infinity)) }
        let (plain, highlighted) = nodes.partitioned(by: \.highlighted)
        let pan = { (value: DragGesture.Value) in
            switch projection {
            case let fitted?: viewport = viewport.centering(on: value.location.applying(fitted.viewportToWorld)).constrained(to: limits.region(around: bounds))
            case nil: ()
            }
        }

        ZStack(alignment: .topLeading) {
            projection.map { fitted in
                GraphMap(plain: plain.map(\.frame), highlighted: highlighted.map(\.frame), transform: fitted.worldToViewport, colors: [palette[.border].swiftUIColor, palette[.accent].swiftUIColor])
                    .equatable()
            }
            projection.flatMap { fitted -> CGRect? in
                let visible = viewport.visibleWorldBounds()
                return visible.isNull ? nil : visible.applying(fitted.worldToViewport)
            }.map { visible in Rectangle().strokeBorder(palette[.primary].swiftUIColor, lineWidth: 1).frame(width: visible.width, height: visible.height).offset(x: visible.minX, y: visible.minY) }
        }.environment(\.layoutDirection, .leftToRight).frame(width: size.width, height: size.height, alignment: .topLeading).background(palette[.panel].swiftUIColor, in: shape).clipShape(shape)
            .hairlineBorder(palette[.border].swiftUIColor, in: shape).contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged(pan).onEnded(pan)).accessibilityElement(
                children: .ignore
            ).accessibilityLabel(Text("Graph Overview", bundle: .module))
    }
}

public struct GraphCanvas<NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable, NodeContent: View>: View {
    private struct DraggingNode {
        let id: NodeID
        let grip: CanvasGrip
        let origins: [NodeID: CGPoint]
        let guides: [CanvasAlignmentGuide]
    }

    private struct ConnectingDraft {
        let source: (owner: NodeID, port: PortID)
        let pointerWorld: CGPoint
        let target: (owner: NodeID, port: PortID)?
    }

    private final class Routing {
        private var held: (revision: GraphRevision, style: GraphStyle.Edge, requests: GraphRouteRequests<EdgeID>)?

        func requests(of model: GraphModel<NodeID, PortID, EdgeID, PortKind>, edgeStyle: GraphStyle.Edge) -> GraphRouteRequests<EdgeID> {
            let current = held.flatMap { $0.revision === model.revision && $0.style == edgeStyle ? $0.requests : nil } ?? model.routeRequests(edgeStyle: edgeStyle)
            held = (model.revision, edgeStyle, current)
            return current
        }
    }

    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.undoManager) private var undoManager
    @Namespace private var rotor
    @Binding private var model: GraphModel<NodeID, PortID, EdgeID, PortKind>
    @Binding private var viewport: CanvasViewport
    @State private var routing = Routing()
    private var routes = GraphRouteSearch<EdgeID>()
    @State private var draggingNode: DraggingNode?
    @State private var connectingDraft: ConnectingDraft?
    @State private var keyboardPending: (owner: NodeID, port: PortID)?
    @State private var refusal: (point: CGPoint, reason: GraphConnectionRejection)?
    @State private var undoTarget = NSObject()
    @State private var alignment = NSAlignmentFeedbackFilter()
    @FocusState private var canvasFocused: Bool

    private let policy: GraphConnectionPolicy<PortKind>
    private let limits: CanvasLimits
    private let requestedFit: CanvasFit?
    private let showsOverview: Bool
    private let draftStyle: GraphEdgeStyle
    private let connectionStyle: @MainActor (PortID, PortID) -> GraphEdgeStyle
    private let makeEdgeID: @MainActor (PortID, PortID) -> EdgeID
    private let onConnectionRejected: (@MainActor (GraphConnectionRejection) -> Void)?
    private let nodeLabel: (GraphNodeSpec<NodeID, PortID, PortKind>) -> Text
    private let nodeContent: (GraphNodeSpec<NodeID, PortID, PortKind>, GraphNodeState, Bool) -> NodeContent

    public init(
        model: Binding<GraphModel<NodeID, PortID, EdgeID, PortKind>>, viewport: Binding<CanvasViewport>, policy: GraphConnectionPolicy<PortKind> = .standard, limits: CanvasLimits = .unlimited,
        fit: CanvasFit? = nil, showsOverview: Bool = false, draftStyle: GraphEdgeStyle = .bezier(),
        connectionStyle: @escaping @MainActor (PortID, PortID) -> GraphEdgeStyle = { _, _ in .obstacleAware() }, makeEdgeID: @escaping @MainActor (PortID, PortID) -> EdgeID,
        onConnectionRejected: (@MainActor (GraphConnectionRejection) -> Void)? = nil, nodeLabel: @escaping (GraphNodeSpec<NodeID, PortID, PortKind>) -> Text,
        @ContentBuilder nodeContent: @escaping (GraphNodeSpec<NodeID, PortID, PortKind>, GraphNodeState, _ isReadable: Bool) -> NodeContent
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
        self.nodeLabel = nodeLabel
        self.nodeContent = nodeContent
    }

    // --- [PRESENTATION]

    private func visiblePort(_ endpoint: (owner: NodeID, port: PortID)) -> PortID? { model.visibleOwner(of: endpoint.port) == endpoint.owner ? endpoint.port : nil }

    private var pendingPortID: PortID? { keyboardPending.flatMap(visiblePort) }

    public var body: some View {
        let drag = draggingNode.flatMap { model.visibleNode($0.id) == nil ? nil : $0 }
        let previewOrigins = drag?.origins.filter { model.visibleNode($0.key) != nil } ?? [:]
        let draft = connectingDraft.flatMap { visiblePort($0.source) == nil ? nil : $0 }
        let snapped = draft.flatMap(\.target).flatMap(visiblePort)
        let settled = routing.requests(of: model, edgeStyle: graphStyle.edge)
        let requests = previewOrigins.isEmpty ? settled : model.routeRequests(settled, moving: previewOrigins, edgeStyle: graphStyle.edge)
        let routeCache = routes.cache
        let pending = pendingPortID
        let contentBounds = model.contentBounds

        ZStack(alignment: .bottomTrailing) {
            commands(
                on: InfiniteCanvas(
                    viewport: $viewport, contentBounds: contentBounds, limits: limits, fit: requestedFit ?? CanvasFit(margin: theme.spacing.lg, followsContent: false),
                    subject: { point in
                        let concealed = model.concealedNodeIDs
                        return model.nodeIndex.entries(containing: point).last { entry in !concealed.contains(entry.id) }?.bounds
                    },
                    onSelection: { _ in
                        focus(port: nil)
                        keyboardPending = nil
                        refusal = nil
                    }
                ) { region in
                    let activeWorld = region.world(margin: graphStyle.node.visibilityMargin)
                    let isReadable = region.scale >= graphStyle.node.readableZoomThreshold
                    let visibleNodes = model.visibleNodeIDs(in: region, margin: graphStyle.node.visibilityMargin)
                    let nodeIDs = previewOrigins.isEmpty ? visibleNodes : Array(chain(visibleNodes, previewOrigins.keys).uniqued())
                    let visibleSpecs = nodeIDs.compactMap(model.node(for:))
                    let visibleEdges = model.visibleEdgeIDs(in: region, requests: requests, routeCache: routeCache, margin: graphStyle.node.visibilityMargin)
                    ForEach(model.groups) { group in
                        switch model.groupBounds(for: group) {
                        case let rect? where !activeWorld.isNull && rect.intersects(activeWorld):
                            let shape = RoundedRectangle(cornerRadius: theme.radii.panel, style: .continuous)
                            shape.fill(theme.colors.panel.opacity(group.isCollapsed ? 1 : 0.35)).overlay { shape.strokeBorder(theme.colors.border, lineWidth: 1) }.allowsHitTesting(false).overlay(
                                alignment: group.isCollapsed ? .leading : .topLeading
                            ) { disclosure(of: group) }.canvasPlacement(.bounds(rect))
                        default: EmptyView()
                        }
                    }

                    ForEach(visibleEdges, id: \.self) { id in
                        switch requests[id] {
                        case let request?:
                            let outcome = routeCache.cachedOutcome(for: id, request: request) ?? GraphEdgeRouter.preview(request)
                            placedEdge(request, outcome: outcome, scale: region.scale, isSelected: model.selectedEdges.contains(id)) {
                                model.setSelectedEdges([id])
                                model.setSelection([])
                            }
                        case nil: EmptyView()
                        }
                    }

                    switch (draft, draft.flatMap { model.portPlacements[$0.source.port] }) {
                    case (let draft?, let source?):
                        let target = snapped.flatMap { model.portPlacements[$0] }
                        let request = GraphRouteRequest(
                            start: source.center, end: target?.center ?? draft.pointerWorld, startEdge: source.edge, endEdge: target?.edge ?? .leading, startTangent: source.tangent,
                            endTangent: target?.tangent, style: draftStyle, edgeStyle: graphStyle.edge)
                        placedEdge(request, outcome: GraphEdgeRouter.preview(request), scale: region.scale, isSelected: true)
                    default: EmptyView()
                    }

                    ForEach(visibleSpecs) { spec in
                        let origin = previewOrigins[spec.id] ?? spec.frame.origin
                        let displayFrame = CGRect(origin: origin, size: spec.frame.size)
                        nodeContent(spec, state(of: spec.id), isReadable).graphConnections(for: PortID.self) { measured in
                            let offsets = measured.compactMapKeyedValues { id, placement -> GraphPortGeometry? in
                                let center = CGPoint(x: placement.center.x / region.scale, y: placement.center.y / region.scale)
                                let offset = GraphPortGeometry(center: center, edge: placement.edge, tangent: placement.tangent)
                                return model.needsMeasurement(offset, of: id, in: spec.id) ? offset : nil
                            }
                            offsets.isEmpty ? nil : Color.clear.onChange(of: offsets, initial: true) { _, updated in model.applyMeasuredPorts(updated, in: spec) }
                        }.pointerDrag(
                            Drag.Configuration(minimumDistance: graphStyle.node.dragMinimumDistance, cancelsOnEscape: true), coordinateSpace: .canvasViewport,
                            onTransition: { transition in handleNodeDrag(spec.id, transition: transition) }
                        ).simultaneousGesture(
                            TapGesture().onEnded {
                                model.select(spec.id, modifiers: EventModifiers(appKitFlags: NSEvent.modifierFlags))
                                canvasFocused = true
                            }
                        ).accessibilityRotorEntry(id: spec.id, in: rotor).canvasPlacement(.bounds(displayFrame))

                        ForEach(isReadable ? spec.ports : []) { port in
                            let geometry = model.portPlacements[port.id]
                            let center = geometry.map { CGPoint(x: $0.center.x + (origin.x - spec.frame.origin.x), y: $0.center.y + (origin.y - spec.frame.origin.y)) }
                            switch center {
                            case let point?:
                                let highlighted = snapped == port.id || pending == port.id || model.focusedPortID == port.id
                                GraphPortView(
                                    port, isConnected: model.edgeCount(for: port.id) > 0, isHighlighted: highlighted, coordinateSpace: .canvasViewport,
                                    activation: .action { handlePortActivate((spec.id, port.id)) }, onDrag: { transition in handlePortDrag(from: (spec.id, port.id), transition: transition) },
                                    onDetach: {
                                        _ = visiblePort((spec.id, port.id)).map { id in edit(.init("Detach Connections", bundle: .module)) { $0.detachAll(for: id) > 0 } }
                                    }
                                ).canvasPlacement(.point(point, anchor: .center))
                            case nil: EmptyView()
                            }
                        }
                    }

                    ForEach(drag?.guides ?? [], id: \.self) { guide in
                        let lineRect: CGRect =
                            switch guide.axis {
                            case .vertical: CGRect(x: guide.coordinate - 0.5, y: guide.span.lowerBound, width: 1, height: max(1, guide.span.upperBound - guide.span.lowerBound))
                            case .horizontal: CGRect(x: guide.span.lowerBound, y: guide.coordinate - 0.5, width: max(1, guide.span.upperBound - guide.span.lowerBound), height: 1)
                            }
                        Rectangle().fill(theme.colors.accent).allowsHitTesting(false).accessibilityHidden(true).canvasPlacement(.bounds(lineRect))
                    }

                    refusal.map { refused in
                        Text(refused.reason.label).font(theme.typography.caption).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs).background(
                            theme.colors.panel, in: Capsule()
                        ).overlay { Capsule().strokeBorder(theme.colors.warning, lineWidth: 1) }.padding(.top, theme.spacing.md).allowsHitTesting(false).canvasPlacement(
                            .point(refused.point, anchor: .top))
                    }
                }.environment(\.canvasReservedKeys, model.selection.isEmpty ? [] : [.leftArrow, .rightArrow, .upArrow, .downArrow]).environment(\.canvasReservedModifiers, .shift).marqueeSelection(
                    selection: marqueeSelection,
                    itemFrames: { model.visibleNodeIDs(in: viewport.region, margin: 0).compactMap { id in model.node(for: id).map { (id: id, frame: $0.frame.applying(viewport.worldToViewport)) } } },
                    minimumDistance: canvasStyle.panDragMinimumDistance, shouldBegin: isEmptyCanvas
                ).focusable(true, interactions: .edit).focused($canvasFocused).onKeyPress { handleKeyPress($0) }
            ).task(id: requests) { await routes.resolve(requests) }.onChange(of: pending) { _, _ in
                keyboardPending = pendingPortID.flatMap { _ in keyboardPending }
            }.onChange(of: draft?.source.port) { _, _ in
                connectingDraft = connectingDraft.flatMap { current in visiblePort(current.source).map { _ in current } }
            }

            switch showsOverview {
            case true:
                let nodes = model.visibleNodes.map { ($0.frame, $0.isPinned || model.selection.contains($0.id)) }
                let cards = model.groups.filter(\.isCollapsed).compactMap { group in
                    model.groupBounds(for: group).map { ($0, !group.memberNodeIDs.isDisjoint(with: model.pinnedNodes)) }
                }
                GraphOverview(nodes: nodes + cards, bounds: contentBounds, viewport: $viewport, limits: limits).padding(theme.spacing.sm)
            case false: EmptyView()
            }
        }
    }

    private func state(of nodeID: NodeID) -> GraphNodeState {
        switch nodeID {
        case _ where model.selection.contains(nodeID): model.selection.count > 1 ? .inSelection : .selected
        case _ where model.focusedNodeID == nodeID: .current
        default: .normal
        }
    }

    private var marqueeSelection: Binding<Set<NodeID>> {
        let graph = $model
        return Binding {
            graph.wrappedValue.selection
        } set: { selected in
            graph.wrappedValue.setSelection(selected)
        }
    }

    private func isEmptyCanvas(at point: CGPoint) -> Bool {
        let concealed = model.concealedNodeIDs
        let port = graphStyle.port
        let place = point.applying(viewport.viewportToWorld)
        let touched = model.nodeIndex.entries(containing: place).map(\.id)
        let ports = model.portIndex.matches(within: (max(port.minimumDiameter, port.diameter) / 2 + port.hitTargetOutset) / viewport.scale, of: place)
        let owners = ports.compactMap { match in model.ownerNodeID(for: match.entry.id) }
        return EventModifiers(appKitFlags: NSEvent.modifierFlags).contains(.shift) && concealed.isSuperset(of: touched + owners)
    }

    private func commands(on canvas: some View) -> some View {
        let nodes = model.visibleNodes
        let canDelete = !model.selection.isEmpty || !model.selectedEdges.isEmpty || model.focusedPortID.map { model.edgeCount(for: $0) > 0 } == true
        return canvas.onDeleteCommand(perform: canDelete ? { delete() } : nil).onCommand(#selector(NSResponder.selectAll(_:)), perform: nodes.isEmpty ? nil : { model.setSelection(Set(nodes.map(\.id))) }).accessibilityRotor(
            Text("Nodes", bundle: .module)
        ) { ForEach(nodes) { node in AccessibilityRotorEntry(nodeLabel(node), id: node.id, in: rotor) { reveal([node.frame]) } } }.onDisappear {
            undoManager?.removeAllActions(withTarget: undoTarget)
        }
    }

    private func disclosure(of group: GraphGroup<NodeID>) -> some View {
        let (symbol, state, action): (String, LocalizedStringResource, LocalizedStringResource) =
            group.isCollapsed
            ? ("chevron.forward", .init("Collapsed", bundle: .module), .init("Expand Group", bundle: .module))
            : ("chevron.down", .init("Expanded", bundle: .module), .init("Collapse Group", bundle: .module))
        return Button {
            edit(action) { $0.setCollapsed(!group.isCollapsed, for: group.id) }
        } label: {
            Label(group.title, systemImage: symbol).font(theme.typography.caption2).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityValue(Text(state)).accessibilityHint(Text(action)).padding(theme.spacing.xs)
    }

    private func placedEdge(_ request: GraphRouteRequest, outcome: Result<GraphEdgeRoute, GraphRouteFailure>, scale: CGFloat, isSelected: Bool, action: (() -> Void)? = nil) -> some View {
        let bounds = (try? outcome.get().boundingBox) ?? request.extent
        let edgeStyle = graphStyle.edge
        let padding = max(edgeStyle.minimumHitWidth, edgeStyle.lineWidth * edgeStyle.hitWidthMultiplier) / scale
        let envelope = bounds.insetBy(dx: -padding, dy: -padding)
        let local = CGAffineTransform(translationX: -envelope.minX, y: -envelope.minY).concatenating(CGAffineTransform(scaleX: scale, y: scale))
        return GraphEdge(request, outcome: outcome, transform: local, isSelected: isSelected, action: action).canvasPlacement(.bounds(envelope))
    }

    // --- [INPUT]

    private func handleNodeDrag(_ id: NodeID, transition: Drag.Transition) {
        let started = draggingNode.flatMap { $0.id == id ? $0 : nil }
        func projected(_ sample: Drag.Sample, for spec: GraphNodeSpec<NodeID, PortID, PortKind>) -> DraggingNode {
            let grip = started?.grip ?? CanvasGrip(of: spec.frame.origin, at: sample.startLocation, in: viewport)
            let selected = model.selection.contains(spec.id) ? model.selection : [spec.id]
            let members = started.map { Set($0.origins.keys.filter { model.visibleNode($0) != nil }) } ?? selected
            let rawOrigin = grip.anchor(for: sample.location).applying(viewport.viewportToWorld)
            let nearest = model.alignmentSnap(moving: spec.id, with: members, proposedOrigin: rawOrigin, in: viewport, tolerance: graphStyle.node.alignmentTolerance)
            let snapped = settles(nearest, from: started?.origins[spec.id] ?? spec.frame.origin, orAt: rawOrigin, in: viewport) ? nearest : CanvasAlignmentSnapResult(origin: rawOrigin)
            let offset = CGVector(dx: snapped.origin.x - spec.frame.minX, dy: snapped.origin.y - spec.frame.minY)
            return DraggingNode(id: spec.id, grip: grip, origins: model.origins(of: members, movedBy: offset), guides: snapped.guides)
        }
        switch (transition.phase, transition.sample, model.visibleNode(id)) {
        case (.active, let sample?, let spec?): draggingNode = projected(sample, for: spec)
        case (.ended, let sample?, let spec?) where started != nil:
            let finished = projected(sample, for: spec)
            draggingNode = nil
            edit(.init("Move Nodes", bundle: .module)) { edited in
                edited.setSelection(edited.selection.contains(finished.id) ? edited.selection : [finished.id])
                return edited.moveNodes(to: finished.origins)
            }
        case (.cancelled, _, _), (.pending, _, _), (_, _, nil): draggingNode = nil
        default: ()
        }
    }

    private func settles(_ snapped: CanvasAlignmentSnapResult, from previous: CGPoint, orAt free: CGPoint, in viewport: CanvasViewport) -> Bool {
        switch NSApplication.shared.currentEvent {
        case let event? where NSAlignmentFeedbackFilter.inputEventMask.contains(NSEvent.EventTypeMask(type: event.type)):
            alignment.update(with: event)
            let transform = viewport.worldToViewport
            let token =
                snapped.guides.isEmpty
                ? nil
                : alignment.alignmentFeedbackTokenForMovement(
                    in: nil, previousPoint: previous.applying(transform), alignedPoint: snapped.origin.applying(transform), defaultPoint: free.applying(transform))
            switch token {
            case let felt?:
                alignment.performFeedback([felt], performanceTime: .drawCompleted)
                return true
            case nil: return false
            }
        case _: return true
        }
    }

    private func handlePortDrag(from source: (owner: NodeID, port: PortID), transition: Drag.Transition) {
        let started = connectingDraft.flatMap { $0.source == source ? $0 : nil }
        switch (transition.phase, transition.sample, visiblePort(source), started) {
        case (.active, let sample?, let portID?, _), (.ended, let sample?, let portID?, .some):
            let worldPointer = sample.location.applying(viewport.viewportToWorld)
            let snapped = model.snapPort(near: sample.location, from: portID, in: viewport, retaining: started.flatMap(\.target).flatMap(visiblePort), policy: policy, style: graphStyle.port)
            let reason = snapped == nil ? model.rejection(near: sample.location, from: portID, in: viewport, policy: policy, radius: graphStyle.port.snapViewportRadii.lowerBound) : nil
            refusal = reason.map { (worldPointer, $0) }
            let target = snapped.flatMap { hit in model.visibleOwner(of: hit.portID).map { ($0, hit.portID) } }
            connectingDraft = transition.phase == .active ? ConnectingDraft(source: source, pointerWorld: worldPointer, target: target) : nil
            switch (transition.phase, snapped, reason) {
            case (.ended, let target?, _): connect(portID, to: target.portID)
            case (.ended, nil, let reason?): refuse(reason, at: worldPointer)
            default: ()
            }
        case (.cancelled, _, _, .some), (.pending, _, _, .some), (_, _, nil, .some):
            connectingDraft = nil
            refusal = nil
        default: ()
        }
    }

    private func handlePortActivate(_ endpoint: (owner: NodeID, port: PortID)) {
        switch visiblePort(endpoint) {
        case let portID?:
            focus(port: portID)
            refusal = nil
            let pending = pendingPortID
            keyboardPending = pending == nil ? endpoint : nil
            switch pending {
            case let source? where source != portID: connect(source, to: portID)
            default: ()
            }
        case nil: ()
        }
    }

    private func connect(_ source: PortID, to target: PortID) {
        var next = model
        switch next.connect(id: makeEdgeID(source, target), from: source, to: target, style: connectionStyle(source, target), policy: policy) {
        case .success: commit(next, as: .init("Connect Ports", bundle: .module))
        case .failure(let reason): refuse(reason, at: model.portPlacements[target]?.center)
        }
    }

    private func refuse(_ reason: GraphConnectionRejection, at point: CGPoint?) {
        refusal = point.map { ($0, reason) }
        AccessibilityNotification.Announcement(String(localized: reason.label)).post()
        onConnectionRejected?(reason)
    }

    private func focus(port: PortID?) {
        model.setSelection([])
        model.setSelectedEdges([])
        model.setFocus(node: nil, port: port)
    }

    private func reveal(_ frames: [CGRect]) { viewport = viewport.revealing(frames.reduce(.null) { joined, next in joined.union(next) }, within: limits.region(around: model.contentBounds)) }

    // --- [EDITING]

    @discardableResult private func edit(_ name: LocalizedStringResource, _ change: (inout GraphModel<NodeID, PortID, EdgeID, PortKind>) -> Bool) -> Bool {
        var next = model
        let isChanged = change(&next)
        switch isChanged {
        case true: commit(next, as: name)
        case false: ()
        }
        return isChanged
    }

    private func commit(_ next: GraphModel<NodeID, PortID, EdgeID, PortKind>, as name: LocalizedStringResource) {
        let previous = model
        model = next
        undoManager?.registerUndo(withTarget: undoTarget) { _ in
            let undone = model
            let changed = previous.nodes.filter { undone.node(for: $0.id) != $0 }
            commit(previous, as: name)
            reveal(changed.map(\.frame))
        }
        undoManager?.setActionName(name)
    }

    private func delete() {
        switch (model.selection.isEmpty && model.selectedEdges.isEmpty, model.focusedPortID) {
        case (true, let port?): edit(.init("Detach Connections", bundle: .module)) { $0.detachAll(for: port) > 0 }
        case (_, _): edit(.init("Delete", bundle: .module)) { $0.remove(nodes: $0.selection, edges: $0.selectedEdges) }
        }
    }

    private func nudge(by offset: CGVector, isRepeated: Bool) -> Bool {
        var next = model
        switch (next.moveNodes(to: next.origins(of: next.selection, movedBy: offset)), isRepeated) {
        case (true, true): model = next
        case (true, false): commit(next, as: .init("Move Nodes", bundle: .module))
        case (false, _): return false
        }
        return true
    }

    // --- [KEYBOARD]

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        switch (press.key, press.modifiers) {
        case (.escape, _):
            let hadActive = draggingNode != nil || connectingDraft != nil || pendingPortID != nil || refusal != nil
            draggingNode = nil
            connectingDraft = nil
            keyboardPending = nil
            refusal = nil
            return hadActive ? .handled : .ignored
        case (.tab, let modifiers) where modifiers.contains(.option):
            let nextPort = model.nextFocusablePort(from: model.focusedPortID, direction: modifiers.contains(.shift) ? -1 : 1, wrapping: false)
            focus(port: nextPort)
            switch nextPort.flatMap(model.ownerNodeID(for:)).flatMap(model.node(for:)) {
            case let node?:
                reveal([node.frame])
                return .handled
            case nil: return .ignored
            }
        case (.tab, let modifiers):
            let nextNode = model.nextFocusableNode(from: model.focusedNodeID, direction: modifiers.contains(.shift) ? -1 : 1, wrapping: false)
            switch nextNode.flatMap({ model.node(for: $0) }) {
            case let node?:
                model.select(node.id)
                reveal([node.frame])
                return .handled
            case nil:
                model.setFocus(node: nil)
                return .ignored
            }
        case (.return, _), (.space, _):
            let port = model.focusedPortID.flatMap { id in model.visibleOwner(of: id).map { ($0, id) } }
            switch (port, model.focusedNodeID) {
            case (let endpoint?, _): handlePortActivate(endpoint)
            case (nil, let nodeID?): model.select(nodeID)
            case (nil, nil): return .ignored
            }
            return .handled
        case (KeyEquivalent("z"), let modifiers) where modifiers.contains(.command):
            switch (modifiers.contains(.shift), undoManager?.canUndo, undoManager?.canRedo) {
            case (false, true?, _): undoManager?.undo()
            case (true, _, true?): undoManager?.redo()
            default: return .ignored
            }
            return .handled
        case (_, let modifiers) where modifiers.isDisjoint(with: [.command, .control, .option]) && !model.selection.isEmpty:
            let step = canvasStyle.grid.worldStep(in: viewport) * (modifiers.contains(.shift) ? 10 : 1)
            return press.key.direction.map { direction in nudge(by: CGVector(dx: direction.dx * step, dy: direction.dy * step), isRepeated: press.phase == .repeat) } == true ? .handled : .ignored
        default: return .ignored
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyEquivalent {
    fileprivate var direction: CGVector? {
        switch self {
        case .leftArrow: CGVector(dx: -1, dy: 0)
        case .rightArrow: CGVector(dx: 1, dy: 0)
        case .upArrow: CGVector(dx: 0, dy: -1)
        case .downArrow: CGVector(dx: 0, dy: 1)
        default: nil
        }
    }
}

extension CanvasViewport {
    func revealing(_ rect: CGRect, within region: CGRect?) -> Self {
        rect.isNull || visibleWorldBounds().contains(rect) ? self : centering(on: CGPoint(x: rect.midX, y: rect.midY)).constrained(to: region)
    }
}
