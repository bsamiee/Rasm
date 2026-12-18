internal import Color
public import CoreGraphics
internal import Desktop
public import Foundation
public import Interface
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphNodeState: Equatable, Hashable, CaseIterable, Sendable {
    case normal
    case current
    case selected
    case inSelection

    var label: LocalizedStringResource? {
        switch self {
        case .normal: nil
        case .current: .init("Current", bundle: .module)
        case .selected: .init("Selected", bundle: .module)
        case .inSelection: .init("In Selection", bundle: .module)
        }
    }

    var isSelectedState: Bool { self == .selected || self == .inSelection }
}

public enum GraphConnectionRejection: Error, Equatable, Hashable, Sendable {
    case missingEndpoint
    case incompatibleDirection
    case incompatibleKind
    case selfLinkDisallowed
    case cycleDisallowed
    case duplicateEdge
    case sourceCardinalityExceeded
    case targetCardinalityExceeded
}

public enum GraphConnectionResult<EdgeID: Hashable & Sendable, NodeID: Hashable & Sendable, PortID: Hashable & Sendable>: Equatable, Sendable {
    case connected(GraphEdgeSpec<EdgeID, NodeID, PortID>)
    case rejected(GraphConnectionRejection)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct GraphConnectionPolicy<PortKind: Hashable & Sendable>: Sendable {
    public let allowsSelfLinks: Bool
    public let allowsCycles: Bool
    public let allowsParallelEdges: Bool
    public let areKindsCompatible: @Sendable (PortKind, PortKind) -> Bool

    public init(
        allowsSelfLinks: Bool = false, allowsCycles: Bool = false, allowsParallelEdges: Bool = false,
        areKindsCompatible: @escaping @Sendable (PortKind, PortKind) -> Bool = { $0 == $1 }
    ) {
        self.allowsSelfLinks = allowsSelfLinks
        self.allowsCycles = allowsCycles
        self.allowsParallelEdges = allowsParallelEdges
        self.areKindsCompatible = areKindsCompatible
    }

    public static var standard: Self { Self() }
}

public struct GraphNodeSpec<NodeID: Hashable & Sendable, PortID: Hashable & Sendable, PortKind: Hashable & Sendable>: Equatable, Identifiable, Sendable {
    public let id: NodeID
    public var frame: CGRect
    public var ports: [GraphPortDescriptor<PortID, PortKind>]
    public var groupID: UUID?
    public var isPinned: Bool
    public var isObstacle: Bool

    public init(
        id: NodeID, frame: CGRect, ports: [GraphPortDescriptor<PortID, PortKind>] = [], groupID: UUID? = nil, isPinned: Bool = false, isObstacle: Bool = true
    ) {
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

    public init(
        id: EdgeID, sourceNodeID: NodeID, sourcePortID: PortID, targetNodeID: NodeID, targetPortID: PortID, relays: [CGPoint] = [], style: GraphEdgeStyle = .obstacleAware()
    ) {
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

    public init(id: UUID = UUID(), title: LocalizedStringResource, memberNodeIDs: Set<NodeID> = [], padding: CGFloat = 20, isCollapsed: Bool = false) {
        self.id = id
        self.title = title
        self.memberNodeIDs = memberNodeIDs
        self.padding = padding.isFinite && padding >= 0 ? padding : 20
        self.isCollapsed = isCollapsed
    }
}

public struct GraphModel<
    NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable
>: Equatable, Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let nodes: [GraphNodeSpec<NodeID, PortID, PortKind>]
        public let edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>]
        public let groups: [GraphGroup<NodeID>]
        public let selection: Set<NodeID>
        public let selectedEdges: Set<EdgeID>
        public let pinnedNodes: Set<NodeID>
        public let focusedNodeID: NodeID?
        public let focusedPortID: PortID?
    }

    private var nodeStorage: OrderedDictionary<NodeID, GraphNodeSpec<NodeID, PortID, PortKind>>
    private var edgeStorage: OrderedDictionary<EdgeID, GraphEdgeSpec<EdgeID, NodeID, PortID>>
    private var groupStorage: OrderedDictionary<UUID, GraphGroup<NodeID>>
    private var portOwners: [PortID: (nodeID: NodeID, descriptor: GraphPortDescriptor<PortID, PortKind>)]
    public private(set) var nodeIndex: SpatialIndex<NodeID>
    public private(set) var portIndex: SpatialIndex<PortID>
    public private(set) var portPlacements: [PortID: GraphPortGeometry]
    public private(set) var selection: Set<NodeID>
    public private(set) var selectedEdges: Set<EdgeID>
    public private(set) var pinnedNodes: Set<NodeID>
    public private(set) var focusedNodeID: NodeID?
    public private(set) var focusedPortID: PortID?
    public let layoutDirection: LayoutDirection
    private let undoLimit: Int
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.layoutDirection == rhs.layoutDirection && lhs.undoLimit == rhs.undoLimit
            && lhs.currentSnapshot() == rhs.currentSnapshot() && lhs.undoStack == rhs.undoStack && lhs.redoStack == rhs.redoStack
    }

    public init(
        nodes: [GraphNodeSpec<NodeID, PortID, PortKind>] = [], edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>] = [], groups: [GraphGroup<NodeID>] = [],
        selection: Set<NodeID> = [], selectedEdges: Set<EdgeID> = [], pinnedNodes: Set<NodeID> = [], focusedNodeID: NodeID? = nil, focusedPortID: PortID? = nil,
        layoutDirection: LayoutDirection = .leftToRight, undoLimit: Int = 64
    ) {
        self.nodeStorage = OrderedDictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        self.edgeStorage = OrderedDictionary(uniqueKeysWithValues: edges.map { ($0.id, $0) })
        self.groupStorage = OrderedDictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        self.layoutDirection = layoutDirection
        self.undoLimit = max(1, undoLimit)
        let explicitPinned = Set(nodes.filter(\.isPinned).map(\.id))
        self.pinnedNodes = pinnedNodes.union(explicitPinned).intersection(Set(nodes.map(\.id)))
        self.selection = selection.intersection(Set(nodes.map(\.id)))
        self.selectedEdges = selectedEdges.intersection(Set(edges.map(\.id)))
        self.focusedNodeID = focusedNodeID.flatMap { nodeStorage[$0] != nil ? $0 : nil }
        self.portOwners = Self.buildPortOwners(from: nodeStorage)
        self.focusedPortID = focusedPortID.flatMap { portOwners[$0] != nil ? $0 : nil }
        self.nodeIndex = SpatialIndex(nodes.map { ($0.id, $0.frame) })
        let placements = Self.buildPortPlacements(from: nodeStorage, layoutDirection: layoutDirection, overrides: [:])
        self.portPlacements = placements
        self.portIndex = SpatialIndex(points: placements.sorted { $0.key < $1.key }.map { ($0.key, $0.value.center) })
    }

    public var nodes: [GraphNodeSpec<NodeID, PortID, PortKind>] { Array(nodeStorage.values) }
    public var edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>] { Array(edgeStorage.values) }
    public var groups: [GraphGroup<NodeID>] { Array(groupStorage.values) }
    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var contentBounds: CGRect? { nodeIndex.contentBounds }

    public func node(for id: NodeID) -> GraphNodeSpec<NodeID, PortID, PortKind>? { nodeStorage[id] }
    public func edge(for id: EdgeID) -> GraphEdgeSpec<EdgeID, NodeID, PortID>? { edgeStorage[id] }
    public func ownerNodeID(for portID: PortID) -> NodeID? { portOwners[portID]?.nodeID }
    public func portDescriptor(for portID: PortID) -> GraphPortDescriptor<PortID, PortKind>? { portOwners[portID]?.descriptor }

    public func edgeCount(for portID: PortID) -> Int {
        edgeStorage.values.reduce(0) { count, edge in count + (edge.sourcePortID == portID || edge.targetPortID == portID ? 1 : 0) }
    }

    public func incidentEdgeIDs(for nodeID: NodeID) -> [EdgeID] {
        edgeStorage.values.filter { $0.sourceNodeID == nodeID || $0.targetNodeID == nodeID }.map(\.id)
    }

    public func groupBounds(for group: GraphGroup<NodeID>) -> CGRect? {
        let rects = group.memberNodeIDs.compactMap { nodeStorage[$0]?.frame }
        return rects.first.map { first in
            rects.dropFirst().reduce(first) { $0.union($1) }.insetBy(dx: -group.padding, dy: -group.padding)
        }
    }

    // --- [VALIDATION]

    public func validateConnection(
        from firstPortID: PortID, to secondPortID: PortID, policy: GraphConnectionPolicy<PortKind> = .standard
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
                switch policy.areKindsCompatible(source.descriptor.kind, target.descriptor.kind) {
                case false: return .failure(.incompatibleKind)
                case true: ()
                }
                switch !policy.allowsSelfLinks && source.nodeID == target.nodeID {
                case true: return .failure(.selfLinkDisallowed)
                case false: ()
                }
                let duplicate = edgeStorage.values.contains { edge in
                    edge.sourcePortID == sourcePortID && edge.targetPortID == targetPortID
                }
                switch !policy.allowsParallelEdges && duplicate {
                case true: return .failure(.duplicateEdge)
                case false: ()
                }
                switch source.descriptor.cardinality.permits(existingCount: edgeCount(for: sourcePortID)) {
                case false: return .failure(.sourceCardinalityExceeded)
                case true: ()
                }
                switch target.descriptor.cardinality.permits(existingCount: edgeCount(for: targetPortID)) {
                case false: return .failure(.targetCardinalityExceeded)
                case true: ()
                }
                switch !policy.allowsCycles && reaches(from: target.nodeID, to: source.nodeID) {
                case true: return .failure(.cycleDisallowed)
                case false: return .success((source.nodeID, sourcePortID, target.nodeID, targetPortID))
                }
            }
        default: return .failure(.missingEndpoint)
        }
    }

    private func reaches(from origin: NodeID, to goal: NodeID) -> Bool {
        switch origin == goal {
        case true: return true
        case false:
            let adjacency = Dictionary(grouping: edgeStorage.values, by: \.sourceNodeID).mapValues { $0.map(\.targetNodeID) }
            let seed: (frontier: [NodeID], visited: Set<NodeID>) = ([origin], [origin])
            return sequence(state: seed) { state -> Bool? in
                switch state.frontier.isEmpty {
                case true: return nil
                case false:
                    let nextNode = state.frontier.removeFirst()
                    let outgoing = adjacency[nextNode] ?? []
                    let hit = outgoing.contains(goal)
                    outgoing.filter { state.visited.insert($0).inserted }.forEach { state.frontier.append($0) }
                    return hit
                }
            }.contains(true)
        }
    }

    // --- [MUTATIONS]

    @discardableResult public mutating func connect(
        id: EdgeID, from firstPortID: PortID, to secondPortID: PortID, style: GraphEdgeStyle = .obstacleAware(), relays: [CGPoint] = [],
        policy: GraphConnectionPolicy<PortKind> = .standard
    ) -> GraphConnectionResult<EdgeID, NodeID, PortID> {
        switch validateConnection(from: firstPortID, to: secondPortID, policy: policy) {
        case .failure(let rejection): return .rejected(rejection)
        case .success(let endpoints):
            pushUndoSnapshot()
            let edge = GraphEdgeSpec(
                id: id, sourceNodeID: endpoints.sourceNode, sourcePortID: endpoints.sourcePort, targetNodeID: endpoints.targetNode, targetPortID: endpoints.targetPort, relays: relays, style: style)
            edgeStorage[id] = edge
            return .connected(edge)
        }
    }

    @discardableResult public mutating func detach(edgeID: EdgeID) -> Bool {
        switch edgeStorage[edgeID] {
        case nil: return false
        case .some:
            pushUndoSnapshot()
            edgeStorage.removeValue(forKey: edgeID)
            selectedEdges.remove(edgeID)
            return true
        }
    }

    @discardableResult public mutating func detachAll(for portID: PortID) -> Int {
        let matching = edgeStorage.values.filter { $0.sourcePortID == portID || $0.targetPortID == portID }.map(\.id)
        switch matching.isEmpty {
        case true: return 0
        case false:
            pushUndoSnapshot()
            matching.forEach { id in
                edgeStorage.removeValue(forKey: id)
                selectedEdges.remove(id)
            }
            return matching.count
        }
    }

    public mutating func moveNode(_ id: NodeID, to origin: CGPoint, recordUndo: Bool = true, measuredOverrides: [PortID: GraphPortPlacement] = [:]) {
        switch (nodeStorage[id], origin.isFinite) {
        case (var spec?, true) where spec.frame.origin != origin:
            switch recordUndo {
            case true: pushUndoSnapshot()
            case false: ()
            }
            spec.frame = CGRect(origin: origin, size: spec.frame.size)
            nodeStorage[id] = spec
            nodeIndex = nodeIndex.updating(id: id, bounds: spec.frame)
            let updatedPorts = GraphPortLayout.resolve(ports: spec.ports, in: spec.frame, layoutDirection: layoutDirection, overrides: measuredOverrides)
            updatedPorts.forEach { portID, geometry in
                portPlacements[portID] = geometry
                portIndex = portIndex.updating(id: portID, bounds: CGRect(origin: geometry.center, size: .zero))
            }
        default: ()
        }
    }

    public mutating func applyMeasuredPorts(_ overrides: [PortID: GraphPortPlacement]) {
        overrides.forEach { portID, placement in
            switch portOwners[portID] {
            case let owner?:
                let geometry = GraphPortGeometry(center: placement.center, edge: placement.edge, tangent: owner.descriptor.tangent)
                switch portPlacements[portID] == geometry {
                case false:
                    portPlacements[portID] = geometry
                    portIndex = portIndex.updating(id: portID, bounds: CGRect(origin: geometry.center, size: .zero))
                case true: ()
                }
            case nil: ()
            }
        }
    }

    public mutating func setSelection(_ ids: Set<NodeID>) { selection = ids.intersection(Set(nodeStorage.keys)) }

    public mutating func setSelectedEdges(_ ids: Set<EdgeID>) { selectedEdges = ids.intersection(Set(edgeStorage.keys)) }

    public mutating func setPinned(_ id: NodeID, _ pinned: Bool) {
        switch nodeStorage[id] {
        case var spec?:
            pushUndoSnapshot()
            spec.isPinned = pinned
            nodeStorage[id] = spec
            switch pinned {
            case true: _ = pinnedNodes.insert(id)
            case false: _ = pinnedNodes.remove(id)
            }
        case nil: ()
        }
    }

    public mutating func setFocus(node: NodeID?, port: PortID? = nil) {
        focusedNodeID = node.flatMap { nodeStorage[$0] != nil ? $0 : nil }
        focusedPortID = port.flatMap { portOwners[$0] != nil ? $0 : nil }
    }

    public mutating func assign(_ nodeIDs: Set<NodeID>, to groupID: UUID) {
        switch groupStorage[groupID] {
        case var group?:
            pushUndoSnapshot()
            let valid = nodeIDs.intersection(Set(nodeStorage.keys))
            group.memberNodeIDs.formUnion(valid)
            groupStorage[groupID] = group
            valid.forEach { id in
                switch nodeStorage[id] {
                case var spec?:
                    spec.groupID = groupID
                    nodeStorage[id] = spec
                case nil: ()
                }
            }
        case nil: ()
        }
    }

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

    // --- [QUERIES & ROUTING]

    public func visibleNodeIDs(in viewport: CanvasViewport, margin: CGFloat = 96) -> [NodeID] {
        let visibleEntries = viewport.visibleEntries(in: nodeIndex, viewportMargin: margin)
        let visibleSet = Set(visibleEntries.map(\.id))
        let retainedIDs = pinnedNodes.union(selection).union(focusedNodeID.map { [$0] } ?? [])
        let extras = retainedIDs.subtracting(visibleSet).compactMap { id in nodeIndex.entries.first { $0.id == id } }
        return (visibleEntries + extras).sorted { $0.order < $1.order }.map(\.id)
    }

    public func visibleEdgeIDs(in viewport: CanvasViewport, margin: CGFloat = 96, routeCache: GraphRouteCache<EdgeID>) -> [EdgeID] {
        let worldRect = viewport.visibleWorldBounds(margin: margin)
        switch worldRect.isNull {
        case true: return []
        case false:
            return edgeStorage.values.compactMap { edge in
                let isSelected = selectedEdges.contains(edge.id)
                let box: CGRect? =
                    routeCache.cachedRoute(for: edge.id)?.boundingBox
                    ?? {
                        switch (portPlacements[edge.sourcePortID], portPlacements[edge.targetPortID]) {
                        case (let from?, let to?):
                            CGRect(
                                x: min(from.center.x, to.center.x), y: min(from.center.y, to.center.y), width: abs(to.center.x - from.center.x),
                                height: abs(to.center.y - from.center.y)
                            ).insetBy(dx: -32, dy: -32)
                        default: nil
                        }
                    }()
                return isSelected || (box?.intersects(worldRect) == true) ? edge.id : nil
            }
        }
    }

    public func routeRequest(
        for edge: GraphEdgeSpec<EdgeID, NodeID, PortID>, edgeStyle: GraphStyle.Edge = .standard, previewOrigins: [NodeID: CGPoint] = [:]
    ) -> GraphRouteRequest? {
        let sourceGeometry = resolvedPortGeometry(for: edge.sourcePortID, previewOrigins: previewOrigins)
        let targetGeometry = resolvedPortGeometry(for: edge.targetPortID, previewOrigins: previewOrigins)
        switch (sourceGeometry, targetGeometry) {
        case (let from?, let to?):
            let corridor = CGRect(
                x: min(from.center.x, to.center.x), y: min(from.center.y, to.center.y), width: abs(to.center.x - from.center.x), height: abs(to.center.y - from.center.y)
            ).insetBy(dx: -max(120, edgeStyle.obstacleClearance * 6), dy: -max(120, edgeStyle.obstacleClearance * 6))
            let nearbyNodes = nodeIndex.entriesIntersecting(corridor)
            let obstacles: [CGRect] = nearbyNodes.compactMap { entry in
                switch entry.id != edge.sourceNodeID && entry.id != edge.targetNodeID {
                case false: nil
                case true:
                    nodeStorage[entry.id].flatMap { spec in
                        spec.isObstacle ? previewOrigins[spec.id].map { CGRect(origin: $0, size: spec.frame.size) } ?? spec.frame : nil
                    }
                }
            }
            return GraphRouteRequest(
                start: from.center, end: to.center, startEdge: from.edge, endEdge: to.edge, startTangent: from.tangent, endTangent: to.tangent, relays: edge.relays, style: edge.style,
                clearance: edgeStyle.obstacleClearance, obstacles: obstacles, edgeStyle: edgeStyle)
        default: return nil
        }
    }

    public func snapPort(
        near viewportPoint: CGPoint, from sourcePortID: PortID, in viewport: CanvasViewport, retaining lockedPortID: PortID? = nil,
        policy: GraphConnectionPolicy<PortKind> = .standard, radii: ClosedRange<CGFloat> = GraphStyle.Port.standard.snapViewportRadii
    ) -> (portID: PortID, geometry: GraphPortGeometry)? {
        let worldPoint = viewportPoint.applying(viewport.viewportToWorld)
        let worldRadius = radii.upperBound / max(0.001, viewport.scale)
        let candidates = portIndex.within(radius: worldRadius, of: worldPoint, excluding: [sourcePortID]) { entry in
            switch validateConnection(from: sourcePortID, to: entry.id, policy: policy) {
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
        let captured = projected.filter { $0.distance <= radii.lowerBound }.min { ($0.distance, $0.id) < ($1.distance, $1.id) }
        let chosen = retained.flatMap { active in captured.map { candidate in candidate.distance + 2 < active.distance ? candidate : active } ?? active } ?? captured
        return chosen.map { ($0.id, $0.geometry) }
    }

    public func alignmentSnap(moving nodeID: NodeID, proposedOrigin: CGPoint, in viewport: CanvasViewport, tolerance: CGFloat = 6) -> CanvasAlignmentSnapResult {
        switch nodeStorage[nodeID] {
        case let spec?:
            let snapping = CanvasAlignmentSnapping(index: nodeIndex, viewportTolerance: tolerance)
            return snapping.snap(moving: CGRect(origin: proposedOrigin, size: spec.frame.size), excluding: [nodeID], in: viewport)
        case nil: return CanvasAlignmentSnapResult(origin: proposedOrigin)
        }
    }

    public func nextFocusableNode(from current: NodeID?, direction: Int = 1) -> NodeID? {
        let ordered = nodeStorage.values.sorted { lhs, rhs in (lhs.frame.minY, lhs.frame.minX, lhs.id) < (rhs.frame.minY, rhs.frame.minX, rhs.id) }.map(\.id)
        switch (ordered.isEmpty, current.flatMap { ordered.firstIndex(of: $0) }) {
        case (true, _): return nil
        case (false, nil): return direction >= 0 ? ordered.first : ordered.last
        case (false, let index?):
            let next = (index + (direction >= 0 ? 1 : -1) + ordered.count) % ordered.count
            return ordered[next]
        }
    }

    public func nextFocusablePort(from current: PortID?, direction: Int = 1) -> PortID? {
        let ordered = portPlacements.sorted { lhs, rhs in (lhs.value.center.y, lhs.value.center.x, lhs.key) < (rhs.value.center.y, rhs.value.center.x, rhs.key) }.map(\.key)
        switch (ordered.isEmpty, current.flatMap { ordered.firstIndex(of: $0) }) {
        case (true, _): return nil
        case (false, nil): return direction >= 0 ? ordered.first : ordered.last
        case (false, let index?):
            let next = (index + (direction >= 0 ? 1 : -1) + ordered.count) % ordered.count
            return ordered[next]
        }
    }

    // --- [PRIVATE]

    private func resolvedPortGeometry(for portID: PortID, previewOrigins: [NodeID: CGPoint]) -> GraphPortGeometry? {
        switch (portPlacements[portID], portOwners[portID]) {
        case (let geometry?, let owner?):
            switch (previewOrigins[owner.nodeID], nodeStorage[owner.nodeID]) {
            case (let previewOrigin?, let spec?):
                let dx = previewOrigin.x - spec.frame.origin.x
                let dy = previewOrigin.y - spec.frame.origin.y
                return GraphPortGeometry(center: CGPoint(x: geometry.center.x + dx, y: geometry.center.y + dy), edge: geometry.edge, tangent: geometry.tangent)
            default: return geometry
            }
        default: return nil
        }
    }

    private func currentSnapshot() -> Snapshot {
        Snapshot(
            nodes: nodes, edges: edges, groups: groups, selection: selection, selectedEdges: selectedEdges, pinnedNodes: pinnedNodes, focusedNodeID: focusedNodeID,
            focusedPortID: focusedPortID)
    }

    private mutating func pushUndoSnapshot() {
        undoStack.append(currentSnapshot())
        switch undoStack.count > undoLimit {
        case true: undoStack.removeFirst(undoStack.count - undoLimit)
        case false: ()
        }
        redoStack.removeAll(keepingCapacity: true)
    }

    private mutating func restore(_ snapshot: Snapshot) {
        nodeStorage = OrderedDictionary(uniqueKeysWithValues: snapshot.nodes.map { ($0.id, $0) })
        edgeStorage = OrderedDictionary(uniqueKeysWithValues: snapshot.edges.map { ($0.id, $0) })
        groupStorage = OrderedDictionary(uniqueKeysWithValues: snapshot.groups.map { ($0.id, $0) })
        selection = snapshot.selection
        selectedEdges = snapshot.selectedEdges
        pinnedNodes = snapshot.pinnedNodes
        focusedNodeID = snapshot.focusedNodeID
        focusedPortID = snapshot.focusedPortID
        portOwners = Self.buildPortOwners(from: nodeStorage)
        nodeIndex = SpatialIndex(snapshot.nodes.map { ($0.id, $0.frame) })
        let placements = Self.buildPortPlacements(from: nodeStorage, layoutDirection: layoutDirection, overrides: [:])
        portPlacements = placements
        portIndex = SpatialIndex(points: placements.sorted { $0.key < $1.key }.map { ($0.key, $0.value.center) })
    }

    private static func buildPortOwners(
        from nodes: OrderedDictionary<NodeID, GraphNodeSpec<NodeID, PortID, PortKind>>
    ) -> [PortID: (nodeID: NodeID, descriptor: GraphPortDescriptor<PortID, PortKind>)] {
        Dictionary(uniqueKeysWithValues: nodes.values.flatMap { spec in spec.ports.map { port in (port.id, (spec.id, port)) } })
    }

    private static func buildPortPlacements(
        from nodes: OrderedDictionary<NodeID, GraphNodeSpec<NodeID, PortID, PortKind>>, layoutDirection: LayoutDirection, overrides: [PortID: GraphPortPlacement]
    ) -> [PortID: GraphPortGeometry] {
        nodes.values.reduce(into: [PortID: GraphPortGeometry]()) { map, spec in
            GraphPortLayout.resolve(ports: spec.ports, in: spec.frame, layoutDirection: layoutDirection, overrides: overrides).forEach { key, value in map[key] = value }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GraphNode<ContextMenuContent: View>: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @FocusState private var isFocused: Bool
    @State private var isHovered = false
    @State private var isDragging = false

    private let title: Text
    private let detail: Text?
    private let badge: Text?
    private let symbol: SymbolSource?
    private let state: GraphNodeState
    private let tag: (color: SwiftUI.Color, label: Text)?
    private let dragConfiguration: Drag.Configuration?
    private let onDrag: (@MainActor (Drag.Transition) -> Void)?
    private let action: (() -> Void)?
    private let contextMenuContent: ContextMenuContent

    public init(
        _ title: LocalizedStringResource, detail: LocalizedStringResource? = nil, badge: LocalizedStringResource? = nil, symbol: SymbolSource? = nil, state: GraphNodeState = .normal,
        tag: (color: SwiftUI.Color, label: LocalizedStringResource)? = nil, dragConfiguration: Drag.Configuration? = nil, onDrag: (@MainActor (Drag.Transition) -> Void)? = nil,
        action: (() -> Void)? = nil, @ContentBuilder contextMenu: () -> ContextMenuContent = { EmptyView() }
    ) {
        self.title = Text(title)
        self.detail = detail.map(Text.init)
        self.badge = badge.map(Text.init)
        self.symbol = symbol
        self.state = state
        self.tag = tag.map { entry in (entry.color, Text(entry.label)) }
        self.dragConfiguration = dragConfiguration
        self.onDrag = onDrag
        self.action = action
        self.contextMenuContent = contextMenu()
    }

    public var body: some View {
        let label = state.label.map(Text.init)
        interactiveCard.accessibilityAddTraits(state.isSelectedState ? .isSelected : []).accessibilityValue(label ?? Text(verbatim: ""), isEnabled: label != nil)
    }

    @ViewBuilder private var interactiveCard: some View {
        let pointerStyle: PointerStyle? =
            switch (isEnabled && !suppressesPointerHover, onDrag != nil, isDragging, action != nil) {
            case (true, true, true, _): .grabActive
            case (true, true, false, _): .grabIdle
            case (true, false, _, true): .link
            default: nil
            }
        let interactive = card.onHoverIntent { admitted in isHovered = admitted }.pointerStyle(pointerStyle).pointerDrag(
            dragConfiguration ?? Drag.Configuration(minimumDistance: graphStyle.node.dragMinimumDistance, cancelsOnEscape: true), isEnabled: isEnabled && onDrag != nil,
            onTransition: { transition in
                isDragging = transition.phase == .active
                onDrag?(transition)
            }
        ).contextMenu { contextMenuContent }

        switch action {
        case let activate?: Button(action: activate) { interactive }.buttonStyle(.plain).focused($isFocused)
        case nil: interactive.focusable(isEnabled && onDrag != nil).focused($isFocused)
        }
    }

    private var card: some View {
        let nodeStyle = graphStyle.node
        let shape = RoundedRectangle(cornerRadius: theme.radii.control, style: .continuous)
        let surface = theme.colors.surface
        let selectedBorderWidth = nodeStyle.selectedBorderWidth ?? theme.controls.focusRingWidth
        let (borderColor, stroke): (AdaptiveColor, StrokeStyle) =
            switch state {
            case .normal: (isHovered ? theme.colors.accent : theme.colors.border, StrokeStyle(lineWidth: nodeStyle.borderWidth))
            case .current: (theme.colors.accent, StrokeStyle(lineWidth: nodeStyle.borderWidth, lineCap: .round, dash: nodeStyle.currentDashPattern))
            case .selected: (theme.colors.accent, StrokeStyle(lineWidth: selectedBorderWidth))
            case .inSelection: (theme.colors.accent, StrokeStyle(lineWidth: selectedBorderWidth, dash: nodeStyle.inSelectionDashPattern))
            }
        let outline = theme.colors.foreground(borderColor, on: surface, requirement: .ui)
        let primaryInk = theme.colors.foreground(theme.colors.primary, on: surface, requirement: .text)
        let secondaryInk = theme.colors.foreground(theme.colors.secondary, on: surface, requirement: .text)
        let glyphSize = max(nodeStyle.minimumGlyphSize, theme.spacing.md)
        let accentBarWidth = max(nodeStyle.minimumTagBarWidth, theme.spacing.xxs)

        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                symbol.map { Glyph($0, size: glyphSize).accessibilityHidden(true) }
                title.font(theme.typography.caption.weight(.semibold)).lineLimit(1)
                switch badge {
                case let badge?:
                    Spacer(minLength: theme.spacing.xs)
                    badge.font(theme.typography.caption2.monospacedDigit()).foregroundStyle(secondaryInk)
                case nil: EmptyView()
                }
            }
            detail.map { text in text.font(theme.typography.caption.monospaced()).foregroundStyle(secondaryInk).lineLimit(1).truncationMode(.middle) }
            (differentiateWithoutColor ? tag?.label : nil).map { text in text.font(theme.typography.caption2).foregroundStyle(secondaryInk).lineLimit(1) }
        }.foregroundStyle(primaryInk).padding(theme.spacing.sm).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).background(surface, in: shape).overlay(alignment: .leading) {
            tag.map { tag in
                Rectangle().fill(tag.color).frame(width: accentBarWidth).accessibilityElement(children: .ignore).accessibilityLabel(tag.label).accessibilityHidden(differentiateWithoutColor)
            }
        }.clipShape(shape).overlay { shape.strokeBorder(outline, style: stroke).allowsHitTesting(false).accessibilityHidden(true) }.selectionCue(state.isSelectedState, in: shape).focusVisibleRing(
            isFocused: isFocused, in: shape
        ).contentShape(shape).accessibilityElement(children: .combine)
    }
}

public struct GraphOverview<
    NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable
>: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.resolvedTheme) private var resolvedTheme
    private let model: GraphModel<NodeID, PortID, EdgeID, PortKind>
    @Binding private var viewport: CanvasViewport

    public init(model: GraphModel<NodeID, PortID, EdgeID, PortKind>, viewport: Binding<CanvasViewport>) {
        self.model = model
        _viewport = viewport
    }

    public var body: some View {
        let size = graphStyle.node.overviewSize
        let nodeColor = resolvedTheme.palette[.border].swiftUIColor
        let selectedColor = resolvedTheme.palette[.accent].swiftUIColor
        let viewportStroke = resolvedTheme.palette[.primary].swiftUIColor
        let shape = RoundedRectangle(cornerRadius: resolvedTheme.radii.control, style: .continuous)

        SwiftUI.Canvas(opaque: false, rendersAsynchronously: false) { graphics, canvasSize in
            let worldBounds = model.contentBounds.map { $0.insetBy(dx: -40, dy: -40) }
            switch (worldBounds, canvasSize.width > 0 && canvasSize.height > 0) {
            case (let bounds?, true) where bounds.isFiniteNonEmpty:
                let fitScale = min(canvasSize.width / bounds.width, canvasSize.height / bounds.height)
                let originX = (canvasSize.width - bounds.width * fitScale) * 0.5
                let originY = (canvasSize.height - bounds.height * fitScale) * 0.5
                let project: (CGRect) -> CGRect = { rect in
                    CGRect(
                        x: originX + (rect.minX - bounds.minX) * fitScale, y: originY + (rect.minY - bounds.minY) * fitScale, width: max(2, rect.width * fitScale),
                        height: max(2, rect.height * fitScale))
                }
                model.nodes.forEach { spec in
                    let isSelected = model.selection.contains(spec.id) || model.pinnedNodes.contains(spec.id)
                    graphics.fill(Path(project(spec.frame)), with: .color(isSelected ? selectedColor : nodeColor))
                }
                let visibleWorld = viewport.visibleWorldBounds()
                switch visibleWorld.isNull {
                case false: graphics.stroke(Path(project(visibleWorld)), with: .color(viewportStroke), lineWidth: 1)
                case true: ()
                }
            default: ()
            }
        }.frame(width: size.width, height: size.height).background(resolvedTheme.palette[.panel].swiftUIColor, in: shape).hairlineBorder(resolvedTheme.palette[.border].swiftUIColor, in: shape)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { value in
                    switch model.contentBounds.map({ $0.insetBy(dx: -40, dy: -40) }) {
                    case let bounds? where bounds.isFiniteNonEmpty && size.width > 0 && size.height > 0:
                        let fitScale = min(size.width / bounds.width, size.height / bounds.height)
                        let originX = (size.width - bounds.width * fitScale) * 0.5
                        let originY = (size.height - bounds.height * fitScale) * 0.5
                        let worldTarget = CGPoint(x: bounds.minX + (value.location.x - originX) / fitScale, y: bounds.minY + (value.location.y - originY) / fitScale)
                        viewport = viewport.centering(on: worldTarget)
                    default: ()
                    }
                }
            ).accessibilityElement(children: .ignore).accessibilityLabel(Text("Graph Overview", bundle: .module))
    }
}

public struct GraphCanvas<
    NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable, NodeContent: View
>: View {
    private struct DraggingNode {
        let id: NodeID
        let startOrigin: CGPoint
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
    private let makeEdgeID: @MainActor (PortID, PortID) -> EdgeID
    private let showsOverview: Bool
    private let onConnectionRejected: (@MainActor (GraphConnectionRejection) -> Void)?
    private let nodeContent: (GraphNodeSpec<NodeID, PortID, PortKind>, GraphNodeState, Bool) -> NodeContent

    public init(
        model: Binding<GraphModel<NodeID, PortID, EdgeID, PortKind>>, viewport: Binding<CanvasViewport>, policy: GraphConnectionPolicy<PortKind> = .standard, showsOverview: Bool = false,
        makeEdgeID: @escaping @MainActor (PortID, PortID) -> EdgeID, onConnectionRejected: (@MainActor (GraphConnectionRejection) -> Void)? = nil,
        @ViewBuilder nodeContent: @escaping (GraphNodeSpec<NodeID, PortID, PortKind>, GraphNodeState, _ isReadable: Bool) -> NodeContent
    ) {
        _model = model
        _viewport = viewport
        self.policy = policy
        self.showsOverview = showsOverview
        self.makeEdgeID = makeEdgeID
        self.onConnectionRejected = onConnectionRejected
        self.nodeContent = nodeContent
    }

    public var body: some View {
        let previewOrigins: [NodeID: CGPoint] = draggingNode.map { [$0.id: $0.previewOrigin] } ?? [:]
        let isReadable = viewport.scale >= graphStyle.node.readableZoomThreshold
        let visibleNodes = model.visibleNodeIDs(in: viewport)
        let visibleEdges = model.visibleEdgeIDs(in: viewport, routeCache: routeCache)
        let visibleSpecs = visibleNodes.compactMap { model.node(for: $0) }
        let visibleEdgeSpecs = visibleEdges.compactMap { model.edge(for: $0) }
        let alignmentColor = theme.colors.accent.color(for: colorScheme, contrast: contrast).swiftUIColor

        ZStack(alignment: .bottomTrailing) {
            InfiniteCanvas(viewport: $viewport, navigation: .all, onSelection: { _ in
                model.setSelection([])
                model.setSelectedEdges([])
                keyboardPendingPortID = nil
            }) { activeViewport in
                let activeWorld = activeViewport.visibleWorldBounds(margin: 96)
                ForEach(model.groups) { group in
                    switch model.groupBounds(for: group) {
                    case let rect? where !activeWorld.isNull && rect.intersects(activeWorld):
                        RoundedRectangle(cornerRadius: theme.radii.panel, style: .continuous).fill(theme.colors.panel.color(for: colorScheme, contrast: contrast).swiftUIColor.opacity(0.35))
                            .overlay { RoundedRectangle(cornerRadius: theme.radii.panel, style: .continuous).strokeBorder(theme.colors.border, lineWidth: 1) }
                            .overlay(alignment: .topLeading) { Text(group.title).font(theme.typography.caption2).padding(theme.spacing.xs) }
                            .allowsHitTesting(false).canvasPlacement(.bounds(rect))
                    default: EmptyView()
                    }
                }

                ForEach(visibleEdgeSpecs) { edge in
                    let request = model.routeRequest(for: edge, edgeStyle: graphStyle.edge, previewOrigins: previewOrigins)
                    let outcome: GraphRouteOutcome =
                        request.map { req in
                            previewOrigins.isEmpty ? (routeCache.cachedOutcome(for: edge.id) ?? GraphEdgeRouter.route(req)) : GraphEdgeRouter.route(req, previous: routeCache.cachedRoute(for: edge.id))
                        } ?? .noRoute(.invalidEndpoints)
                    let from = model.portPlacements[edge.sourcePortID]?.center ?? .zero
                    let to = model.portPlacements[edge.targetPortID]?.center ?? .zero
                    let rawBounds =
                        outcome.route?.boundingBox ?? CGRect(x: min(from.x, to.x), y: min(from.y, to.y), width: max(1, abs(to.x - from.x)), height: max(1, abs(to.y - from.y)))
                    let hitPadding = max(24, graphStyle.edge.minimumHitWidth) / max(0.001, activeViewport.scale)
                    let paddedBounds = rawBounds.insetBy(dx: -hitPadding, dy: -hitPadding)
                    let toLocal = CGAffineTransform(translationX: -paddedBounds.minX, y: -paddedBounds.minY)
                        .concatenating(CGAffineTransform(scaleX: activeViewport.scale, y: activeViewport.scale))
                    GraphEdge(
                        outcome: outcome.applying(toLocal), fallbackStart: from.applying(toLocal), fallbackEnd: to.applying(toLocal), isSelected: model.selectedEdges.contains(edge.id),
                        isViewportScaled: true,
                        action: {
                            model.setSelectedEdges([edge.id])
                            model.setSelection([])
                        }
                    ).canvasPlacement(.bounds(paddedBounds))
                }

                switch connectingDraft {
                case let draft?:
                    switch model.portPlacements[draft.sourcePortID] {
                    case let sourceGeom?:
                        let targetGeom = draft.snappedPortID.flatMap { model.portPlacements[$0] }
                        let endPoint = targetGeom?.center ?? draft.pointerWorld
                        let endEdge = targetGeom?.edge ?? .leading
                        let rawBounds = CGRect(
                            x: min(sourceGeom.center.x, endPoint.x), y: min(sourceGeom.center.y, endPoint.y), width: max(1, abs(endPoint.x - sourceGeom.center.x)),
                            height: max(1, abs(endPoint.y - sourceGeom.center.y)))
                        let hitPadding = max(24, graphStyle.edge.minimumHitWidth) / max(0.001, activeViewport.scale)
                        let paddedBounds = rawBounds.insetBy(dx: -hitPadding, dy: -hitPadding)
                        let toLocal = CGAffineTransform(translationX: -paddedBounds.minX, y: -paddedBounds.minY)
                            .concatenating(CGAffineTransform(scaleX: activeViewport.scale, y: activeViewport.scale))
                        GraphEdge(
                            from: sourceGeom.center.applying(toLocal), to: endPoint.applying(toLocal), startEdge: sourceGeom.edge, endEdge: endEdge, style: .bezier(), isSelected: true,
                            isViewportScaled: true
                        ).allowsHitTesting(false).canvasPlacement(.bounds(paddedBounds))
                    case nil: EmptyView()
                    }
                case nil: EmptyView()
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
                    nodeContent(spec, nodeState, isReadable).pointerDrag(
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
                                descriptor.port(isConnected: isConnected), isHighlighted: highlighted,
                                onDrag: { transition in handlePortDrag(from: descriptor.id, transition: transition, viewport: activeViewport) },
                                onDetach: { _ = model.detachAll(for: descriptor.id) },
                                onAction: { handlePortActivate(descriptor.id) }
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
            }.graphConnections(for: PortID.self) { measured in
                Color.clear.onChange(of: measured) { _, updated in
                    switch updated.isEmpty {
                    case false:
                        let inWorld = updated.compactMapValues { placement -> GraphPortPlacement? in
                            let worldPoint = placement.center.applying(viewport.viewportToWorld)
                            return worldPoint.isFinite ? GraphPortPlacement(center: worldPoint, edge: placement.edge) : nil
                        }
                        model.applyMeasuredPorts(inWorld)
                    case true: ()
                    }
                }
            }.focusable(true, interactions: .edit).focused($canvasFocused).onKeyPress { handleKeyPress($0) }.onChange(of: model, initial: true) { _, updated in
                refreshRouteCache(for: updated)
            }

            switch showsOverview {
            case true: GraphOverview(model: model, viewport: $viewport).padding(theme.spacing.sm)
            case false: EmptyView()
            }
        }
    }

    private func refreshRouteCache(for current: GraphModel<NodeID, PortID, EdgeID, PortKind>) {
        routeCache.prune(keeping: Set(current.edges.map(\.id)))
        current.edges.forEach { edge in
            switch current.routeRequest(for: edge, edgeStyle: graphStyle.edge) {
            case let request?: _ = routeCache.resolve(edgeID: edge.id, request: request)
            case nil: routeCache.invalidate([edge.id])
            }
        }
    }

    private func handleNodeDrag(spec: GraphNodeSpec<NodeID, PortID, PortKind>, transition: Drag.Transition, viewport: CanvasViewport) {
        switch (transition.phase, transition.sample) {
        case (.active, let sample?):
            let baseOrigin = draggingNode?.id == spec.id ? draggingNode?.startOrigin ?? spec.frame.origin : spec.frame.origin
            let worldStart = sample.startLocation.applying(viewport.viewportToWorld)
            let worldCurrent = sample.location.applying(viewport.viewportToWorld)
            let rawOrigin = CGPoint(x: baseOrigin.x + (worldCurrent.x - worldStart.x), y: baseOrigin.y + (worldCurrent.y - worldStart.y))
            let snapped = model.alignmentSnap(moving: spec.id, proposedOrigin: rawOrigin, in: viewport, tolerance: graphStyle.node.alignmentTolerance)
            draggingNode = DraggingNode(id: spec.id, startOrigin: baseOrigin, previewOrigin: snapped.origin, guides: snapped.guides)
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
            let snapped = model.snapPort(
                near: sample.location, from: portID, in: viewport, retaining: connectingDraft?.snappedPortID, policy: policy, radii: graphStyle.port.snapViewportRadii)
            connectingDraft = ConnectingDraft(sourcePortID: portID, pointerWorld: worldPointer, snappedPortID: snapped?.portID)
        case (.ended, _):
            let draft = connectingDraft.take()
            switch draft?.snappedPortID {
            case let targetPortID?:
                let outcome = model.connect(id: makeEdgeID(portID, targetPortID), from: portID, to: targetPortID, policy: policy)
                switch outcome {
                case .connected: ()
                case .rejected(let reason): onConnectionRejected?(reason)
                }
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
            switch model.connect(id: makeEdgeID(first, portID), from: first, to: portID, policy: policy) {
            case .connected: ()
            case .rejected(let reason): onConnectionRejected?(reason)
            }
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
        case (.tab, let modifiers):
            let direction = modifiers.contains(.shift) ? -1 : 1
            switch modifiers.contains(.option) {
            case true:
                let nextPort = model.nextFocusablePort(from: model.focusedPortID, direction: direction)
                model.setFocus(node: nextPort.flatMap { model.ownerNodeID(for: $0) }, port: nextPort)
                return nextPort != nil ? .handled : .ignored
            case false:
                let nextNode = model.nextFocusableNode(from: model.focusedNodeID, direction: direction)
                model.setFocus(node: nextNode, port: nextNode.flatMap { model.node(for: $0)?.ports.first?.id })
                nextNode.map { model.setSelection([$0]) }
                return nextNode != nil ? .handled : .ignored
            }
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
            case (true, _):
                Array(model.selectedEdges).forEach { _ = model.detach(edgeID: $0) }
                return .handled
            case (false, let portID?):
                return model.detachAll(for: portID) > 0 ? .handled : .ignored
            case (false, nil): return .ignored
            }
        case (KeyEquivalent("z"), let modifiers) where modifiers.contains(.command):
            let handled = modifiers.contains(.shift) ? model.redo() : model.undo()
            return handled ? .handled : .ignored
        default: return .ignored
        }
    }
}
