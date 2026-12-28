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
    public var ports: [GraphPort<PortID, PortKind>]
    public var groupID: UUID?
    public var isPinned: Bool
    public var isObstacle: Bool

    public init(id: NodeID, frame: CGRect, ports: [GraphPort<PortID, PortKind>] = [], groupID: UUID? = nil, isPinned: Bool = false, isObstacle: Bool = true) {
        self.id = id
        self.frame = frame.standardized
        self.ports = ports
        self.groupID = groupID
        self.isPinned = isPinned
        self.isObstacle = isObstacle
    }

    fileprivate func hasSamePortLayout(as other: Self) -> Bool { id == other.id && frame.size == other.frame.size && ports == other.ports }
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

final class GraphRevision: Sendable {}

public struct GraphModel<NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable>: Equatable, Sendable {
    private var nodeStorage: OrderedDictionary<NodeID, GraphNodeSpec<NodeID, PortID, PortKind>> { didSet { revision = GraphRevision() } }
    private var edgeStorage: OrderedDictionary<EdgeID, GraphEdgeSpec<EdgeID, NodeID, PortID>> { didSet { revision = GraphRevision() } }
    private var incidence: [PortID: Set<EdgeID>]
    private var groupStorage: OrderedDictionary<UUID, GraphGroup<NodeID>> { didSet { revision = GraphRevision() } }
    private var portOwners: [PortID: (nodeID: NodeID, port: GraphPort<PortID, PortKind>)]
    public private(set) var nodeIndex: SpatialIndex<NodeID>
    public private(set) var portIndex: SpatialIndex<PortID>
    public private(set) var portPlacements: [PortID: GraphPortGeometry] { didSet { revision = GraphRevision() } }
    private var portMeasurements: [PortID: GraphPortGeometry] = [:]
    public private(set) var selection: Set<NodeID>
    public private(set) var selectedEdges: Set<EdgeID>
    public private(set) var pinnedNodes: Set<NodeID>
    public private(set) var focusedNodeID: NodeID?
    public private(set) var focusedPortID: PortID?
    public let layoutDirection: LayoutDirection
    private(set) var revision = GraphRevision()

    public init(
        nodes: [GraphNodeSpec<NodeID, PortID, PortKind>] = [], edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>] = [], groups: [GraphGroup<NodeID>] = [], selection: Set<NodeID> = [],
        selectedEdges: Set<EdgeID> = [], pinnedNodes: Set<NodeID> = [], focusedNodeID: NodeID? = nil, focusedPortID: PortID? = nil, layoutDirection: LayoutDirection = .leftToRight
    ) {
        self.init(
            nodes: nodes, edges: edges, groups: groups, selection: selection, selectedEdges: selectedEdges, pinnedNodes: pinnedNodes, focusedNodeID: focusedNodeID, focusedPortID: focusedPortID,
            layoutDirection: layoutDirection, retaining: nil)
    }

    private init(
        nodes: some Collection<GraphNodeSpec<NodeID, PortID, PortKind>>, edges: some Collection<GraphEdgeSpec<EdgeID, NodeID, PortID>>, groups: some Collection<GraphGroup<NodeID>>,
        selection: Set<NodeID>, selectedEdges: Set<EdgeID>, pinnedNodes: Set<NodeID>, focusedNodeID: NodeID?, focusedPortID: PortID?, layoutDirection: LayoutDirection, retaining previous: Self?
    ) {
        let uniqueNodes = OrderedDictionary(nodes.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let uniqueGroups = OrderedDictionary(groups.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let owners = Dictionary(uniqueNodes.values.lazy.flatMap { node in node.ports.lazy.map { ($0.id, (nodeID: node.id, port: $0)) } }, uniquingKeysWith: { first, _ in first })
        let memberships = uniqueGroups.values.lazy.flatMap { group in group.memberNodeIDs.lazy.map { ($0, group.id) } }
        let authoredGroups: [NodeID: UUID] = previous == nil ? Dictionary(memberships, uniquingKeysWith: { first, _ in first }) : [:]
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
        let endpoints = edgeStorage.values.lazy.flatMap { edge in [(edge.sourcePortID, edge.id), (edge.targetPortID, edge.id)] }
        self.incidence = Dictionary(grouping: endpoints, by: \.0).mapValues { Set($0.lazy.map(\.1)) }
        self.groupStorage = uniqueGroups.mapValues { group in
            var resolved = group
            resolved.memberNodeIDs = Set((membership[group.id] ?? []).lazy.map(\.id))
            return resolved
        }
        self.layoutDirection = layoutDirection
        self.pinnedNodes = Set(nodesByID.values.lazy.filter(\.isPinned).map(\.id))
        self.selection = selection
        self.selectedEdges = selectedEdges
        self.focusedNodeID = focusedNodeID
        self.portOwners = owners
        self.focusedPortID = focusedPortID
        self.nodeIndex = SpatialIndex(nodesByID.values.map { ($0.id, $0.frame) })
        self.portPlacements = [:]
        self.portIndex = SpatialIndex()
        self.portMeasurements =
            previous.map { old in
                let unchanged = nodesByID.values.lazy.filter { node in old.nodeStorage[node.id]?.hasSamePortLayout(as: node) == true }
                let measured = unchanged.flatMap { node in node.ports.lazy.compactMap { port in old.portMeasurements[port.id].map { (port.id, $0) } } }
                return old.portMeasurements.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: measured)
            } ?? [:]
        reconcileSelection()
        placePorts()
    }

    public var nodes: [GraphNodeSpec<NodeID, PortID, PortKind>] { Array(nodeStorage.values) }
    var visibleNodes: [GraphNodeSpec<NodeID, PortID, PortKind>] { nodeStorage.values.filter { collapsedGroup(of: $0.id) == nil } }
    public var edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>] { Array(edgeStorage.values) }
    public var groups: [GraphGroup<NodeID>] { Array(groupStorage.values) }
    public var contentBounds: CGRect? {
        let frames = nodeIndex.entries.lazy.filter { collapsedGroup(of: $0.id) == nil }
        let visible = groupStorage.values.contains(where: \.isCollapsed) ? frames.reduce(CGRect.null) { bounds, entry in bounds.union(entry.bounds) } : nodeIndex.contentBounds ?? .null
        let bounds = groupStorage.values.lazy.compactMap(groupBounds(for:)).reduce(visible) { bounds, group in bounds.union(group) }
        return bounds.isNull ? nil : bounds
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        let isSameContent = lhs.nodeStorage == rhs.nodeStorage && lhs.edgeStorage == rhs.edgeStorage && lhs.groupStorage == rhs.groupStorage && lhs.portMeasurements == rhs.portMeasurements
        let isSameSelection = lhs.selection == rhs.selection && lhs.selectedEdges == rhs.selectedEdges && lhs.pinnedNodes == rhs.pinnedNodes
        return isSameContent && isSameSelection && lhs.focusedNodeID == rhs.focusedNodeID && lhs.focusedPortID == rhs.focusedPortID && lhs.layoutDirection == rhs.layoutDirection
    }

    // --- [LOOKUPS]

    public func node(for id: NodeID) -> GraphNodeSpec<NodeID, PortID, PortKind>? { nodeStorage[id] }
    public func edge(for id: EdgeID) -> GraphEdgeSpec<EdgeID, NodeID, PortID>? { edgeStorage[id] }
    public func ownerNodeID(for portID: PortID) -> NodeID? { portOwners[portID]?.nodeID }
    public func port(for portID: PortID) -> GraphPort<PortID, PortKind>? { portOwners[portID]?.port }

    public func edgeCount(for portID: PortID) -> Int { incidence[portID]?.count ?? 0 }

    public func incidentEdgeIDs(for nodeID: NodeID) -> [EdgeID] { ordered(Set((nodeStorage[nodeID]?.ports ?? []).lazy.flatMap { incidence[$0.id] ?? [] })) }

    private func ordered(_ edges: Set<EdgeID>) -> [EdgeID] { edges.compactMap { edgeStorage.index(forKey: $0) }.sorted().map { edgeStorage.keys[$0] } }

    private func neighbors(of nodeID: NodeID, from near: KeyPath<GraphEdgeSpec<EdgeID, NodeID, PortID>, NodeID>, to far: KeyPath<GraphEdgeSpec<EdgeID, NodeID, PortID>, NodeID>) -> [NodeID] {
        let ports = nodeStorage[nodeID]?.ports ?? []
        let ids = ports.lazy.flatMap { port in incidence[port.id] ?? [] }
        return ids.compactMap { id in edgeStorage[id].flatMap { edge in edge[keyPath: near] == nodeID ? edge[keyPath: far] : nil } }
    }

    public func groupBounds(for group: GraphGroup<NodeID>) -> CGRect? {
        let rects = group.memberNodeIDs.compactMap { nodeStorage[$0]?.frame }
        return rects.first.map { first in rects.dropFirst().reduce(first) { bounds, rect in bounds.union(rect) }.insetBy(dx: -group.padding, dy: -group.padding) }.map { open in
            group.isCollapsed ? CGRect(origin: open.origin, size: group.collapsedSize) : open
        }
    }

    public var concealedNodeIDs: Set<NodeID> { Set(groupStorage.values.lazy.filter(\.isCollapsed).flatMap(\.memberNodeIDs)) }

    private func collapsedGroup(of nodeID: NodeID) -> GraphGroup<NodeID>? { nodeStorage[nodeID]?.groupID.flatMap { groupStorage[$0] }.flatMap { $0.isCollapsed ? $0 : nil } }

    func visibleNode(_ id: NodeID) -> GraphNodeSpec<NodeID, PortID, PortKind>? { collapsedGroup(of: id) == nil ? nodeStorage[id] : nil }

    func visibleOwner(of portID: PortID) -> NodeID? { ownerNodeID(for: portID).flatMap(visibleNode)?.id }

    private func isConcealed(_ edge: GraphEdgeSpec<EdgeID, NodeID, PortID>) -> Bool { collapsedGroup(of: edge.sourceNodeID)?.memberNodeIDs.contains(edge.targetNodeID) == true }

    public func visibleNodeIDs(in region: CanvasRegion, margin: CGFloat = GraphStyle.Node.standard.visibilityMargin) -> [NodeID] {
        let retained = pinnedNodes.union(selection).union(focusedNodeID.map { [$0] } ?? []).filter { nodeIndex.bounds(for: $0) != nil }
        return retained.union(region.entries(in: nodeIndex, margin: margin).map(\.id)).subtracting(concealedNodeIDs).compactMap { id in nodeStorage.index(forKey: id) }.sorted().map { index in
            nodeStorage.keys[index]
        }
    }

    func visibleEdgeIDs(in region: CanvasRegion, requests: GraphRouteRequests<EdgeID>, routeCache: GraphRouteCache<EdgeID>, margin: CGFloat = GraphStyle.Node.standard.visibilityMargin) -> [EdgeID] {
        let world = region.world(margin: margin)
        let drawn = requests.edges(near: world).filter { id in
            let bounds = requests[id].map { request in
                switch routeCache.cachedOutcome(for: id, request: request) {
                case .success(let route)?: route.boundingBox
                case .failure?: request.extent
                case nil: request.reach
                }
            }
            return bounds.map(world.overlaps) == true
        }
        return world.isNull ? [] : ordered(selectedEdges.union(drawn))
    }

    // --- [CONNECTIONS]

    public func validateConnection(
        from firstPortID: PortID, to secondPortID: PortID, policy: GraphConnectionPolicy<PortKind> = .standard
    ) -> Result<(sourceNode: NodeID, sourcePort: PortID, targetNode: NodeID, targetPort: PortID), GraphConnectionRejection> {
        connection(from: firstPortID, to: secondPortID, policy: policy) { source, target in
            Self.reachable(from: target) { neighbors(of: $0, from: \.sourceNodeID, to: \.targetNodeID) }.contains(source)
        }
    }

    private func connection(
        from firstPortID: PortID, to secondPortID: PortID, policy: GraphConnectionPolicy<PortKind>, wouldCycle: (NodeID, NodeID) -> Bool
    ) -> Result<(sourceNode: NodeID, sourcePort: PortID, targetNode: NodeID, targetPort: PortID), GraphConnectionRejection> {
        switch (portOwners[firstPortID], portOwners[secondPortID]) {
        case (let first?, let second?):
            switch first.port.direction.oriented(with: second.port.direction) {
            case nil: return .failure(.incompatibleDirection)
            case let forward?:
                let (source, target) = forward ? (first, second) : (second, first)
                let (sourcePortID, targetPortID) = (source.port.id, target.port.id)
                let existing = incidence[sourcePortID] ?? []
                func duplicates(_ id: EdgeID) -> Bool { edgeStorage[id].map { $0.sourcePortID == sourcePortID && $0.targetPortID == targetPortID } == true }
                return switch policy {
                case _ where !policy.areKindsCompatible(source.port.kind, target.port.kind): .failure(.incompatibleKind)
                case _ where !policy.allowsSelfLinks && source.nodeID == target.nodeID: .failure(.selfLinkDisallowed)
                case _ where !policy.allowsParallelEdges && existing.contains(where: duplicates): .failure(.duplicateEdge)
                case _ where !source.port.cardinality.permits(existingCount: existing.count): .failure(.sourceCardinalityExceeded)
                case _ where !target.port.cardinality.permits(existingCount: edgeCount(for: targetPortID)): .failure(.targetCardinalityExceeded)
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
        let connection = edgeStorage[id] == nil ? validateConnection(from: firstPortID, to: secondPortID, policy: policy) : .failure(.duplicateEdgeID)
        return connection.map { endpoints in
            let edge = GraphEdgeSpec(
                id: id, sourceNodeID: endpoints.sourceNode, sourcePortID: endpoints.sourcePort, targetNodeID: endpoints.targetNode, targetPortID: endpoints.targetPort, relays: relays, style: style)
            edgeStorage[id] = edge
            [edge.sourcePortID, edge.targetPortID].forEach { incidence[$0, default: []].insert(id) }
            return edge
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
            edgeStorage[edgeID] = updated
            return true
        default: return false
        }
    }

    @discardableResult public mutating func detach(edgeID: EdgeID) -> Bool { detach(CollectionOfOne(edgeID)) > 0 }

    @discardableResult public mutating func detachAll(for portID: PortID) -> Int { detach(incidence[portID] ?? []) }

    @discardableResult public mutating func detach(_ edges: some Sequence<EdgeID>) -> Int {
        let matching = Set(edges).intersection(edgeStorage.keys)
        matching.compactMap { edgeStorage[$0] }.forEach { edge in [edge.sourcePortID, edge.targetPortID].forEach { incidence[$0]?.remove(edge.id) } }
        edgeStorage = matching.isEmpty ? edgeStorage : edgeStorage.filter { !matching.contains($0.key) }
        selectedEdges.subtract(matching)
        return matching.count
    }

    public func snapPort(
        near viewportPoint: CGPoint, from sourcePortID: PortID, in viewport: CanvasViewport, retaining lockedPortID: PortID? = nil, policy: GraphConnectionPolicy<PortKind> = .standard,
        style: GraphStyle.Port = .standard
    ) -> (portID: PortID, geometry: GraphPortGeometry)? {
        visibleOwner(of: sourcePortID).flatMap { owner in
            let snapping = CanvasPointSnapping(
                targets: .init(index: portIndex), excluding: sourcePortID, viewportRadii: style.snapViewportRadii, switchingDistance: max(0, style.snapSwitchingDistance))
            lazy var downstream = Set(Self.reachable(from: owner) { neighbors(of: $0, from: \.sourceNodeID, to: \.targetNodeID) })
            lazy var upstream = Set(Self.reachable(from: owner) { neighbors(of: $0, from: \.targetNodeID, to: \.sourceNodeID) })
            func wouldCycle(_ source: NodeID, _ target: NodeID) -> Bool { source == owner ? upstream.contains(target) : downstream.contains(source) }
            let target = snapping?.target(near: viewportPoint, in: viewport.worldToViewport, retaining: lockedPortID) { portID in
                visibleOwner(of: portID) != nil && (try? connection(from: sourcePortID, to: portID, policy: policy, wouldCycle: wouldCycle).get()) != nil
            }
            return target.flatMap { target in portPlacements[target.key].map { (target.key, $0) } }
        }
    }

    public func rejection(from firstPortID: PortID, to secondPortID: PortID, policy: GraphConnectionPolicy<PortKind> = .standard) -> GraphConnectionRejection? {
        switch validateConnection(from: firstPortID, to: secondPortID, policy: policy) {
        case .success: nil
        case .failure(let reason): reason
        }
    }

    public func rejection(
        near viewportPoint: CGPoint, from sourcePortID: PortID, in viewport: CanvasViewport, policy: GraphConnectionPolicy<PortKind> = .standard,
        radius: CGFloat = GraphStyle.Port.standard.snapViewportRadii.lowerBound
    ) -> GraphConnectionRejection? {
        let nearest = portIndex.nearest(to: viewportPoint.applying(viewport.viewportToWorld), within: radius / viewport.scale) { $0.id != sourcePortID && visibleOwner(of: $0.id) != nil }
        return nearest.flatMap { rejection(from: sourcePortID, to: $0.entry.id, policy: policy) }
    }

    // --- [ARRANGEMENT]

    @discardableResult public mutating func moveNodes(to origins: [NodeID: CGPoint]) -> Bool {
        let moved = origins.compactMap { id, origin in
            nodeStorage[id].flatMap { spec -> GraphNodeSpec<NodeID, PortID, PortKind>? in
                var placed = spec
                placed.frame.origin = origin
                return origin.isFinite && placed != spec ? placed : nil
            }
        }
        moved.forEach { spec in nodeStorage[spec.id] = spec }
        nodeIndex.update(moved.map { ($0.id, $0.frame) })
        place(portGeometry(of: moved))
        return !moved.isEmpty
    }

    public mutating func updateOrAppend(_ nodes: some Sequence<GraphNodeSpec<NodeID, PortID, PortKind>>) {
        let updated = nodeStorage.merging(nodes.lazy.map { ($0.id, $0) }) { _, node in node }
        replace(nodes: updated.values, edges: edgeStorage.values)
    }

    private mutating func replace(nodes: some Collection<GraphNodeSpec<NodeID, PortID, PortKind>>, edges: some Collection<GraphEdgeSpec<EdgeID, NodeID, PortID>>) {
        self = Self(
            nodes: nodes, edges: edges, groups: groupStorage.values, selection: selection, selectedEdges: selectedEdges, pinnedNodes: [], focusedNodeID: focusedNodeID, focusedPortID: focusedPortID,
            layoutDirection: layoutDirection, retaining: self)
    }

    @discardableResult public mutating func remove(nodes: Set<NodeID>, edges: Set<EdgeID> = []) -> Bool {
        let kept = nodeStorage.filter { !nodes.contains($0.key) }
        let connected = edgeStorage.filter { !edges.contains($0.key) }
        let removes = kept.count < nodeStorage.count || connected.count < edgeStorage.count
        replace(nodes: kept.values, edges: connected.values)
        return removes
    }

    public mutating func applyMeasuredPorts(_ placements: [PortID: GraphPortGeometry]) {
        let offsets = placements.compactMap { id, geometry in ownerNodeID(for: id).flatMap(node(for:)).map { node in (id, geometry.offset(by: CGVector(dx: -node.frame.minX, dy: -node.frame.minY))) } }
        applyMeasuredPorts(Dictionary(uniqueKeysWithValues: offsets), in: nil)
    }

    mutating func applyMeasuredPorts(_ offsets: [PortID: GraphPortGeometry], in node: GraphNodeSpec<NodeID, PortID, PortKind>?) {
        let current = node.map { nodeStorage[$0.id]?.hasSamePortLayout(as: $0) == true } ?? true
        let changed = offsets.filter { id, geometry in current && needsMeasurement(geometry, of: id, in: node?.id) }
        portMeasurements.merge(changed) { _, measured in measured }
        let owners = Set(changed.keys.compactMap(ownerNodeID(for:)))
        place(portGeometry(of: owners.compactMap(node(for:))))
    }

    func needsMeasurement(_ geometry: GraphPortGeometry, of portID: PortID, in nodeID: NodeID?) -> Bool {
        geometry.center.isFinite && portMeasurements[portID] != geometry && ownerNodeID(for: portID).map { nodeID == nil || $0 == nodeID } == true
    }

    private func portGeometry(of nodes: some Sequence<GraphNodeSpec<NodeID, PortID, PortKind>>) -> [PortID: GraphPortGeometry] {
        let placements = nodes.lazy.flatMap { spec in
            let origin = CGVector(dx: spec.frame.minX, dy: spec.frame.minY)
            let measured = Dictionary(uniqueKeysWithValues: spec.ports.compactMap { port in portMeasurements[port.id].map { (port.id, $0.offset(by: origin)) } })
            let resolved = GraphPortLayout.resolve(ports: spec.ports, in: spec.frame, layoutDirection: layoutDirection, overrides: measured)
            return resolved.lazy.map { ($0.key, $0.value) }
        }
        return Dictionary(uniqueKeysWithValues: placements)
    }

    private mutating func placePorts() {
        portPlacements = portGeometry(of: nodeStorage.values)
        portIndex = SpatialIndex(points: portPlacements.sorted { lhs, rhs in lhs.key < rhs.key }.map { ($0.key, $0.value.center) })
    }

    private mutating func place(_ ports: [PortID: GraphPortGeometry]) {
        let moved = ports.filter { id, geometry in portPlacements[id] != geometry }
        switch moved.first {
        case .some:
            portPlacements.merge(moved) { _, placed in placed }
            portIndex.update(moved.map { id, geometry in (id: id, bounds: CGRect(origin: geometry.center, size: .zero)) })
        case nil: ()
        }
    }

    public func origins(of nodes: Set<NodeID>, movedBy offset: CGVector) -> [NodeID: CGPoint] {
        Dictionary(uniqueKeysWithValues: nodes.lazy.compactMap { id in nodeStorage[id].map { (id, CGPoint(x: $0.frame.minX + offset.dx, y: $0.frame.minY + offset.dy)) } })
    }

    public func alignmentSnap(
        moving nodeID: NodeID, with members: Set<NodeID> = [], proposedOrigin: CGPoint, in viewport: CanvasViewport, tolerance: CGFloat = GraphStyle.Node.standard.alignmentTolerance
    ) -> CanvasAlignmentSnapResult {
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
            spec.isPinned = pinned
            nodeStorage[id] = spec
            pinnedNodes[contains: id] = pinned
        default: ()
        }
    }

    public mutating func assign(_ nodeIDs: Set<NodeID>, to groupID: UUID) {
        let moving = nodeIDs.compactMap { nodeStorage[$0] }.filter { $0.groupID != groupID }
        switch groupStorage[groupID] {
        case var group? where !moving.isEmpty:
            group.memberNodeIDs.formUnion(moving.lazy.map(\.id))
            groupStorage[groupID] = group
            moving.forEach { spec in
                nodeStorage[spec.id]?.groupID = groupID
                switch spec.groupID {
                case let previous?: groupStorage[previous]?.memberNodeIDs.remove(spec.id)
                case nil: ()
                }
            }
            reconcileSelection()
        default: ()
        }
    }

    @discardableResult public mutating func setCollapsed(_ isCollapsed: Bool, for groupID: UUID) -> Bool {
        switch groupStorage[groupID] {
        case var group? where group.isCollapsed != isCollapsed:
            group.isCollapsed = isCollapsed
            groupStorage[groupID] = group
            reconcileSelection()
            return true
        default: return false
        }
    }

    // --- [SELECTION]

    private mutating func reconcileSelection() {
        setSelection(selection)
        setSelectedEdges(selectedEdges)
        setFocus(node: focusedNodeID, port: focusedPortID)
    }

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

    public mutating func setSelection(_ ids: Set<NodeID>) { selection = ids.filter { visibleNode($0) != nil } }

    public mutating func setSelectedEdges(_ ids: Set<EdgeID>) { selectedEdges = ids.filter { edgeStorage[$0].map(isConcealed) == false } }

    public mutating func setFocus(node: NodeID?, port: PortID? = nil) {
        let owner = port.flatMap(visibleOwner(of:))
        focusedNodeID = (node ?? owner).flatMap(visibleNode)?.id
        focusedPortID = owner != nil && owner == focusedNodeID ? port : nil
    }

    public func nextFocusableNode(from current: NodeID?, direction: Int = 1, wrapping: Bool = true) -> NodeID? {
        let ordered = visibleNodes.sorted { lhs, rhs in (lhs.frame.minY, lhs.frame.minX, lhs.id) < (rhs.frame.minY, rhs.frame.minX, rhs.id) }.map(\.id)
        return Self.focus(in: ordered, from: current, direction: direction, wrapping: wrapping)
    }

    public func nextFocusablePort(from current: PortID?, direction: Int = 1, wrapping: Bool = true) -> PortID? {
        let ordered = portPlacements.filter { visibleOwner(of: $0.key) != nil }.sorted { lhs, rhs in
            (lhs.value.center.y, lhs.value.center.x, lhs.key) < (rhs.value.center.y, rhs.value.center.x, rhs.key)
        }.map(\.key)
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

    func routeRequests(edgeStyle: GraphStyle.Edge) -> GraphRouteRequests<EdgeID> {
        GraphRouteRequests(Dictionary(uniqueKeysWithValues: edgeStorage.values.compactMap { edge in routeRequest(for: edge, edgeStyle: edgeStyle).map { (edge.id, $0) } }))
    }

    func routeRequests(_ settled: GraphRouteRequests<EdgeID>, moving origins: [NodeID: CGPoint], edgeStyle: GraphStyle.Edge) -> GraphRouteRequests<EdgeID> {
        let frames: [CGRect] = origins.flatMap { id, origin in nodeStorage[id].map { [$0.frame, CGRect(origin: origin, size: $0.frame.size)] } ?? [] }
        let affected = Set(frames.flatMap { settled.edges(near: $0) }).union(origins.keys.flatMap { incidentEdgeIDs(for: $0) })
        var requests = settled
        requests.moved = Dictionary(
            uniqueKeysWithValues: affected.lazy.compactMap { id in edgeStorage[id].flatMap { routeRequest(for: $0, edgeStyle: edgeStyle, previewOrigins: origins) }.map { (id, $0) } })
        return requests
    }

    public func routeRequest(for edge: GraphEdgeSpec<EdgeID, NodeID, PortID>, edgeStyle: GraphStyle.Edge = .standard, previewOrigins: [NodeID: CGPoint] = [:]) -> GraphRouteRequest? {
        let sourceGeometry = resolvedPortGeometry(for: edge.sourcePortID, ownedBy: edge.sourceNodeID, previewOrigins: previewOrigins)
        let targetGeometry = resolvedPortGeometry(for: edge.targetPortID, ownedBy: edge.targetNodeID, previewOrigins: previewOrigins)
        switch (sourceGeometry, targetGeometry) {
        case (let from?, let to?) where !isConcealed(edge):
            let obstacles: [CGRect] =
                switch edge.style {
                case .obstacleAware(_, let clearance, let smooth):
                    {
                        let corridor = GraphRouteRequest.corridor(along: [from.center] + edge.relays + [to.center], clearance: clearance, smooth: smooth, edgeStyle: edgeStyle)
                        let nearby = nodeIndex.entries(intersecting: corridor).map(\.id)
                        let cards = groupStorage.values.filter { $0.isCollapsed && $0.memberNodeIDs.isDisjoint(with: [edge.sourceNodeID, edge.targetNodeID]) }.compactMap { groupBounds(for: $0) }
                        let nodes: [CGRect] = chain(nearby, previewOrigins.keys).uniqued().compactMap { id in
                            nodeStorage[id].flatMap { spec in
                                let bounds = CGRect(origin: previewOrigins[id] ?? spec.frame.origin, size: spec.frame.size)
                                return spec.isObstacle && collapsedGroup(of: id) == nil && id != edge.sourceNodeID && id != edge.targetNodeID && corridor.overlaps(bounds) ? bounds : nil
                            }
                        }
                        return cards.filter(corridor.overlaps) + nodes
                    }()
                default: []
                }
            return GraphRouteRequest(
                start: from.center, end: to.center, startEdge: from.edge, endEdge: to.edge, startTangent: from.tangent, endTangent: to.tangent, relays: edge.relays, style: edge.style,
                clearance: edgeStyle.obstacleClearance, obstacles: obstacles, edgeStyle: edgeStyle)
        default: return nil
        }
    }

    private func resolvedPortGeometry(for portID: PortID, ownedBy nodeID: NodeID, previewOrigins: [NodeID: CGPoint]) -> GraphPortGeometry? {
        switch (portPlacements[portID], portOwners[portID]) {
        case (let geometry?, let owner?) where owner.nodeID == nodeID:
            switch (collapsedGroup(of: owner.nodeID).flatMap { groupBounds(for: $0) }, previewOrigins[owner.nodeID], nodeStorage[owner.nodeID]) {
            case (let card?, _, _): return GraphPortLayout.resolve(ports: [owner.port], in: card, layoutDirection: layoutDirection)[portID]
            case (nil, let previewOrigin?, let spec?): return geometry.offset(by: CGVector(dx: previewOrigin.x - spec.frame.minX, dy: previewOrigin.y - spec.frame.minY))
            default: return geometry
            }
        default: return nil
        }
    }
}
