internal import Algorithms
public import CoreGraphics
internal import Desktop
public import Foundation
public import Interface
internal import MemberwiseInit
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphConnectionRejection: Error, Equatable, Hashable, Sendable {
    case missingEndpoint
    case incompatibleDirection
    case incompatibleKind
    case selfLinkDisallowed
    case cycleDisallowed
    case duplicateEdge
    case sourceCardinalityExceeded
    case targetCardinalityExceeded
    case duplicateEdgeID

    public var label: LocalizedStringResource {
        switch self {
        case .missingEndpoint: .init("A port no longer exists", bundle: .module)
        case .incompatibleDirection: .init("Both ports have one direction", bundle: .module)
        case .incompatibleKind: .init("Ports are of different kinds", bundle: .module)
        case .selfLinkDisallowed: .init("Both ports belong to one node", bundle: .module)
        case .cycleDisallowed: .init("Connection would close a loop", bundle: .module)
        case .duplicateEdge, .duplicateEdgeID: .init("Connection already exists", bundle: .module)
        case .sourceCardinalityExceeded, .targetCardinalityExceeded: .init("Port takes no more connections", bundle: .module)
        }
    }
}

@MemberwiseInit(.public) public struct GraphConnectionPolicy<PortKind: Hashable & Sendable>: Sendable {
    public var allowsSelfLinks: Bool = false
    public var allowsCycles: Bool = false
    public var allowsParallelEdges: Bool = false
    public var areKindsCompatible: @Sendable (PortKind, PortKind) -> Bool = { lhs, rhs in lhs == rhs }

    public static var standard: Self { Self() }
}

public struct GraphNodeSpec<NodeID: Hashable & Sendable, PortID: Hashable & Sendable, PortKind: Hashable & Sendable>: Equatable, Identifiable, Sendable {
    public let id: NodeID
    public var frame: CGRect
    public var ports: [GraphPortDescriptor<PortID, PortKind>]
    public var groupID: UUID?
    public var isPinned: Bool
    public var isObstacle: Bool

    public init(id: NodeID, frame: CGRect, ports: [GraphPortDescriptor<PortID, PortKind>] = [], groupID: UUID? = nil, isPinned: Bool = false, isObstacle: Bool = true) {
        self.id = id
        self.frame = frame.standardized
        self.ports = ports
        self.groupID = groupID
        self.isPinned = isPinned
        self.isObstacle = isObstacle
    }
}

public struct GraphEdgeSpec<EdgeID: Hashable & Sendable, NodeID: Hashable & Sendable, PortID: Hashable & Sendable>: Equatable, Identifiable, Sendable {
    public let id: EdgeID
    public let sourceNodeID: NodeID
    public let sourcePortID: PortID
    public let targetNodeID: NodeID
    public let targetPortID: PortID
    public var relays: [CGPoint]
    public var style: GraphEdgeStyle

    public init(id: EdgeID, sourceNodeID: NodeID, sourcePortID: PortID, targetNodeID: NodeID, targetPortID: PortID, relays: [CGPoint] = [], style: GraphEdgeStyle = .obstacleAware()) {
        self.id = id
        self.sourceNodeID = sourceNodeID
        self.sourcePortID = sourcePortID
        self.targetNodeID = targetNodeID
        self.targetPortID = targetPortID
        self.relays = relays.filter(\.isFinite)
        self.style = style
    }
}

public struct GraphGroup<NodeID: Hashable & Sendable>: Equatable, Identifiable, Sendable {
    public let id: UUID
    public var title: LocalizedStringResource
    public var memberNodeIDs: Set<NodeID>
    public var padding: CGFloat
    public var isCollapsed: Bool
    public var collapsedSize: CGSize

    public init(
        title: LocalizedStringResource, id: UUID = UUID(), memberNodeIDs: Set<NodeID> = [], padding: CGFloat = 20, isCollapsed: Bool = false, collapsedSize: CGSize = CGSize(width: 180, height: 44)
    ) {
        self.id = id
        self.title = title
        self.memberNodeIDs = memberNodeIDs
        self.padding = padding.isFinite && padding >= 0 ? padding : 20
        self.isCollapsed = isCollapsed
        self.collapsedSize = collapsedSize.isPositiveFinite ? collapsedSize : CGSize(width: 180, height: 44)
    }
}

public struct GraphModel<NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable>: Equatable, Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let nodes: [GraphNodeSpec<NodeID, PortID, PortKind>]
        public let edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>]
        public let groups: [GraphGroup<NodeID>]
        public let selection: Set<NodeID>
        public let selectedEdges: Set<EdgeID>
        public let pinnedNodes: Set<NodeID>
        public let focusedNodeID: NodeID?
        public let focusedPortID: PortID?

        fileprivate func replacing(nodes: [GraphNodeSpec<NodeID, PortID, PortKind>], edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>]? = nil) -> Self {
            Self(
                nodes: nodes, edges: edges ?? self.edges, groups: groups, selection: selection, selectedEdges: selectedEdges, pinnedNodes: Set(nodes.lazy.filter(\.isPinned).map(\.id)),
                focusedNodeID: focusedNodeID, focusedPortID: focusedPortID)
        }
    }

    private var nodeStorage: OrderedDictionary<NodeID, GraphNodeSpec<NodeID, PortID, PortKind>>
    private var edgeStorage: OrderedDictionary<EdgeID, GraphEdgeSpec<EdgeID, NodeID, PortID>>
    private var groupStorage: OrderedDictionary<UUID, GraphGroup<NodeID>>
    private var portOwners: [PortID: (nodeID: NodeID, descriptor: GraphPortDescriptor<PortID, PortKind>)]
    public private(set) var nodeIndex: SpatialIndex<NodeID>
    public private(set) var portIndex: SpatialIndex<PortID>
    public private(set) var portPlacements: [PortID: GraphPortGeometry]
    private var portMeasurements: [PortID: GraphPortPlacement] = [:]
    public private(set) var selection: Set<NodeID>
    public private(set) var selectedEdges: Set<EdgeID>
    public private(set) var pinnedNodes: Set<NodeID>
    public private(set) var focusedNodeID: NodeID?
    public private(set) var focusedPortID: PortID?
    public let layoutDirection: LayoutDirection
    private let undoLimit: Int
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []

    public init(
        nodes: [GraphNodeSpec<NodeID, PortID, PortKind>] = [], edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>] = [], groups: [GraphGroup<NodeID>] = [], selection: Set<NodeID> = [],
        selectedEdges: Set<EdgeID> = [], pinnedNodes: Set<NodeID> = [], focusedNodeID: NodeID? = nil, focusedPortID: PortID? = nil, layoutDirection: LayoutDirection = .leftToRight, undoLimit: Int = 64
    ) {
        let uniqueNodes = OrderedDictionary(nodes.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let uniqueGroups = OrderedDictionary(groups.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let owners = Self.buildPortOwners(from: uniqueNodes)
        let authoredGroups = Dictionary(uniqueGroups.values.flatMap { group in group.memberNodeIDs.map { ($0, group.id) } }, uniquingKeysWith: { first, _ in first })
        let nodesByID = uniqueNodes.mapValues { node in
            var resolved = node
            resolved.ports = node.ports.uniqued(on: \.id).filter { owners[$0.id]?.nodeID == node.id }
            resolved.groupID = node.groupID.flatMap { uniqueGroups[$0]?.id } ?? authoredGroups[node.id]
            resolved.isPinned = node.isPinned || pinnedNodes.contains(node.id)
            return resolved
        }
        let membership = Dictionary(grouping: nodesByID.values, by: \.groupID)
        self.nodeStorage = nodesByID
        self.edgeStorage = OrderedDictionary(
            edges.lazy.filter { edge in owners[edge.sourcePortID]?.nodeID == edge.sourceNodeID && owners[edge.targetPortID]?.nodeID == edge.targetNodeID }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        self.groupStorage = uniqueGroups.mapValues { group in
            var resolved = group
            resolved.memberNodeIDs = Set((membership[group.id] ?? []).lazy.map(\.id))
            return resolved
        }
        self.layoutDirection = layoutDirection
        self.undoLimit = max(1, undoLimit)
        self.pinnedNodes = Set(nodesByID.values.lazy.filter(\.isPinned).map(\.id))
        self.selection = selection.intersection(nodesByID.keys)
        self.selectedEdges = selectedEdges.intersection(edgeStorage.keys)
        self.focusedNodeID = focusedNodeID.flatMap { id in nodesByID[id] != nil ? id : nil }
        self.portOwners = owners
        self.focusedPortID = focusedPortID.flatMap { id in owners[id] != nil ? id : nil }
        self.nodeIndex = SpatialIndex(nodesByID.values.map { ($0.id, $0.frame) })
        self.portPlacements = [:]
        self.portIndex = SpatialIndex()
        placePorts()
    }

    public var nodes: [GraphNodeSpec<NodeID, PortID, PortKind>] { Array(nodeStorage.values) }
    public var edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>] { Array(edgeStorage.values) }
    public var groups: [GraphGroup<NodeID>] { Array(groupStorage.values) }
    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var contentBounds: CGRect? {
        let bounds = groups.compactMap { groupBounds(for: $0) }.reduce(nodeIndex.contentBounds ?? .null) { bounds, group in bounds.union(group) }
        return bounds.isNull ? nil : bounds
    }

    private static func buildPortOwners(from nodes: OrderedDictionary<NodeID, GraphNodeSpec<NodeID, PortID, PortKind>>) -> [PortID: (nodeID: NodeID, descriptor: GraphPortDescriptor<PortID, PortKind>)]
    { Dictionary(nodes.values.flatMap { spec in spec.ports.map { port in (port.id, (spec.id, port)) } }, uniquingKeysWith: { first, _ in first }) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.layoutDirection == rhs.layoutDirection && lhs.undoLimit == rhs.undoLimit && lhs.currentSnapshot() == rhs.currentSnapshot() && lhs.portMeasurements == rhs.portMeasurements
            && lhs.undoStack == rhs.undoStack && lhs.redoStack == rhs.redoStack
    }

    // --- [LOOKUPS]

    public func node(for id: NodeID) -> GraphNodeSpec<NodeID, PortID, PortKind>? { nodeStorage[id] }
    public func edge(for id: EdgeID) -> GraphEdgeSpec<EdgeID, NodeID, PortID>? { edgeStorage[id] }
    public func ownerNodeID(for portID: PortID) -> NodeID? { portOwners[portID]?.nodeID }
    public func portDescriptor(for portID: PortID) -> GraphPortDescriptor<PortID, PortKind>? { portOwners[portID]?.descriptor }

    public func edgeCount(for portID: PortID) -> Int { edgeStorage.values.count { $0.sourcePortID == portID || $0.targetPortID == portID } }

    public func incidentEdgeIDs(for nodeID: NodeID) -> [EdgeID] { edgeStorage.values.filter { $0.sourceNodeID == nodeID || $0.targetNodeID == nodeID }.map(\.id) }

    public func groupBounds(for group: GraphGroup<NodeID>) -> CGRect? {
        let rects = group.memberNodeIDs.compactMap { nodeStorage[$0]?.frame }
        return rects.first.map { first in rects.dropFirst().reduce(first) { bounds, rect in bounds.union(rect) }.insetBy(dx: -group.padding, dy: -group.padding) }.map { open in
            group.isCollapsed ? CGRect(origin: open.origin, size: group.collapsedSize) : open
        }
    }

    public var concealedNodeIDs: Set<NodeID> { groupStorage.values.reduce(into: []) { concealed, group in concealed.formUnion(group.isCollapsed ? group.memberNodeIDs : []) } }

    private func collapsedGroup(of nodeID: NodeID) -> GraphGroup<NodeID>? { nodeStorage[nodeID]?.groupID.flatMap { groupStorage[$0] }.flatMap { $0.isCollapsed ? $0 : nil } }

    private func isConcealed(_ portID: PortID) -> Bool { portOwners[portID].flatMap { collapsedGroup(of: $0.nodeID) } != nil }

    public func visibleNodeIDs(in viewport: CanvasViewport, margin: CGFloat = 96) -> [NodeID] {
        let retained = pinnedNodes.union(selection).union(focusedNodeID.map { [$0] } ?? []).filter { nodeIndex.bounds(for: $0) != nil }
        return retained.union(viewport.queryVisible(in: nodeIndex, viewportMargin: margin)).subtracting(concealedNodeIDs).compactMap { nodeStorage.index(forKey: $0) }.sorted().map {
            nodeStorage.keys[$0]
        }
    }

    func visibleEdgeIDs(in viewport: CanvasViewport, requests: [EdgeID: GraphRouteRequest], routeCache: GraphRouteCache<EdgeID>, margin: CGFloat = 96) -> [EdgeID] {
        let worldRect = viewport.visibleWorldBounds(margin: margin)
        return worldRect.isNull
            ? []
            : edgeStorage.values.compactMap { edge in
                let isSelected = selectedEdges.contains(edge.id)
                let box: CGRect? = requests[edge.id].map { request in
                    routeCache.cachedOutcome(for: edge.id, request: request).flatMap { try? $0.get().boundingBox } ?? request.extent.insetBy(dx: -margin, dy: -margin)
                }
                return isSelected || (box?.intersects(worldRect) == true) ? edge.id : nil
            }
    }

    // --- [CONNECTIONS]

    public func validateConnection(
        from firstPortID: PortID, to secondPortID: PortID, policy: GraphConnectionPolicy<PortKind> = .standard
    ) -> Result<(sourceNode: NodeID, sourcePort: PortID, targetNode: NodeID, targetPort: PortID), GraphConnectionRejection> {
        let adjacency = policy.allowsCycles ? [:] : Dictionary(grouping: edgeStorage.values, by: \.sourceNodeID)
        return connection(
            from: firstPortID, to: secondPortID, policy: policy, incident: { id in edgeStorage.values.filter { $0.sourcePortID == id || $0.targetPortID == id } },
            wouldCycle: { source, target in Self.reachable(from: target) { (adjacency[$0] ?? []).map(\.targetNodeID) }.contains(source) })
    }

    private func connection(
        from firstPortID: PortID, to secondPortID: PortID, policy: GraphConnectionPolicy<PortKind>, incident: (PortID) -> [GraphEdgeSpec<EdgeID, NodeID, PortID>], wouldCycle: (NodeID, NodeID) -> Bool
    ) -> Result<(sourceNode: NodeID, sourcePort: PortID, targetNode: NodeID, targetPort: PortID), GraphConnectionRejection> {
        switch (portOwners[firstPortID], portOwners[secondPortID]) {
        case (let first?, let second?):
            switch first.descriptor.direction.oriented(with: second.descriptor.direction) {
            case nil: return .failure(.incompatibleDirection)
            case let forward?:
                let source = forward ? first : second
                let target = forward ? second : first
                let sourcePortID = forward ? firstPortID : secondPortID
                let targetPortID = forward ? secondPortID : firstPortID
                let existing = incident(sourcePortID)
                return switch policy {
                case _ where !policy.areKindsCompatible(source.descriptor.kind, target.descriptor.kind): .failure(.incompatibleKind)
                case _ where !policy.allowsSelfLinks && source.nodeID == target.nodeID: .failure(.selfLinkDisallowed)
                case _ where !policy.allowsParallelEdges && existing.contains(where: { $0.sourcePortID == sourcePortID && $0.targetPortID == targetPortID }): .failure(.duplicateEdge)
                case _ where !source.descriptor.cardinality.permits(existingCount: existing.count): .failure(.sourceCardinalityExceeded)
                case _ where !target.descriptor.cardinality.permits(existingCount: incident(targetPortID).count): .failure(.targetCardinalityExceeded)
                case _ where !policy.allowsCycles && wouldCycle(source.nodeID, target.nodeID): .failure(.cycleDisallowed)
                default: .success((source.nodeID, sourcePortID, target.nodeID, targetPortID))
                }
            }
        default: return .failure(.missingEndpoint)
        }
    }

    private static func reachable(from origin: NodeID, next: @escaping (NodeID) -> [NodeID]) -> some Sequence<NodeID> {
        sequence(state: (stack: [origin], visited: Set<NodeID>())) { state in
            state.stack.popLast().map { node in
                state.stack.append(contentsOf: state.visited.insert(node).inserted ? next(node) : [])
                return node
            }
        }
    }

    @discardableResult public mutating func connect(
        id: EdgeID, from firstPortID: PortID, to secondPortID: PortID, style: GraphEdgeStyle = .obstacleAware(), relays: [CGPoint] = [], policy: GraphConnectionPolicy<PortKind> = .standard
    ) -> Result<GraphEdgeSpec<EdgeID, NodeID, PortID>, GraphConnectionRejection> {
        switch edgeStorage[id] == nil ? validateConnection(from: firstPortID, to: secondPortID, policy: policy) : .failure(.duplicateEdgeID) {
        case .failure(let rejection): return .failure(rejection)
        case .success(let endpoints):
            pushUndoSnapshot()
            let edge = GraphEdgeSpec(
                id: id, sourceNodeID: endpoints.sourceNode, sourcePortID: endpoints.sourcePort, targetNodeID: endpoints.targetNode, targetPortID: endpoints.targetPort, relays: relays, style: style)
            edgeStorage[id] = edge
            return .success(edge)
        }
    }

    @discardableResult public mutating func reroute(_ edgeID: EdgeID, style: GraphEdgeStyle? = nil, relays: [CGPoint]? = nil) -> Bool {
        let rerouted = edgeStorage[edgeID].map { edge in
            GraphEdgeSpec(
                id: edge.id, sourceNodeID: edge.sourceNodeID, sourcePortID: edge.sourcePortID, targetNodeID: edge.targetNodeID, targetPortID: edge.targetPortID, relays: relays ?? edge.relays,
                style: style ?? edge.style)
        }
        switch rerouted {
        case let updated? where updated != edgeStorage[edgeID]:
            pushUndoSnapshot()
            edgeStorage[edgeID] = updated
            return true
        default: return false
        }
    }

    @discardableResult public mutating func detach(edgeID: EdgeID) -> Bool { detach(CollectionOfOne(edgeID)) > 0 }

    @discardableResult public mutating func detachAll(for portID: PortID) -> Int { detach(edgeStorage.values.lazy.filter { $0.sourcePortID == portID || $0.targetPortID == portID }.map(\.id)) }

    @discardableResult public mutating func detach(_ edges: some Sequence<EdgeID>) -> Int {
        let matching = Set(edges).intersection(edgeStorage.keys)
        pushUndoSnapshot(recording: !matching.isEmpty)
        matching.forEach { edgeStorage.removeValue(forKey: $0) }
        selectedEdges.subtract(matching)
        return matching.count
    }

    public func snapPort(
        near viewportPoint: CGPoint, from sourcePortID: PortID, in viewport: CanvasViewport, retaining lockedPortID: PortID? = nil, policy: GraphConnectionPolicy<PortKind> = .standard,
        radii: ClosedRange<CGFloat> = GraphStyle.Port.standard.snapViewportRadii
    ) -> (portID: PortID, geometry: GraphPortGeometry)? {
        let worldPoint = viewportPoint.applying(viewport.viewportToWorld)
        let worldRadius = radii.upperBound / max(0.001, viewport.scale)
        let neighbors = portIndex.matches(within: worldRadius, of: worldPoint) { $0.id != sourcePortID && !isConcealed($0.id) }.map(\.entry)
        return ownerNodeID(for: sourcePortID).flatMap { owner in
            let entries = edgeStorage.values
            let incidents = Dictionary(
                grouping: entries.flatMap { edge in edge.sourcePortID == edge.targetPortID ? [(edge.sourcePortID, edge)] : [(edge.sourcePortID, edge), (edge.targetPortID, edge)] }, by: \.0
            ).mapValues { $0.map(\.1) }
            func connected(from source: KeyPath<GraphEdgeSpec<EdgeID, NodeID, PortID>, NodeID>, to target: KeyPath<GraphEdgeSpec<EdgeID, NodeID, PortID>, NodeID>) -> Set<NodeID> {
                switch policy.allowsCycles {
                case true: return []
                case false:
                    let adjacency = Dictionary(grouping: entries) { $0[keyPath: source] }
                    return Set(Self.reachable(from: owner) { (adjacency[$0] ?? []).map { $0[keyPath: target] } })
                }
            }
            let downstream = connected(from: \.sourceNodeID, to: \.targetNodeID)
            let upstream = connected(from: \.targetNodeID, to: \.sourceNodeID)
            let candidates = neighbors.filter { entry in
                switch connection(
                    from: sourcePortID, to: entry.id, policy: policy, incident: { incidents[$0] ?? [] },
                    wouldCycle: { source, target in source == owner ? upstream.contains(target) : downstream.contains(source) })
                {
                case .success: true
                case .failure: false
                }
            }
            let projected: [(id: PortID, geometry: GraphPortGeometry, distance: CGFloat)] = candidates.compactMap { match in
                portPlacements[match.id].map { geometry in
                    let screen = geometry.center.applying(viewport.worldToViewport)
                    return (match.id, geometry, hypot(screen.x - viewportPoint.x, screen.y - viewportPoint.y))
                }
            }
            let retained = lockedPortID.flatMap { id in projected.first { $0.id == id && $0.distance <= radii.upperBound } }
            let captured = projected.filter { $0.distance <= radii.lowerBound }.min { lhs, rhs in (lhs.distance, lhs.id) < (rhs.distance, rhs.id) }
            let chosen = retained.flatMap { active in captured.map { candidate in candidate.distance + 2 < active.distance ? candidate : active } ?? active } ?? captured
            return chosen.map { ($0.id, $0.geometry) }
        }
    }

    public func rejection(
        near viewportPoint: CGPoint, from sourcePortID: PortID, in viewport: CanvasViewport, policy: GraphConnectionPolicy<PortKind> = .standard,
        radius: CGFloat = GraphStyle.Port.standard.snapViewportRadii.lowerBound
    ) -> GraphConnectionRejection? {
        portIndex.nearest(to: viewportPoint.applying(viewport.viewportToWorld), within: radius / viewport.scale) { $0.id != sourcePortID && !isConcealed($0.id) }.flatMap {
            nearest -> GraphConnectionRejection? in
            switch validateConnection(from: sourcePortID, to: nearest.entry.id, policy: policy) {
            case .success: nil
            case .failure(let reason): reason
            }
        }
    }

    // --- [ARRANGEMENT]

    @discardableResult public mutating func moveNodes(to origins: [NodeID: CGPoint], recordUndo: Bool = true) -> Bool {
        let moved = origins.compactMap { id, origin in
            nodeStorage[id].flatMap { spec -> GraphNodeSpec<NodeID, PortID, PortKind>? in
                var placed = spec
                placed.frame.origin = origin
                return origin.isFinite && placed != spec ? placed : nil
            }
        }
        pushUndoSnapshot(recording: recordUndo && !moved.isEmpty)
        moved.forEach { spec in nodeStorage[spec.id] = spec }
        nodeIndex.update(moved.map { ($0.id, $0.frame) })
        place(moved.reduce(into: [:]) { ports, spec in ports.merge(portGeometry(of: spec)) { first, _ in first } })
        return !moved.isEmpty
    }

    public mutating func updateOrAppend(_ nodes: some Sequence<GraphNodeSpec<NodeID, PortID, PortKind>>) {
        let edited = nodes.reduce(into: nodeStorage) { stored, node in stored[node.id] = node }
        pushUndoSnapshot(recording: edited != nodeStorage)
        restore(currentSnapshot().replacing(nodes: Array(edited.values)))
    }

    @discardableResult public mutating func remove(nodes: Set<NodeID>, edges: Set<EdgeID> = []) -> Bool {
        let kept = nodeStorage.filter { !nodes.contains($0.key) }
        let connected = edgeStorage.filter { !edges.contains($0.key) }
        let removes = kept.count < nodeStorage.count || connected.count < edgeStorage.count
        pushUndoSnapshot(recording: removes)
        restore(currentSnapshot().replacing(nodes: Array(kept.values), edges: Array(connected.values)))
        return removes
    }

    public mutating func applyMeasuredPorts(_ placements: [PortID: GraphPortPlacement]) {
        Dictionary(grouping: placements) { portOwners[$0.key]?.nodeID }.forEach { nodeID, measured in
            nodeID.flatMap { nodeStorage[$0] }.map { spec in
                let origin = CGVector(dx: -spec.frame.minX, dy: -spec.frame.minY)
                applyMeasuredPorts(Dictionary(uniqueKeysWithValues: measured.map { ($0.key, $0.value.offset(by: origin)) }), in: spec.id)
            }
        }
    }

    mutating func applyMeasuredPorts(_ offsets: [PortID: GraphPortPlacement], in nodeID: NodeID) {
        nodeStorage[nodeID].map { spec in
            portMeasurements.merge(offsets.filter { portOwners[$0.key]?.nodeID == nodeID && $0.value.center.isFinite }) { _, measured in measured }
            place(portGeometry(of: spec))
        }
    }

    func awaitsMeasurement(of portID: PortID, in nodeID: NodeID) -> Bool { portOwners[portID]?.nodeID == nodeID && portMeasurements[portID] == nil }

    private func portGeometry(of spec: GraphNodeSpec<NodeID, PortID, PortKind>) -> [PortID: GraphPortGeometry] {
        let origin = CGVector(dx: spec.frame.minX, dy: spec.frame.minY)
        let measured = Dictionary(uniqueKeysWithValues: spec.ports.compactMap { port in portMeasurements[port.id].map { (port.id, $0.offset(by: origin)) } })
        return GraphPortLayout.resolve(ports: spec.ports, in: spec.frame, layoutDirection: layoutDirection, overrides: measured)
    }

    private mutating func placePorts() {
        portPlacements = nodeStorage.values.reduce(into: [:]) { placements, spec in placements.merge(portGeometry(of: spec)) { first, _ in first } }
        portIndex = SpatialIndex(points: portPlacements.sorted { lhs, rhs in lhs.key < rhs.key }.map { ($0.key, $0.value.center) })
    }

    private mutating func place(_ ports: [PortID: GraphPortGeometry]) {
        let moved = ports.filter { id, geometry in portPlacements[id] != geometry }
        portPlacements.merge(moved) { _, placed in placed }
        portIndex.update(moved.map { id, geometry in (id: id, bounds: CGRect(origin: geometry.center, size: .zero)) })
    }

    public func origins(of nodes: Set<NodeID>, movedBy offset: CGVector) -> [NodeID: CGPoint] {
        nodes.reduce(into: [:]) { origins, id in origins[id] = nodeStorage[id].map { CGPoint(x: $0.frame.minX + offset.dx, y: $0.frame.minY + offset.dy) } }
    }

    public func alignmentSnap(moving nodeID: NodeID, with members: Set<NodeID> = [], proposedOrigin: CGPoint, in viewport: CanvasViewport, tolerance: CGFloat = 6) -> CanvasAlignmentSnapResult {
        switch nodeStorage[nodeID] {
        case let spec?:
            let snapping = CanvasAlignmentSnapping(index: nodeIndex, viewportTolerance: tolerance)
            return snapping.snap(moving: CGRect(origin: proposedOrigin, size: spec.frame.size), excluding: concealedNodeIDs.union(members).union([nodeID]), in: viewport)
        case nil: return CanvasAlignmentSnapResult(origin: proposedOrigin)
        }
    }

    public mutating func setPinned(_ id: NodeID, _ pinned: Bool) {
        switch nodeStorage[id] {
        case var spec? where pinnedNodes.contains(id) != pinned:
            pushUndoSnapshot()
            spec.isPinned = pinned
            nodeStorage[id] = spec
            pinnedNodes = pinned ? pinnedNodes.union([id]) : pinnedNodes.subtracting([id])
        default: ()
        }
    }

    public mutating func assign(_ nodeIDs: Set<NodeID>, to groupID: UUID) {
        let moving = nodeIDs.compactMap { nodeStorage[$0] }.filter { $0.groupID != groupID }
        switch groupStorage[groupID] {
        case var group? where !moving.isEmpty:
            pushUndoSnapshot()
            group.memberNodeIDs.formUnion(moving.lazy.map(\.id))
            groupStorage[groupID] = group
            moving.forEach { spec in
                spec.groupID.map { _ = groupStorage[$0]?.memberNodeIDs.remove(spec.id) }
                nodeStorage[spec.id]?.groupID = groupID
            }
        default: ()
        }
    }

    @discardableResult public mutating func setCollapsed(_ isCollapsed: Bool, for groupID: UUID) -> Bool {
        switch groupStorage[groupID] {
        case var group? where group.isCollapsed != isCollapsed:
            pushUndoSnapshot()
            group.isCollapsed = isCollapsed
            groupStorage[groupID] = group
            setSelection(selection)
            setFocus(node: focusedNodeID.flatMap { collapsedGroup(of: $0) == nil ? $0 : nil }, port: focusedPortID.flatMap { isConcealed($0) ? nil : $0 })
            return true
        default: return false
        }
    }

    // --- [SELECTION]

    public mutating func select(_ id: NodeID, modifiers: EventModifiers = []) {
        let selected: Set<NodeID> =
            switch (modifiers.contains(.command), modifiers.contains(.shift)) {
            case (true, _): selection.symmetricDifference([id])
            case (false, true): selection.union([id])
            case (false, false): [id]
            }
        setSelection(selected)
        setFocus(node: id)
        selectedEdges = modifiers.isDisjoint(with: [.command, .shift]) ? [] : selectedEdges
    }

    public mutating func setSelection(_ ids: Set<NodeID>) { selection = ids.intersection(nodeStorage.keys).subtracting(concealedNodeIDs) }

    public mutating func setSelectedEdges(_ ids: Set<EdgeID>) { selectedEdges = ids.intersection(edgeStorage.keys) }

    public mutating func setFocus(node: NodeID?, port: PortID? = nil) {
        focusedNodeID = node.flatMap { nodeStorage[$0] != nil ? $0 : nil }
        focusedPortID = port.flatMap { portOwners[$0] != nil ? $0 : nil }
    }

    public func nextFocusableNode(from current: NodeID?, direction: Int = 1, wrapping: Bool = true) -> NodeID? {
        let ordered = nodeStorage.values.filter { collapsedGroup(of: $0.id) == nil }.sorted { lhs, rhs in (lhs.frame.minY, lhs.frame.minX, lhs.id) < (rhs.frame.minY, rhs.frame.minX, rhs.id) }.map(
            \.id)
        return Self.focus(in: ordered, from: current, direction: direction, wrapping: wrapping)
    }

    public func nextFocusablePort(from current: PortID?, direction: Int = 1, wrapping: Bool = true) -> PortID? {
        let ordered = portPlacements.filter { !isConcealed($0.key) }.sorted { lhs, rhs in (lhs.value.center.y, lhs.value.center.x, lhs.key) < (rhs.value.center.y, rhs.value.center.x, rhs.key) }.map(
            \.key)
        return Self.focus(in: ordered, from: current, direction: direction, wrapping: wrapping)
    }

    private static func focus<ID: Equatable>(in ordered: [ID], from current: ID?, direction: Int, wrapping: Bool) -> ID? {
        let step = direction >= 0 ? 1 : -1
        return switch current.flatMap({ ordered.firstIndex(of: $0) }) {
        case let index? where ordered.indices.contains(index + step): ordered[index + step]
        case .some where !wrapping: nil
        case .some, nil: direction >= 0 ? ordered.first : ordered.last
        }
    }

    // --- [ROUTING]

    public func routeRequest(for edge: GraphEdgeSpec<EdgeID, NodeID, PortID>, edgeStyle: GraphStyle.Edge = .standard, previewOrigins: [NodeID: CGPoint] = [:]) -> GraphRouteRequest? {
        let sourceGeometry = resolvedPortGeometry(for: edge.sourcePortID, previewOrigins: previewOrigins)
        let targetGeometry = resolvedPortGeometry(for: edge.targetPortID, previewOrigins: previewOrigins)
        let isInsideCollapsedGroup = collapsedGroup(of: edge.sourceNodeID)?.memberNodeIDs.contains(edge.targetNodeID) == true
        switch (sourceGeometry, targetGeometry) {
        case (let from?, let to?) where !isInsideCollapsedGroup:
            let obstacles: [CGRect] =
                switch edge.style {
                case .obstacleAware(_, let clearance, _):
                    {
                        let reach = GraphRouteRequest.clearance(clearance, default: edgeStyle.obstacleClearance)
                        let support = edgeStyle.routingMargin + reach * 1.5
                        let corridor = GraphRouteRequest.bounds(of: [from.center] + edge.relays + [to.center]).insetBy(dx: -support, dy: -support)
                        let nearby = nodeIndex.entries(intersecting: corridor).map(\.id)
                        let cards = groupStorage.values.filter { $0.isCollapsed && $0.memberNodeIDs.isDisjoint(with: [edge.sourceNodeID, edge.targetNodeID]) }.compactMap { groupBounds(for: $0) }
                        let nodes: [CGRect] = chain(nearby, previewOrigins.keys).uniqued().compactMap { id in
                            nodeStorage[id].flatMap { spec in
                                let bounds = CGRect(origin: previewOrigins[id] ?? spec.frame.origin, size: spec.frame.size)
                                return spec.isObstacle && collapsedGroup(of: id) == nil && id != edge.sourceNodeID && id != edge.targetNodeID && bounds.intersects(corridor) ? bounds : nil
                            }
                        }
                        return cards.filter { $0.intersects(corridor) } + nodes
                    }()
                default: []
                }
            return GraphRouteRequest(
                start: from.center, end: to.center, startEdge: from.edge, endEdge: to.edge, startTangent: from.tangent, endTangent: to.tangent, relays: edge.relays, style: edge.style,
                clearance: edgeStyle.obstacleClearance, obstacles: obstacles, edgeStyle: edgeStyle)
        default: return nil
        }
    }

    private func resolvedPortGeometry(for portID: PortID, previewOrigins: [NodeID: CGPoint]) -> GraphPortGeometry? {
        switch (portPlacements[portID], portOwners[portID]) {
        case (let geometry?, let owner?):
            switch (collapsedGroup(of: owner.nodeID).flatMap { groupBounds(for: $0) }, previewOrigins[owner.nodeID], nodeStorage[owner.nodeID]) {
            case (let card?, _, _): return GraphPortLayout.resolve(ports: [owner.descriptor], in: card, layoutDirection: layoutDirection)[portID]
            case (nil, let previewOrigin?, let spec?):
                let moved = geometry.placement.offset(by: CGVector(dx: previewOrigin.x - spec.frame.minX, dy: previewOrigin.y - spec.frame.minY))
                return GraphPortGeometry(center: moved.center, edge: geometry.edge, tangent: geometry.tangent)
            default: return geometry
            }
        default: return nil
        }
    }

    // --- [HISTORY]

    @discardableResult public mutating func undo() -> Bool {
        switch undoStack.popLast() {
        case let snapshot?:
            redoStack.append(currentSnapshot())
            restore(snapshot)
            return true
        case nil: return false
        }
    }

    @discardableResult public mutating func redo() -> Bool {
        switch redoStack.popLast() {
        case let snapshot?:
            undoStack.append(currentSnapshot())
            restore(snapshot)
            return true
        case nil: return false
        }
    }

    private func currentSnapshot() -> Snapshot {
        Snapshot(nodes: nodes, edges: edges, groups: groups, selection: selection, selectedEdges: selectedEdges, pinnedNodes: pinnedNodes, focusedNodeID: focusedNodeID, focusedPortID: focusedPortID)
    }

    private mutating func pushUndoSnapshot(recording: Bool = true) {
        (recording ? currentSnapshot() : nil).map { snapshot in
            undoStack.append(snapshot)
            undoStack.removeFirst(max(0, undoStack.count - undoLimit))
            redoStack.removeAll(keepingCapacity: true)
        }
    }

    private mutating func restore(_ snapshot: Snapshot) {
        var restored = Self(
            nodes: snapshot.nodes, edges: snapshot.edges, groups: snapshot.groups, selection: snapshot.selection, selectedEdges: snapshot.selectedEdges, pinnedNodes: snapshot.pinnedNodes,
            focusedNodeID: snapshot.focusedNodeID, focusedPortID: snapshot.focusedPortID, layoutDirection: layoutDirection, undoLimit: undoLimit)
        restored.undoStack = undoStack
        restored.redoStack = redoStack
        restored.portMeasurements = portMeasurements
        restored.placePorts()
        self = restored
    }
}
