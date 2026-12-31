internal import CoreGraphics
internal import Foundation
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class GraphDocument<NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable> {
    private var inputs: (model: Binding<GraphModel<NodeID, PortID, EdgeID, PortKind>>, viewport: Binding<CanvasViewport>, limits: CanvasLimits)?
    private var nudged: (key: KeyEquivalent, model: GraphModel<NodeID, PortID, EdgeID, PortKind>)?
    private weak var undoManager: UndoManager?

    func attached(to model: Binding<GraphModel<NodeID, PortID, EdgeID, PortKind>>, _ viewport: Binding<CanvasViewport>, limits: CanvasLimits, undoManager next: UndoManager?) -> Self {
        inputs = (model, viewport, limits)
        switch undoManager {
        case let previous? where previous !== next: previous.removeAllActions(withTarget: self)
        case .some, nil: ()
        }
        undoManager = next
        return self
    }

    func detach() {
        undoManager?.removeAllActions(withTarget: self)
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
        let previous = replace(with: next)
        switch previous {
        case let previous?:
            undoManager?.registerUndo(withTarget: self) { document in
                let undone = document.inputs?.model.wrappedValue
                document.reveal(document.commit(previous, as: name) ? previous.nodes.filter { undone?.node(for: $0.id) != $0 }.map(\.frame) : [])
            }
            undoManager?.setActionName(name)
        case nil: ()
        }
        return previous != nil
    }

    private func replace(with next: GraphModel<NodeID, PortID, EdgeID, PortKind>) -> GraphModel<NodeID, PortID, EdgeID, PortKind>? {
        let previous = inputs?.model.wrappedValue
        inputs?.model.commit(next)
        return inputs?.model.wrappedValue == previous ? nil : previous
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

    func endNudge() { nudged = nil }
}

@MainActor final class GraphArrangement<NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable> {
    private var routed: (revision: GraphRevision, style: GraphStyle.Edge, requests: GraphRouteRequests<EdgeID>, bounds: CGRect?)?
    private var mapped: (revision: GraphRevision, highlighted: Set<NodeID>, nodes: [(frame: CGRect, highlighted: Bool)])?

    func routes(of model: GraphModel<NodeID, PortID, EdgeID, PortKind>, edgeStyle: GraphStyle.Edge) -> (requests: GraphRouteRequests<EdgeID>, bounds: CGRect?) {
        let held = routed.flatMap { $0.revision === model.revision && $0.style == edgeStyle ? $0 : nil }
        let current = held ?? (model.revision, edgeStyle, model.routeRequests(edgeStyle: edgeStyle), model.contentBounds)
        routed = current
        return (current.requests, current.bounds)
    }

    func map(of model: GraphModel<NodeID, PortID, EdgeID, PortKind>) -> [(frame: CGRect, highlighted: Bool)] {
        let highlighted = model.pinnedNodes.union(model.selection)
        let nodes =
            mapped.flatMap { $0.revision === model.revision && $0.highlighted == highlighted ? $0.nodes : nil } ?? model.focusableNodes.compactMap { id in
                model.node(for: id).map { (frame: $0.frame, highlighted: highlighted.contains(id)) }
            } + model.groups.filter(\.isCollapsed).compactMap { group in model.groupBounds(for: group).map { (frame: $0, highlighted: !group.memberNodeIDs.isDisjoint(with: highlighted)) } }
        mapped = (model.revision, highlighted, nodes)
        return nodes
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CanvasViewport {
    func revealing(_ rect: CGRect, within region: CGRect?) -> Self {
        rect.isNull || bounds.contains(rect.applying(worldToViewport)) ? self : centering(on: CGPoint(x: rect.midX, y: rect.midY)).constrained(to: region)
    }
}
