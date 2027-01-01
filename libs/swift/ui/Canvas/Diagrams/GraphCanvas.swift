internal import Accessibility
internal import AppKit
internal import CasePaths
public import CoreGraphics
internal import Encoding
public import Foundation
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphCanvas<
    NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable, NodeContent: View, Background: View
>: View {
    private struct Endpoint: Equatable {
        let owner: NodeID
        let port: GraphPort<PortID, PortKind>
    }

    private struct NodeDrag {
        let node: GraphNodeSpec<NodeID, PortID, PortKind>
        let frames: [NodeID: CGRect]
        let grip: CanvasGrip
        var pointer: CGPoint
        var placement: CanvasAlignmentSnapResult

        var origins: [NodeID: CGPoint] {
            let offset = CGVector(dx: placement.origin.x - node.frame.minX, dy: placement.origin.y - node.frame.minY)
            return frames.mapValues { CGPoint(x: $0.minX + offset.dx, y: $0.minY + offset.dy) }
        }
    }

    private struct Wire {
        let source: Endpoint
        var pointer: CGPoint?
        var end = CGPoint.zero
        var target: Endpoint?
        var reason: GraphConnectionRejection?
    }

    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.undoManager) private var undoManager
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale

    @Namespace private var rotor

    @Binding private var model: GraphModel<NodeID, PortID, EdgeID, PortKind>
    @Binding private var viewport: CanvasViewport

    private var routes = GraphRouteSearch<EdgeID>()

    @State private var ownDocument = GraphDocument<NodeID, PortID, EdgeID, PortKind>()
    @State private var arrangement = GraphArrangement<NodeID, PortID, EdgeID, PortKind>()
    @State private var projection = CanvasProjection()
    @State private var alignment = GraphAlignmentFeedback()
    @State private var moving: CanvasHold<NodeDrag> = .idle
    @State private var wiring: CanvasHold<Wire> = .idle
    @State private var refusal: (point: CGPoint, reason: GraphConnectionRejection)?

    @FocusState private var focus: CanvasFocus?

    private let connections: GraphConnections<PortID, PortKind, EdgeID>
    private let limits: CanvasLimits
    private let requestedFit: CanvasFit?
    private let overview: Alignment?
    private let marqueeModifiers: EventModifiers
    private let nodeLabel: (GraphNodeSpec<NodeID, PortID, PortKind>) -> Text
    private let nodeContent: (GraphNodeSpec<NodeID, PortID, PortKind>, GraphNodeState, Bool) -> NodeContent
    private let background: (CanvasViewport) -> Background

    public init(
        model: Binding<GraphModel<NodeID, PortID, EdgeID, PortKind>>, viewport: Binding<CanvasViewport>, connections: GraphConnections<PortID, PortKind, EdgeID>, limits: CanvasLimits = .unlimited,
        fit: CanvasFit? = nil, overview: Alignment? = nil, marqueeModifiers: EventModifiers = .shift, nodeLabel: @escaping (GraphNodeSpec<NodeID, PortID, PortKind>) -> Text,
        @ContentBuilder background: @escaping (CanvasViewport) -> Background = { CanvasGrid(viewport: $0) },
        @ContentBuilder nodeContent: @escaping (GraphNodeSpec<NodeID, PortID, PortKind>, GraphNodeState, _ isReadable: Bool) -> NodeContent
    ) {
        _model = model
        _viewport = viewport
        self.connections = connections
        self.limits = limits
        requestedFit = fit
        self.overview = overview
        self.marqueeModifiers = marqueeModifiers
        self.nodeLabel = nodeLabel
        self.nodeContent = nodeContent
        self.background = background
    }

    private var document: GraphDocument<NodeID, PortID, EdgeID, PortKind> { ownDocument.attached(to: $model, $viewport, limits: limits, undoManager: undoManager) }

    // --- [PRESENTATION]

    public var body: some View {
        let document = document
        let routing = graphStyle.edge.routing
        let (settled, contentBounds) = arrangement.routes(of: model, edgeStyle: routing)
        let extent = CanvasExtent(content: contentBounds, limits: limits, fit: requestedFit ?? CanvasFit(margin: theme.spacing.lg, followsContent: false))
        let drag = moving.holding.flatMap { isCurrent($0) ? $0 : nil }
        let wire = wiring.holding.flatMap { isCurrent($0) ? $0 : nil }
        let origins = drag?.origins ?? [:]
        let requests = origins.isEmpty ? settled : model.routeRequests(settled, moving: origins, edgeStyle: routing)

        commands(
            on: InfiniteCanvas(
                viewport: $viewport, within: extent, subject: { point in model.nodeIndex.entries(containing: point).last { entry in model.visibleNode(entry.id) != nil }?.bounds },
                onSelection: { _ in clear() }
            ) { region in
                backdrops(in: region, moving: origins)
                edges(in: region, requests: requests)
                wire.map { draft($0, at: region.scale) }
                cards(in: region, moving: origins, wire: wire)
                guides(of: drag, at: region.scale)
                explanation(of: wire)
            } background: { live in
                background(live)
                Color.clear.contentShape(.interaction, Rectangle()).marqueeSelection(
                    selection: Binding(get: { model.selection }, set: { model.setSelection($0) }),
                    intersections: { marquee in projection.viewport.map { model.nodes(touching: marquee, in: $0) } ?? [] }, coordinateSpace: .canvasViewport,
                    minimumDistance: canvasStyle.resolvedPanDrag.minimumDistance, isEnabled: !marqueeModifiers.isEmpty, shouldBegin: startsMarquee)
            }.hosted(by: CanvasHost(projection: projection, focus: $focus, reservedKeys: model.selection.isEmpty ? [] : KeyEquivalent.arrows, reservedModifiers: marqueeModifiers))
        ).onChange(of: requests, initial: true) { routes.update(requests) }.task(id: requests.atRest) { await routes.settle(requests) }.task(id: requests) { await routes.follow(requests) }.overlay(
            alignment: overview ?? .bottomTrailing
        ) {
            overview.map { _ in
                GraphOverview(layers: arrangement.map(of: model), viewport: $viewport, within: extent).environment(\.canvasProjection, projection).padding(
                    graphStyle.overview.padding ?? theme.spacing.sm)
            }
        }.onChange(of: drag == nil && wire?.pointer == nil ? nil : projection.viewport) {
            moving = moving.updated { drag in placed(drag, at: drag.pointer, feelsAlignment: false) }
            wiring = wiring.updated { wire in reaching(wire, to: wire.pointer) }
        }.onChange(of: ObjectIdentifier(model.revision)) {
            moving = moving.updated { drag in isCurrent(drag) ? drag : nil }
            wiring =
                switch wiring {
                case .holding(let pending) where pending.pointer == nil: isCurrent(pending) ? wiring : .idle
                default: wiring.updated { wire in reaching(wire, to: wire.pointer) }
                }
        }.onChange(of: drag?.placement.origin) { _, origin in alignment.displayed = origin }.onChange(of: focus) { document.endNudge() }.onChange(of: model.selection) { document.endNudge() }.onChange(
            of: isEnabled
        ) {
            document.endNudge()
            cancel()
        }.onDisappear {
            (moving, wiring, refusal, alignment.displayed) = (.idle, .idle, nil, nil)
            document.detach()
        }
    }

    private var edgeReach: CGFloat { graphStyle.edge.hitWidth(of: graphStyle.edge.strokeWidth(isSelected: true, focusRing: theme.controls.focusRingWidth)) / 2 }

    private func caption(_ text: Text, border: AdaptiveColor) -> some View {
        text.font(theme.typography.caption).fixedSize().padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs).background(theme.colors.panel, in: Capsule()).hairlineBorder(
            border, in: Capsule()
        ).allowsHitTesting(false)
    }

    private func backdrops(in region: CanvasRegion, moving origins: [NodeID: CGPoint]) -> some View {
        let shown = region.world(margin: graphStyle.visibilityMargin)
        return ForEach(model.groups) { group in
            let bounds = model.groupBounds(for: group, moving: origins).flatMap { bounds in bounds.intersects(shown) ? bounds : nil }
            bounds.map { bounds in backdrop(of: group).canvasPlacement(.bounds(bounds)) }
        }
    }

    private func cards(in region: CanvasRegion, moving origins: [NodeID: CGPoint], wire: Wire?) -> some View {
        let isReadable = region.scale >= graphStyle.node.readableZoomThreshold
        let held = Set(origins.keys).union(wire.map { wire in [wire.source.owner] } ?? [])
        let shown = model.visibleNodeIDs(in: region, margin: graphStyle.visibilityMargin, including: held).compactMap(model.node(for:))
        return ForEach(shown) { spec in
            let frame = spec.frame(moving: origins)
            node(spec, at: frame, in: region, isReadable: isReadable)
            ForEach(spec.ports.filter { port in isShown(port.id, readable: isReadable, wire: wire) }) { port in socket(port, of: spec, at: frame, wire: wire, isReadable: isReadable) }
        }
    }

    private func guides(of drag: NodeDrag?, at scale: CGFloat) -> some View {
        ForEach(drag?.placement.guides ?? [], id: \.self) { guide in
            Rectangle().fill(theme.colors.accent).allowsHitTesting(false).accessibilityHidden(true).canvasPlacement(.bounds(guide.line(width: hairline / scale)))
        }
    }

    private func explanation(of wire: Wire?) -> some View {
        let refused = wire.flatMap { wire in wire.reason.map { reason in (point: wire.end, reason: reason) } } ?? refusal
        return refused.map { point, reason in caption(Text(reason.label), border: theme.colors.warning).padding(.top, theme.spacing.md).canvasPlacement(.point(point, anchor: .top)) }
    }

    private func backdrop(of group: GraphGroup<NodeID>) -> some View {
        let shape = RoundedRectangle(cornerRadius: theme.radii.panel, style: .continuous)
        let (symbol, state, action): (String, LocalizedStringResource, LocalizedStringResource) =
            group.isCollapsed
            ? ("chevron.forward", .init("Collapsed", bundle: .module), .init("Expand Group", bundle: .module))
            : ("chevron.down", .init("Expanded", bundle: .module), .init("Collapse Group", bundle: .module))
        let extent: CGFloat? = group.isCollapsed ? .infinity : nil
        let card = shape.fill(theme.colors.panel.opacity(group.isCollapsed ? 1 : graphStyle.groupOpacity)).hairlineBorder(theme.colors.border, in: shape)
        return card.allowsHitTesting(false).overlay(alignment: .topLeading) {
            Button {
                edit(action) { $0.setCollapsed(!group.isCollapsed, for: group.id) }
            } label: {
                Label(group.title, systemImage: symbol).font(theme.typography.caption2).padding(theme.spacing.xs).frame(maxWidth: extent, maxHeight: extent, alignment: .leading).contentShape(
                    Rectangle())
            }.buttonStyle(.plain).accessibilityValue(Text(state)).accessibilityHint(Text(action))
        }
    }

    private func edges(in region: CanvasRegion, requests: GraphRouteRequests<EdgeID>) -> some View {
        let visible = model.visibleEdgeIDs(in: region, requests: requests, margin: graphStyle.visibilityMargin + edgeReach, outcome: routes.outcome)
        return ForEach(visible.compactMap(model.edge(for:))) { edge in
            requests[edge.id].map { request in
                placed(
                    request, outcome: routes.outcome(for: edge.id, request: request) ?? request.preview(), at: region.scale, isSelected: model.selectedEdges.contains(edge.id),
                    name: Text("\(label(of: edge.sourcePortID, on: edge.sourceNodeID)) to \(label(of: edge.targetPortID, on: edge.targetNodeID))", bundle: .module)
                ) {
                    model.setSelectedEdges([edge.id])
                    model.setSelection([])
                    focus = .canvas
                }
            }
        }
    }

    private func draft(_ wire: Wire, at scale: CGFloat) -> some View {
        let source = wire.pointer.flatMap { _ in model.portPlacements[wire.source.port.id] }
        let target = wire.target.flatMap { model.portPlacements[$0.port.id] }
        return source.map { source in
            let request = GraphRouteRequest(from: source, to: target ?? GraphPortGeometry(center: wire.end, edge: source.edge.opposite), style: connections.draftStyle, edgeStyle: graphStyle.edge)
            return placed(request, outcome: request.preview(), at: scale, isSelected: true)
        }
    }

    private func placed(
        _ request: GraphRouteRequest, outcome: Result<GraphEdgeRoute, GraphRouteFailure>, at scale: CGFloat, isSelected: Bool, name: Text? = nil, action: (() -> Void)? = nil
    ) -> some View {
        let envelope = (outcome.success?.boundingBox ?? request.extent).insetBy(dx: -edgeReach / scale, dy: -edgeReach / scale)
        let local = CGAffineTransform(translationX: -envelope.minX, y: -envelope.minY).concatenating(CGAffineTransform(scaleX: scale, y: scale))
        return GraphEdge(request, outcome: outcome, transform: local, isSelected: isSelected, accessibilityLabel: name, action: action).canvasPlacement(.bounds(envelope))
    }

    private func label(of port: PortID, on node: NodeID) -> Text {
        let (name, title) = (model.node(for: node).map(nodeLabel), model.port(for: port).map { Text($0.title ?? $0.direction.label) })
        return Text("\(name ?? Text(verbatim: "")): \(title ?? Text(verbatim: ""))", bundle: .module)
    }

    private func node(_ spec: GraphNodeSpec<NodeID, PortID, PortKind>, at frame: CGRect, in region: CanvasRegion, isReadable: Bool) -> some View {
        let isSelected = model.selection.contains(spec.id)
        let state: GraphNodeState = isSelected ? (model.selection.count > 1 ? .inSelection : .selected) : model.focusedNodeID == spec.id ? .current : .normal
        return nodeContent(spec, state, isReadable).graphConnections(for: PortID.self) { measured in
            let offsets = measured.mapValues { placement in
                GraphPortGeometry(center: CGPoint(x: placement.center.x / region.scale, y: placement.center.y / region.scale), edge: placement.edge, tangent: placement.tangent)
            }
            Color.clear.onChange(of: offsets, initial: true) { _, offsets in
                switch model.measured(offsets, of: spec, within: 0.5 / region.effectiveBackingScale) {
                case let measured?: model = measured
                case nil: ()
                }
            }
        }.environment(\.alignmentFeedback, nil).graphDrag(
            graphStyle.node.drag, in: .canvasViewport, selecting: canvasStyle.selectionInputKinds, activate: { select(spec.id, modifiers: $0) }, move: { handleNodeDrag(spec.id, $0) }
        ).environment(\.alignmentFeedback, alignment.filter).accessibilityRotorEntry(id: spec.id, in: rotor).canvasPlacement(.bounds(frame))
    }

    private func socket(_ port: GraphPort<PortID, PortKind>, of spec: GraphNodeSpec<NodeID, PortID, PortKind>, at frame: CGRect, wire: Wire?, isReadable: Bool) -> some View {
        let endpoint = Endpoint(owner: spec.id, port: port)
        let (isConnected, isArmed) = (model.edgeCount(for: port.id) > 0, wire?.source == endpoint)
        let name = label(of: port.id, on: spec.id)
        let status = isArmed ? Text("\(name), pending", bundle: .module) : isConnected ? Text("\(name), connected", bundle: .module) : name
        let tag = isReadable ? nil : caption(status, border: theme.colors.border)
        return model.portPlacements[port.id].map { geometry in
            GraphPortView(
                port, isConnected: isConnected, isHighlighted: isArmed || wire?.target == endpoint || model.focusedPortID == port.id, coordinateSpace: .canvasViewport,
                activation: .action { activate(endpoint) }, onDrag: { transition in handleWire(from: endpoint, transition) },
                onDetach: { edit(.init("Detach Connections", bundle: .module)) { $0.detachAll(for: port.id) > 0 } }
            ).accessibilityLabel(name).accessibilityAddTraits(isArmed ? .isSelected : []).overlay(alignment: .bottom) {
                tag?.accessibilityHidden(true).offset(y: graphStyle.port.labelSpacing ?? theme.spacing.xl)
            }.canvasPlacement(.point(geometry.carried(from: spec.frame, to: frame).center, anchor: .center))
        }
    }

    private func commands(on canvas: some View) -> some View {
        let nodes = model.focusableNodes
        let canDelete = !model.selection.isEmpty || !model.selectedEdges.isEmpty || model.focusedPortID.map { model.edgeCount(for: $0) > 0 } == true
        let owns = isEnabled && focus == .canvas
        return canvas.onDeleteCommand(perform: owns && canDelete ? { delete() } : nil).onCommand(
            #selector(NSResponder.selectAll(_:)), perform: owns && !nodes.isEmpty ? { model.setSelection(Set(nodes)) } : nil
        ).onKeyPress(phases: [.down, .repeat, .up], action: handleKeyPress).accessibilityRotor(Text("Nodes", bundle: .module)) {
            ForEach(nodes, id: \.self) { id in model.node(for: id).map { node in AccessibilityRotorEntry(nodeLabel(node), id: id, in: rotor) { [weak document = ownDocument] in document?.reveal(id) } }
            }
        }
    }

    // --- [INPUT]

    private func endpoint(of port: PortID) -> Endpoint? { model.visibleOwner(of: port).flatMap { owner in model.port(for: port).map { Endpoint(owner: owner, port: $0) } } }

    private func isCurrent(_ endpoint: Endpoint) -> Bool { self.endpoint(of: endpoint.port.id) == endpoint }
    private func isCurrent(_ wire: Wire) -> Bool { isCurrent(wire.source) && wire.target.map(isCurrent) != false }
    private func isCurrent(_ drag: NodeDrag) -> Bool { model.visibleNode(drag.node.id) == drag.node && drag.frames.allSatisfy { id, frame in model.visibleNode(id)?.frame == frame } }

    private func isShown(_ port: PortID, readable: Bool, wire: Wire?) -> Bool { readable || model.focusedPortID == port || wire?.source.port.id == port }

    private func isShown(_ port: PortID) -> Bool { isShown(port, readable: projection.viewport.map { $0.scale >= graphStyle.node.readableZoomThreshold } == true, wire: wiring.holding) }

    private func startsMarquee(_ contact: Contact) -> Bool {
        !contact.modifiers.isDisjoint(with: marqueeModifiers)
            && projection.viewport.map { viewport in
                let place = contact.start.applying(viewport.viewportToWorld)
                let isOnNode = model.nodeIndex.entries(containing: place).contains { entry in model.visibleNode(entry.id) != nil }
                let isOnPort = !model.portIndex.matches(within: graphStyle.port.hitRadius / viewport.scale, of: place) { model.visibleOwner(of: $0.id) != nil && isShown($0.id) }.isEmpty
                return !isOnNode && !isOnPort
            } == true
    }

    private func select(_ id: NodeID, modifiers: EventModifiers = []) {
        model.select(id, modifiers: modifiers)
        focus = .canvas
    }

    private func handleNodeDrag(_ id: NodeID, _ transition: Drag.Transition) {
        let feels = transition.sample?.receivedAlignmentInput == true
        func begin(_ sample: Drag.Sample) -> NodeDrag? {
            projection.viewport.flatMap { viewport in
                model.visibleNode(id).flatMap { node in
                    let members = model.selection.contains(id) ? model.selection : [id]
                    let frames = Dictionary(uniqueKeysWithValues: members.compactMap { id in model.node(for: id).map { (id, $0.frame) } })
                    let grip = CanvasGrip(of: node.frame.origin, at: sample.startLocation, in: viewport)
                    let started = NodeDrag(node: node, frames: frames, grip: grip, pointer: sample.startLocation, placement: .init(origin: node.frame.origin))
                    return placed(started, at: sample.location, feelsAlignment: feels)
                }
            }
        }
        let (next, landed): (CanvasHold<NodeDrag>, NodeDrag?) =
            switch moving {
            case .holding(let active) where active.node.id != id: (moving, nil)
            default: moving.receiving(transition, start: begin) { drag, sample in sample.location == drag.pointer ? drag : placed(drag, at: sample.location, feelsAlignment: feels) }
            }
        moving = next
        switch landed {
        case let drag? where isCurrent(drag):
            edit(.init("Move Nodes", bundle: .module)) { edited in
                edited.setSelection(edited.selection.contains(id) ? edited.selection : [id])
                return edited.moveNodes(to: drag.origins)
            }
        case .some, nil: ()
        }
    }

    private func placed(_ drag: NodeDrag, at pointer: CGPoint, feelsAlignment feels: Bool) -> NodeDrag? {
        let displayed = isCurrent(drag) ? projection.viewport : nil
        return displayed.map { viewport in
            let free = drag.grip.anchor(for: pointer).applying(viewport.viewportToWorld)
            let aligned = model.alignmentSnap(
                moving: drag.node.id, with: Set(drag.frames.keys), proposedOrigin: free, in: viewport, tolerance: graphStyle.node.alignmentTolerance,
                searchMargin: graphStyle.node.alignmentSearchMargin)
            var next = drag
            next.pointer = pointer
            next.placement = !feels || alignment.settles(on: aligned, from: free, startingAt: drag.node.frame.origin, in: viewport) ? aligned : CanvasAlignmentSnapResult(origin: free)
            return next
        }
    }

    private func handleWire(from source: Endpoint, _ transition: Drag.Transition) {
        let held: CanvasHold<Wire>
        switch wiring {
        case .holding(let wire) where wire.pointer == nil && transition.phase == .active: held = .idle
        case .holding(let wire) where wire.pointer == nil || wire.source != source: return
        default: held = wiring
        }
        let (next, landed) = held.receiving(transition, start: { reaching(Wire(source: source), to: $0.location) }, follow: { wire, sample in reaching(wire, to: sample.location) })
        (wiring, refusal) = (next, nil)
        switch (landed?.source, landed?.target, landed?.reason) {
        case (let start?, let target?, _): connect(start, to: target)
        case (_, nil, let reason?): refuse(reason, at: landed?.end)
        default: ()
        }
    }

    private func reaching(_ wire: Wire, to pointer: CGPoint?) -> Wire? {
        let displayed = isCurrent(wire) ? projection.viewport : nil
        return displayed.map { viewport in
            pointer.map { pointer in
                let (port, style) = (wire.source.port.id, graphStyle.port)
                let hit = model.snapPort(near: pointer, from: port, in: viewport, retaining: wire.target?.port.id, policy: connections.policy, style: style, where: isShown)
                let reason = hit == nil ? model.rejection(near: pointer, from: port, in: viewport, policy: connections.policy, radius: style.snapViewportRadii.lowerBound, where: isShown) : nil
                return Wire(source: wire.source, pointer: pointer, end: pointer.applying(viewport.viewportToWorld), target: hit.flatMap { endpoint(of: $0.portID) }, reason: reason)
            } ?? wire
        }
    }

    private func activate(_ requested: Endpoint) {
        switch (wiring.holding?.pointer, endpoint(of: requested.port.id)) {
        case (nil, let target?) where target == requested:
            let armed = wiring.holding.flatMap { isCurrent($0.source) ? $0.source : nil }
            focus = .canvas
            focus(port: target.port.id)
            (wiring, refusal) = (armed == nil ? .holding(Wire(source: target)) : .idle, nil)
            switch armed {
            case let source? where source != target: connect(source, to: target)
            case .some, nil: announce(target)
            }
        default: ()
        }
    }

    private func announce(_ endpoint: Endpoint) {
        let title = (endpoint.port.title ?? endpoint.port.direction.label).resolved(in: locale)
        let (isPending, isConnected) = (wiring.holding?.source == endpoint, model.edgeCount(for: endpoint.port.id) > 0)
        let spoken =
            isPending ? String(localized: "\(title), pending", bundle: .module, locale: locale) : isConnected ? String(localized: "\(title), connected", bundle: .module, locale: locale) : title
        AccessibilityNotification.Announcement(spoken).post()
    }

    private func connect(_ first: Endpoint, to second: Endpoint) {
        func confirmed<Value>(_ value: Value) -> Result<Value, GraphConnectionRejection> { isCurrent(first) && isCurrent(second) ? .success(value) : .failure(.missingEndpoint) }
        let ends = confirmed(first.port.id).flatMap { id in model.validateConnection(from: id, to: second.port.id, policy: connections.policy) }
        let named = ends.flatMap { ends in confirmed((source: ends.sourcePort, target: ends.targetPort, id: connections.makeEdgeID(ends.sourcePort, ends.targetPort))) }
        let styled = named.flatMap { edge in confirmed((edge: edge, style: connections.style(edge.source, edge.target))) }
        var next = model
        switch styled.flatMap({ next.connect(id: $0.edge.id, from: $0.edge.source, to: $0.edge.target, style: $0.style, policy: connections.policy) }) {
        case .success: document.commit(next, as: .init("Connect Ports", bundle: .module))
        case .failure(let reason): refuse(reason, at: model.portPlacements[second.port.id]?.center)
        }
    }

    private func refuse(_ reason: GraphConnectionRejection, at point: CGPoint?) {
        refusal = point.map { ($0, reason) }
        AccessibilityNotification.Announcement(reason.label.resolved(in: locale)).post()
        connections.onRejected?(reason)
    }

    // --- [EDITING]

    private func edit(_ name: LocalizedStringResource, _ change: (inout GraphModel<NodeID, PortID, EdgeID, PortKind>) -> Bool) {
        var next = model
        document.commit(change(&next) ? next : model, as: name)
    }

    private func delete() {
        switch (model.selection.isEmpty && model.selectedEdges.isEmpty, model.focusedPortID) {
        case (true, let port?): edit(.init("Detach Connections", bundle: .module)) { $0.detachAll(for: port) > 0 }
        case (_, _): edit(.init("Delete", bundle: .module)) { $0.remove(nodes: $0.selection, edges: $0.selectedEdges) }
        }
    }

    private func clear() {
        focus(port: nil)
        (wiring, refusal) = (.idle, nil)
    }

    private func focus(port: PortID?) {
        model.setSelection([])
        model.setSelectedEdges([])
        model.setFocus(node: nil, port: port)
    }

    // --- [KEYBOARD]

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        let held = press.heldModifiers
        let owns = isEnabled && focus == .canvas && !NSTextInputContext.isComposing
        let direction = held.contains(.shift) ? -1 : 1
        let normal = held.isSubset(of: .shift) && !model.selection.isEmpty ? press.key.edge(in: .leftToRight)?.outwardNormal : nil
        let step = canvasStyle.grid.worldStep(in: projection.viewport ?? viewport) * (held.contains(.shift) ? canvasStyle.shiftNudgeMultiplier : 1)
        let handled: Bool =
            switch (press.key, normal) {
            case _ where press.phase == .up: ownDocument.endNudge(on: press.key)
            case _ where !owns: false
            case (_, let normal?): document.nudge(by: CGVector(dx: normal.dx * step, dy: normal.dy * step), holding: press.key, phase: press.phase)
            case _ where press.phase != .down: false
            case (.escape, _): held.isEmpty && cancel()
            case (.tab, _) where held.isSubset(of: .shift): focusNode(toward: direction)
            case (.tab, _) where held.isSubset(of: [.shift, .option]): focusPort(toward: direction)
            case (.return, _), (.space, _): held.isEmpty && activateFocused()
            default: false
            }
        return handled ? .handled : .ignored
    }

    @discardableResult private func cancel() -> Bool {
        let isActive = moving.holding != nil || wiring.holding != nil || refusal != nil
        (moving, wiring, refusal) = (moving.cancelled, wiring.holding?.pointer == nil ? .idle : wiring.cancelled, nil)
        return isActive
    }

    private func focusNode(toward direction: Int) -> Bool {
        let next = model.nextFocusableNode(from: model.focusedNodeID, direction: direction, wrapping: false)
        switch next {
        case let id?:
            model.select(id)
            document.reveal(id)
        case nil: model.setFocus(node: nil)
        }
        return next != nil
    }

    private func focusPort(toward direction: Int) -> Bool {
        let next = model.nextFocusablePort(from: model.focusedPortID, direction: direction, wrapping: false).flatMap(endpoint(of:))
        focus(port: next?.port.id)
        switch next {
        case let next?:
            let socket = model.portPlacements[next.port.id].map { CGRect(origin: $0.center, size: .zero) }
            document.reveal([model.node(for: next.owner)?.frame, socket].compactMap(\.self))
            announce(next)
            return true
        case nil: return false
        }
    }

    private func activateFocused() -> Bool {
        let port = model.focusedPortID.flatMap(endpoint(of:))
        switch (port, model.focusedNodeID) {
        case (let port?, _): activate(port)
        case (nil, let node?): model.select(node)
        case (nil, nil): return false
        }
        return true
    }
}

@MemberwiseInit(.public) public struct GraphConnections<PortID: Hashable & Sendable, PortKind: Hashable & Sendable, EdgeID: Hashable & Sendable>: Sendable {
    public var policy: GraphConnectionPolicy<PortKind> = .init()
    public var draftStyle: GraphEdgeStyle = .bezier()
    public var style: @MainActor (_ source: PortID, _ target: PortID) -> GraphEdgeStyle = { _, _ in .obstacleAware() }
    public var makeEdgeID: @MainActor (_ source: PortID, _ target: PortID) -> EdgeID
    public var onRejected: (@MainActor (GraphConnectionRejection) -> Void)? = nil
}

@MainActor private final class GraphAlignmentFeedback {
    let filter = NSAlignmentFeedbackFilter()
    var displayed: CGPoint?

    func settles(on aligned: CanvasAlignmentSnapResult, from free: CGPoint, startingAt origin: CGPoint, in viewport: CanvasViewport) -> Bool {
        let transform = viewport.worldToViewport
        let previous = (displayed ?? origin).applying(transform)
        let felt =
            aligned.guides.isEmpty
            ? nil : filter.alignmentFeedbackTokenForMovement(in: nil, previousPoint: previous, alignedPoint: aligned.origin.applying(transform), defaultPoint: free.applying(transform))
        switch felt {
        case let token?:
            filter.performFeedback([token], performanceTime: .drawCompleted)
            return true
        case nil: return false
        }
    }
}
