internal import Accessibility
internal import AppKit
internal import Color
public import CoreGraphics
internal import Desktop
public import Foundation
public import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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
        let nodeColor = palette[.border].swiftUIColor
        let selectedColor = palette[.accent].swiftUIColor
        let viewportStroke = palette[.primary].swiftUIColor
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        let overview = CanvasViewport().resized(to: size, backingScale: 1)
        let projection = bounds.flatMap { overview.fitted(to: $0, policy: CanvasFit(margin: graphStyle.node.overviewMargin, maximumScale: .infinity)) }
        return SwiftUI.Canvas { graphics, _ in
            projection.map { fitted in
                nodes.forEach { node in graphics.fill(Path(node.frame.applying(fitted.worldToViewport)), with: .color(node.highlighted ? selectedColor : nodeColor)) }
                let visible = viewport.visibleWorldBounds()
                (!visible.isNull ? visible : nil).map { graphics.stroke(Path($0.applying(fitted.worldToViewport)), with: .color(viewportStroke), lineWidth: 1) }
            }
        }.frame(width: size.width, height: size.height).background(palette[.panel].swiftUIColor, in: shape).hairlineBorder(palette[.border].swiftUIColor, in: shape).contentShape(Rectangle()).gesture(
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
        let origins: [NodeID: CGPoint]
        let guides: [CanvasAlignmentGuide]
    }

    private struct ConnectingDraft {
        let sourcePortID: PortID
        let pointerWorld: CGPoint
        let snappedPortID: PortID?
    }

    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.canvasStyle) private var canvasStyle
    @Environment(\.undoManager) private var undoManager
    @Namespace private var rotor
    @Binding private var model: GraphModel<NodeID, PortID, EdgeID, PortKind>
    @Binding private var viewport: CanvasViewport
    @State private var routeCache = GraphRouteCache<EdgeID>()
    @State private var draggingNode: DraggingNode?
    @State private var connectingDraft: ConnectingDraft?
    @State private var keyboardPendingPortID: PortID?
    @State private var refusal: (point: CGPoint, reason: GraphConnectionRejection)?
    @State private var undoTarget = NSObject()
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

    public var body: some View {
        let previewOrigins = draggingNode?.origins ?? [:]
        let requests = Dictionary(
            uniqueKeysWithValues: model.edges.compactMap { edge in model.routeRequest(for: edge, edgeStyle: graphStyle.edge, previewOrigins: previewOrigins).map { (edge.id, $0) } })
        let contentBounds = model.contentBounds
        let connected = Set(model.edges.flatMap { [$0.sourcePortID, $0.targetPortID] })

        ZStack(alignment: .bottomTrailing) {
            commands(
                connected: connected,
                on: InfiniteCanvas(
                    viewport: $viewport, contentBounds: contentBounds, limits: limits, fit: requestedFit ?? CanvasFit(margin: theme.spacing.lg, followsContent: false),
                    onSelection: { _ in
                        model.setSelection([])
                        model.setSelectedEdges([])
                        keyboardPendingPortID = nil
                        refusal = nil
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
                            RoundedRectangle(cornerRadius: theme.radii.panel, style: .continuous).fill(theme.colors.panel.opacity(group.isCollapsed ? 1 : 0.35)).overlay {
                                RoundedRectangle(cornerRadius: theme.radii.panel, style: .continuous).strokeBorder(theme.colors.border, lineWidth: 1)
                            }.allowsHitTesting(false).overlay(alignment: group.isCollapsed ? .leading : .topLeading) { disclosure(of: group) }.canvasPlacement(.bounds(rect))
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
                                GraphPortPlacement(
                                    center: CGPoint(x: placement.center.x / activeViewport.scale, y: placement.center.y / activeViewport.scale).pixelAligned(scale: 100), edge: placement.edge)
                            }
                            Color.clear.onChange(of: offsets, initial: true) { _, updated in model.applyMeasuredPorts(updated, in: spec.id) }.onChange(
                                of: offsets.keys.contains { model.awaitsMeasurement(of: $0, in: spec.id) }
                            ) { _, isAwaited in (isAwaited ? offsets : nil).map { model.applyMeasuredPorts($0, in: spec.id) } }
                        }.pointerDrag(
                            Drag.Configuration(minimumDistance: graphStyle.node.dragMinimumDistance, cancelsOnEscape: true), coordinateSpace: .canvasViewport,
                            onTransition: { transition in handleNodeDrag(spec: spec, transition: transition, viewport: activeViewport) }
                        ).simultaneousGesture(
                            TapGesture().onEnded {
                                model.select(spec.id, modifiers: EventModifiers(appKitFlags: NSEvent.modifierFlags))
                                canvasFocused = true
                            }
                        ).accessibilityRotorEntry(id: spec.id, in: rotor).canvasPlacement(.bounds(displayFrame))

                        ForEach(isReadable ? spec.ports : []) { descriptor in
                            let geometry = model.portPlacements[descriptor.id]
                            let center = geometry.map { CGPoint(x: $0.center.x + (origin.x - spec.frame.origin.x), y: $0.center.y + (origin.y - spec.frame.origin.y)) }
                            switch center {
                            case let point?:
                                let highlighted = connectingDraft?.snappedPortID == descriptor.id || keyboardPendingPortID == descriptor.id || model.focusedPortID == descriptor.id
                                GraphPortView(
                                    descriptor.port(isConnected: connected.contains(descriptor.id)), isHighlighted: highlighted, coordinateSpace: .canvasViewport,
                                    activation: .action { handlePortActivate(descriptor.id) },
                                    onDrag: { transition in handlePortDrag(from: descriptor.id, transition: transition, viewport: activeViewport) },
                                    onDetach: { edit(.init("Detach Connections", bundle: .module)) { $0.detachAll(for: descriptor.id) > 0 } }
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
                        Rectangle().fill(theme.colors.accent).allowsHitTesting(false).accessibilityHidden(true).canvasPlacement(.bounds(lineRect))
                    }

                    refusal.map { refused in
                        Text(refused.reason.label).font(theme.typography.caption).padding(.horizontal, theme.spacing.xs).padding(.vertical, theme.spacing.xxs).background(
                            theme.colors.panel, in: Capsule()
                        ).overlay { Capsule().strokeBorder(theme.colors.warning, lineWidth: 1) }.padding(.top, theme.spacing.md).allowsHitTesting(false).canvasPlacement(
                            .point(refused.point, anchor: .top))
                    }
                }.environment(\.canvasReservedKeys, model.selection.isEmpty ? [] : [.leftArrow, .rightArrow, .upArrow, .downArrow]).focusable(true, interactions: .edit).focused($canvasFocused)
                    .onKeyPress { handleKeyPress($0) }
            ).task(id: requests) {
                let started = routeCache
                let updated = await started.resolving(requests)
                routeCache = Task.isCancelled ? routeCache.adding(updated, since: started) : updated
            }

            showsOverview
                ? GraphOverview(nodes: model.nodes.map { ($0.frame, $0.isPinned || model.selection.contains($0.id)) }, bounds: contentBounds, viewport: $viewport, limits: limits).padding(
                    theme.spacing.sm) : nil
        }
    }

    private func commands(connected: Set<PortID>, on canvas: some View) -> some View {
        let concealed = model.concealedNodeIDs
        let canDelete = !model.selection.isEmpty || !model.selectedEdges.isEmpty || model.focusedPortID.map(connected.contains) == true
        return canvas.onDeleteCommand(perform: canDelete ? { delete() } : nil).onCommand(#selector(NSResponder.selectAll(_:)), perform: model.nodes.isEmpty ? nil : { selectAll() }).accessibilityRotor(
            Text("Nodes", bundle: .module)
        ) { ForEach(model.nodes.filter { !concealed.contains($0.id) }) { node in AccessibilityRotorEntry(nodeLabel(node), id: node.id, in: rotor) { reveal([node.frame]) } } }.onDisappear {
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
            Label {
                Text(group.title)
            } icon: {
                Image(systemName: symbol)
            }.font(theme.typography.caption2).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityValue(Text(state)).accessibilityHint(Text(action)).padding(theme.spacing.xs)
    }

    private func placedEdge(_ request: GraphRouteRequest, outcome: Result<GraphEdgeRoute, GraphRouteFailure>, viewport: CanvasViewport, isSelected: Bool, action: (() -> Void)? = nil) -> some View {
        let bounds = (try? outcome.get().boundingBox) ?? request.extent
        let edgeStyle = graphStyle.edge
        let padding = max(edgeStyle.minimumHitWidth, edgeStyle.lineWidth * edgeStyle.hitWidthMultiplier) / viewport.scale
        let envelope = bounds.insetBy(dx: -padding, dy: -padding)
        let local = CGAffineTransform(translationX: -envelope.minX, y: -envelope.minY).concatenating(CGAffineTransform(scaleX: viewport.scale, y: viewport.scale))
        return GraphEdge(
            outcome: outcome.map { $0.applying(local) }, fallbackStart: request.start.applying(local), fallbackEnd: request.end.applying(local), isSelected: isSelected, isViewportScaled: true,
            action: action
        ).canvasPlacement(.bounds(envelope))
    }

    // --- [INPUT]

    private func handleNodeDrag(spec: GraphNodeSpec<NodeID, PortID, PortKind>, transition: Drag.Transition, viewport: CanvasViewport) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?):
            let started = draggingNode.flatMap { $0.id == spec.id ? $0 : nil }
            let anchor = spec.frame.origin.applying(viewport.worldToViewport)
            let grip = started?.grip ?? CGSize(width: sample.startLocation.x - anchor.x, height: sample.startLocation.y - anchor.y)
            let selected = model.selection.contains(spec.id) ? model.selection : [spec.id]
            let members = started.map { Set($0.origins.keys) } ?? selected
            let rawOrigin = CGPoint(x: sample.location.x - grip.width, y: sample.location.y - grip.height).applying(viewport.viewportToWorld)
            let snapped = model.alignmentSnap(moving: spec.id, with: members, proposedOrigin: rawOrigin, in: viewport, tolerance: graphStyle.node.alignmentTolerance)
            let offset = CGVector(dx: snapped.origin.x - spec.frame.minX, dy: snapped.origin.y - spec.frame.minY)
            draggingNode = DraggingNode(id: spec.id, grip: grip, origins: model.origins(of: members, movedBy: offset), guides: snapped.guides)
        case (.ended, _):
            switch draggingNode.take() {
            case let finished?:
                edit(.init("Move Nodes", bundle: .module)) { edited in
                    edited.setSelection(edited.selection.contains(finished.id) ? edited.selection : [finished.id])
                    return edited.moveNodes(to: finished.origins)
                }
            case nil: ()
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
            refusal = (snapped == nil ? model.rejection(near: sample.location, from: portID, in: viewport, policy: policy, radius: graphStyle.port.snapViewportRadii.lowerBound) : nil).map {
                (worldPointer, $0)
            }
        case (.ended, _):
            let draft = connectingDraft.take()
            switch draft?.snappedPortID {
            case let targetPortID?: connect(portID, to: targetPortID)
            case nil: refusal.map { refuse($0.reason, at: $0.point) }
            }
        case (.cancelled, _), (.pending, _):
            connectingDraft = nil
            refusal = nil
        default: ()
        }
    }

    private func handlePortActivate(_ portID: PortID) {
        focus(port: portID)
        refusal = nil
        switch keyboardPendingPortID {
        case nil: keyboardPendingPortID = portID
        case portID?: keyboardPendingPortID = nil
        case let first?:
            keyboardPendingPortID = nil
            connect(first, to: portID)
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
        model.setFocus(node: port.flatMap { model.ownerNodeID(for: $0) }, port: port)
    }

    private func reveal(_ frames: [CGRect]) { viewport = viewport.revealing(frames.reduce(.null) { $0.union($1) }, within: limits.region(around: model.contentBounds)) }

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
        switch (next.moveNodes(to: next.origins(of: next.selection, movedBy: offset), recordUndo: !isRepeated), isRepeated) {
        case (true, true): model = next
        case (true, false): commit(next, as: .init("Move Nodes", bundle: .module))
        case (false, _): return false
        }
        return true
    }

    private func selectAll() { model.setSelection(Set(model.nodes.map(\.id))) }

    // --- [KEYBOARD]

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        switch (press.key, press.modifiers) {
        case (.escape, _):
            let hadActive = draggingNode != nil || connectingDraft != nil || keyboardPendingPortID != nil || refusal != nil
            draggingNode = nil
            connectingDraft = nil
            keyboardPendingPortID = nil
            refusal = nil
            return hadActive ? .handled : .ignored
        case (.tab, let modifiers) where modifiers.contains(.option):
            let nextPort = model.nextFocusablePort(from: model.focusedPortID, direction: modifiers.contains(.shift) ? -1 : 1, wrapping: false)
            focus(port: nextPort)
            nextPort.flatMap { model.ownerNodeID(for: $0) }.flatMap { model.node(for: $0) }.map { reveal([$0.frame]) }
            return nextPort != nil ? .handled : .ignored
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
            switch (model.focusedPortID, model.focusedNodeID) {
            case (let portID?, _): handlePortActivate(portID)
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
