internal import CoreGraphics
internal import Foundation
internal import Interface
internal import Observation
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class GraphDocument<NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable> {
    private var inputs: (model: Binding<GraphModel<NodeID, PortID, EdgeID, PortKind>>, viewport: Binding<CanvasViewport>, limits: CanvasLimits)?
    private var nudged: (key: KeyEquivalent, model: GraphModel<NodeID, PortID, EdgeID, PortKind>)?
    private weak var undoManager: UndoManager?

    func attached(to model: Binding<GraphModel<NodeID, PortID, EdgeID, PortKind>>, _ viewport: Binding<CanvasViewport>, limits: CanvasLimits, undoManager next: UndoManager?) -> Self {
        inputs = (model, viewport, limits)
        let changed = undoManager !== next
        (changed ? undoManager : nil)?.removeAllActions(withTarget: self)
        nudged = changed ? nil : nudged
        undoManager = next
        return self
    }

    func detach() {
        undoManager?.removeAllActions(withTarget: self)
        endNudge()
        undoManager = nil
        inputs = nil
    }

    // --- [NAVIGATION]

    func reveal(_ frames: [CGRect]) {
        switch inputs {
        case (let model, let viewport, let limits)?:
            let extent = CanvasExtent(content: model.wrappedValue.contentBounds, limits: limits)
            viewport.commit(viewport.wrappedValue.revealing(frames.reduce(.null) { joined, next in joined.union(next) }, within: extent.region))
        case nil: ()
        }
    }

    func reveal(_ id: NodeID) { reveal(inputs?.model.wrappedValue.visibleNode(id).map { [$0.frame] } ?? []) }

    // --- [EDITING]

    @discardableResult func commit(_ next: GraphModel<NodeID, PortID, EdgeID, PortKind>, as name: LocalizedStringResource) -> Bool {
        endNudge()
        switch (replace(with: next), inputs?.model.wrappedValue.selectionAndFocus) {
        case (let previous?, let accepted?):
            undoManager?.registerUndo(withTarget: self) { document in
                let current = document.inputs?.model.wrappedValue
                let selection = current?.selectionAndFocus ?? accepted
                var restored = previous
                restored.selectionAndFocus = selection == accepted ? previous.selectionAndFocus : selection
                let changed = document.commit(restored, as: name)
                document.reveal(changed ? restored.nodes.compactMap { node in current?.node(for: node.id) == node ? nil : node.frame } : [])
            }
            undoManager?.setActionName(name)
            return true
        default: return false
        }
    }

    func nudge(by offset: CGVector, holding key: KeyEquivalent, phase: KeyPress.Phases) -> Bool {
        switch inputs?.model.wrappedValue {
        case var next? where phase == .down || nudged?.key == key && nudged?.model == next:
            next.moveNodes(to: next.origins(of: next.selection, movedBy: offset))
            let isAccepted = phase == .down ? commit(next, as: .init("Move Nodes", bundle: .module)) : replace(with: next) != nil
            nudged = isAccepted ? inputs.map { inputs in (key: key, model: inputs.model.wrappedValue) } : nil
            return isAccepted
        case .some, nil: return false
        }
    }

    @discardableResult func endNudge(on key: KeyEquivalent? = nil) -> Bool {
        let released = nudged.map { key == nil || $0.key == key } == true
        nudged = released ? nil : nudged
        return released
    }

    private func replace(with next: GraphModel<NodeID, PortID, EdgeID, PortKind>) -> GraphModel<NodeID, PortID, EdgeID, PortKind>? {
        let previous = inputs?.model.wrappedValue
        inputs?.model.commit(next)
        return inputs?.model.wrappedValue == previous ? nil : previous
    }
}

@MainActor @Observable final class GraphArrangement<NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable> {
    @ObservationIgnored private var routed: (revision: GraphRevision, layout: GraphRevision, style: GraphStyle.Edge, origins: [NodeID: CGPoint], requests: GraphRouteRequests<EdgeID>, bounds: CGRect?)?
    @ObservationIgnored private var mapped: (layout: GraphRevision, selection: Set<NodeID>, pinned: Set<NodeID>, layers: (plain: [CGRect], highlighted: [CGRect]))?
    private var settled = GraphRouteCache<EdgeID>()
    private var moved: GraphRouteCache<EdgeID>?

    func outcome(for id: EdgeID, request: GraphRouteRequest) -> Result<GraphEdgeRoute, GraphRouteFailure>? { moved?.outcome(for: id, request: request) ?? settled.outcome(for: id, request: request) }

    func update(from previous: GraphRouteRequests<EdgeID>, to current: GraphRouteRequests<EdgeID>) {
        switch current.atRest {
        case previous.atRest: ()
        case let requests:
            settled.add(moved ?? .init(), for: requests)
            settled.prune(keeping: requests.pending.keys)
        }
        moved = current.moved.isEmpty ? nil : moved ?? .init()
        moved?.prune(keeping: current.moved.keys)
    }

    func settle(_ requests: GraphRouteRequests<EdgeID>) async { receive(await settled.resolving(requests, previous: moved)) }

    func follow(_ requests: GraphRouteRequests<EdgeID>) async { receive(requests.moved.isEmpty ? nil : await (moved ?? .init()).resolving(requests, previous: settled)) }

    private func receive(_ found: GraphRouteCache<EdgeID>?) {
        switch (routed?.requests, found) {
        case (let current?, let found?) where found.count > 0:
            settled.add(found, for: current.atRest)
            moved?.add(found, for: current)
        default: ()
        }
    }

    func routes(of model: GraphModel<NodeID, PortID, EdgeID, PortKind>, edgeStyle: GraphStyle.Edge, moving origins: [NodeID: CGPoint] = [:]) -> (requests: GraphRouteRequests<EdgeID>, bounds: CGRect?)
    {
        let held = routed.flatMap { $0.style == edgeStyle ? $0 : nil }
        switch held {
        case let held? where held.revision === model.revision && held.origins == origins: return (held.requests, held.bounds)
        default:
            let settled = model.routeRequests(edgeStyle: edgeStyle, since: held.map { ($0.revision, $0.requests) })
            let requests = origins.isEmpty ? settled : model.routeRequests(settled, moving: origins, edgeStyle: edgeStyle)
            let bounds = routed?.layout === model.layout ? routed?.bounds : model.contentBounds
            routed = (model.revision, model.layout, edgeStyle, origins, requests, bounds)
            return (requests, bounds)
        }
    }

    func map(of model: GraphModel<NodeID, PortID, EdgeID, PortKind>) -> (plain: [CGRect], highlighted: [CGRect]) {
        switch mapped {
        case let held? where held.layout === model.layout && held.selection == model.selection && held.pinned == model.pinnedNodes: return held.layers
        case .some, nil:
            let highlighted = model.pinnedNodes.union(model.selection)
            let nodes =
                model.focusableNodes.compactMap { id in model.node(for: id).map { (frame: $0.frame, highlighted: highlighted.contains(id)) } }
                + model.groups.filter(\.isCollapsed).compactMap { group in model.groupBounds(for: group).map { (frame: $0, highlighted: !group.memberNodeIDs.isDisjoint(with: highlighted)) } }
            let layers = GraphOverview.layers(of: nodes)
            mapped = (model.layout, model.selection, model.pinnedNodes, layers)
            return layers
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CanvasViewport {
    func revealing(_ rect: CGRect, within region: CGRect?) -> Self {
        rect.isNull || bounds.contains(rect.applying(worldToViewport)) ? self : centering(on: CGPoint(x: rect.midX, y: rect.midY)).constrained(to: region)
    }
}
