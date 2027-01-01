internal import Algorithms
public import CoreGraphics
internal import Desktop
internal import Encoding
public import Foundation
public import Interface
internal import MemberwiseInit
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphModel<NodeID: Comparable & Hashable & Sendable, PortID: Comparable & Hashable & Sendable, EdgeID: Hashable & Sendable, PortKind: Hashable & Sendable>: Equatable, Sendable {
    private enum Change: Sendable {
        case nodes([NodeID: CGRect])
        case edges(Set<EdgeID>)
        case groups
    }

    private var nodeStorage: OrderedDictionary<NodeID, GraphNodeSpec<NodeID, PortID, PortKind>>
    private var edgeStorage: OrderedDictionary<EdgeID, GraphEdgeSpec<EdgeID, NodeID, PortID>>
    private var incidence: [PortID: Set<EdgeID>]
    private var groupStorage: OrderedDictionary<UUID, GraphGroup<NodeID>>
    private var groupIndex = SpatialIndex<UUID>()
    private let portOwners: [PortID: (nodeID: NodeID, port: GraphPort<PortID, PortKind>, fraction: CGFloat)]
    public private(set) var nodeIndex: SpatialIndex<NodeID>
    public private(set) var portIndex: SpatialIndex<PortID>
    public private(set) var portPlacements: [PortID: GraphPortGeometry]
    private var portMeasurements: [PortID: GraphPortGeometry] = [:]
    public private(set) var selection: Set<NodeID>
    public private(set) var selectedEdges: Set<EdgeID>
    public private(set) var pinnedNodes: Set<NodeID>
    public private(set) var concealedNodeIDs: Set<NodeID> = []
    public private(set) var focusedNodeID: NodeID?
    public private(set) var focusedPortID: PortID?
    public let layoutDirection: LayoutDirection
    private(set) var revision: GraphRevision
    private(set) var layout: GraphRevision
    private(set) var topology: GraphRevision
    private var change: (from: GraphRevision, edit: Change)?
    private(set) var focusableNodes: OrderedSet<NodeID> = []
    private var focusablePorts: OrderedSet<PortID> = []

    public init(
        nodes: [GraphNodeSpec<NodeID, PortID, PortKind>] = [], edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>] = [], groups: [GraphGroup<NodeID>] = [], selection: Set<NodeID> = [],
        selectedEdges: Set<EdgeID> = [], pinnedNodes: Set<NodeID> = [], focusedNodeID: NodeID? = nil, focusedPortID: PortID? = nil, layoutDirection: LayoutDirection = .leftToRight
    ) {
        let uniqueNodes = OrderedDictionary(nodes.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let uniqueGroups = OrderedDictionary(groups.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let owners = Dictionary(uniqueNodes.values.lazy.flatMap { node in node.ports.lazy.map { ($0.id, node.id) } }, uniquingKeysWith: { first, _ in first })
        let memberships = uniqueGroups.values.lazy.flatMap { group in group.memberNodeIDs.lazy.map { ($0, group.id) } }
        let authoredGroups = Dictionary(memberships, uniquingKeysWith: { first, _ in first })
        let nodesByID = uniqueNodes.mapValues { node in
            var resolved = node
            resolved.ports = node.ports.uniqued(on: \.id).filter { owners[$0.id] == node.id }
            resolved.groupID = node.groupID.flatMap { uniqueGroups[$0]?.id } ?? authoredGroups[node.id]
            resolved.isPinned = node.isPinned || pinnedNodes.contains(node.id)
            return resolved
        }
        let membership = Dictionary(grouping: nodesByID.values, by: \.groupID)
        self.nodeStorage = nodesByID
        self.edgeStorage = OrderedDictionary(
            edges.lazy.filter { edge in owners[edge.sourcePortID] == edge.sourceNodeID && owners[edge.targetPortID] == edge.targetNodeID }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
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
        let ports = nodesByID.values.lazy.flatMap { node in GraphPort<PortID, PortKind>.spaced(node.ports).lazy.map { port, fraction in (port.id, (nodeID: node.id, port: port, fraction: fraction)) } }
        self.portOwners = Dictionary(uniqueKeysWithValues: ports)
        self.focusedPortID = focusedPortID
        self.nodeIndex = SpatialIndex(nodesByID.values.map { ($0.id, $0.frame) })
        self.portPlacements = [:]
        self.portIndex = SpatialIndex()
        let initial = GraphRevision()
        (revision, layout, topology) = (initial, initial, initial)
        portPlacements = portGeometry(of: portOwners.keys)
        portIndex = SpatialIndex(points: portPlacements.sorted { lhs, rhs in lhs.key < rhs.key }.map { ($0.key, $0.value.center) })
        arrange()
    }

    public var nodes: [GraphNodeSpec<NodeID, PortID, PortKind>] { Array(nodeStorage.values) }
    public var edges: [GraphEdgeSpec<EdgeID, NodeID, PortID>] { Array(edgeStorage.values) }
    public var groups: [GraphGroup<NodeID>] { Array(groupStorage.values) }

    public var contentBounds: CGRect? {
        let frames = nodeIndex.entries.lazy.filter { !concealedNodeIDs.contains($0.id) }
        let visible = concealedNodeIDs.isEmpty ? nodeIndex.contentBounds ?? .null : frames.reduce(CGRect.null) { bounds, entry in bounds.union(entry.bounds) }
        let bounds = visible.union(groupIndex.contentBounds ?? .null)
        return bounds.isNull ? nil : bounds
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        let isSameContent = lhs.revision === rhs.revision || lhs.nodeStorage == rhs.nodeStorage && lhs.edgeStorage == rhs.edgeStorage && lhs.groupStorage == rhs.groupStorage
        let isSameSelection = lhs.selectionAndFocus == rhs.selectionAndFocus
        return isSameContent && isSameSelection && lhs.pinnedNodes == rhs.pinnedNodes && lhs.layoutDirection == rhs.layoutDirection && lhs.portMeasurements == rhs.portMeasurements
    }

    // --- [LOOKUPS]

    public func node(for id: NodeID) -> GraphNodeSpec<NodeID, PortID, PortKind>? { nodeStorage[id] }
    public func edge(for id: EdgeID) -> GraphEdgeSpec<EdgeID, NodeID, PortID>? { edgeStorage[id] }
    public func ownerNodeID(for portID: PortID) -> NodeID? { portOwners[portID]?.nodeID }
    public func port(for portID: PortID) -> GraphPort<PortID, PortKind>? { portOwners[portID]?.port }

    public func edgeCount(for portID: PortID) -> Int { incidence[portID]?.count ?? 0 }
    public func incidentEdgeIDs(for nodeID: NodeID) -> [EdgeID] { ordered(Set(incidentEdges(of: CollectionOfOne(nodeID)))) }

    private func incidentEdges(of nodes: some Sequence<NodeID>) -> some Sequence<EdgeID> {
        let cards = nodes.lazy.compactMap(node(for:))
        let ports = cards.map(\.ports).joined()
        return incidentEdges(at: ports.lazy.map(\.id))
    }

    private func incidentEdges(at ports: some Sequence<PortID>) -> some Sequence<EdgeID> { ports.lazy.compactMap { id -> Set<EdgeID>? in incidence[id] }.joined() }

    public func groupBounds(for group: GraphGroup<NodeID>, moving origins: [NodeID: CGPoint] = [:]) -> CGRect? {
        switch groupStorage[group.id] {
        case group? where group.memberNodeIDs.isDisjoint(with: origins.keys): groupIndex.bounds(for: group.id)
        default: group.enclosing(group.memberNodeIDs.lazy.compactMap { nodeStorage[$0]?.frame(moving: origins) })
        }
    }

    func movingGroups(of members: Set<NodeID>) -> (CGVector) -> [UUID: CGRect] {
        let groups = Set(members.compactMap { nodeStorage[$0]?.groupID }).compactMap { groupStorage[$0] }
        let parts = groups.map { group in
            let (fixed, moving) = group.memberNodeIDs.partitioned(by: members.contains)
            func bounds(_ ids: [NodeID]) -> CGRect { ids.reduce(.null) { rect, id in rect.union(nodeStorage[id]?.frame ?? .null) } }
            return (group, bounds(fixed), bounds(moving))
        }
        return { offset in Dictionary(uniqueKeysWithValues: parts.compactMap { group, fixed, moving in group.enclosing([fixed, moving.offsetBy(dx: offset.dx, dy: offset.dy)]).map { (group.id, $0) } })
        }
    }

    func visibleGroups(in world: CGRect, moving frames: [UUID: CGRect]) -> [(group: GraphGroup<NodeID>, bounds: CGRect)] {
        let visible = groupIndex.ids(intersecting: world).union(frames.keys)
        let indices = visible.compactMap { groupStorage.index(forKey: $0) }.sorted()
        return indices.compactMap { index -> (GraphGroup<NodeID>, CGRect)? in
            let group = groupStorage.values[index]
            let bounds = frames[group.id] ?? groupIndex.bounds(for: group.id)
            return bounds.flatMap { $0.intersects(world) ? (group, $0) : nil }
        }
    }

    public func visibleNodeIDs(in region: CanvasRegion, margin: CGFloat = GraphStyle().visibilityMargin, including held: Set<NodeID> = []) -> [NodeID] {
        let retained = pinnedNodes.union(selection).union(focusedNodeID.map { [$0] } ?? []).union(held).filter { nodeIndex.bounds(for: $0) != nil }
        let candidates = retained.union(region.entries(in: nodeIndex, margin: margin).lazy.map(\.id))
        return candidates.compactMap { id in concealedNodeIDs.contains(id) ? nil : nodeStorage.index(forKey: id) }.sorted().map { nodeStorage.keys[$0] }
    }

    func visibleNode(_ id: NodeID) -> GraphNodeSpec<NodeID, PortID, PortKind>? { concealedNodeIDs.contains(id) ? nil : nodeStorage[id] }
    func visibleOwner(of portID: PortID) -> NodeID? { ownerNodeID(for: portID).flatMap(visibleNode)?.id }

    func nodes(touching marquee: CGRect, in viewport: CanvasViewport) -> Set<NodeID> {
        let world = marquee.applying(viewport.viewportToWorld)
        return nodeIndex.ids(intersecting: world) { entry in visibleNode(entry.id) != nil && entry.bounds.intersects(world) && entry.bounds.applying(viewport.worldToViewport).intersects(marquee) }
    }

    func visibleEdgeIDs(in region: CanvasRegion, requests: GraphRouteRequests<EdgeID>, margin: CGFloat, outcome: (EdgeID, GraphRouteRequest) -> Result<GraphEdgeRoute, GraphRouteFailure>?) -> [EdgeID]
    {
        let world = region.world(margin: margin)
        let drawn = requests.edges(near: world).filter { id in
            requests[id].map { request in
                switch outcome(id, request) {
                case .success(let route)?: world.overlaps(route.boundingBox)
                case .failure?: world.overlaps(request.extent)
                case nil: requests.moved[id].map { world.overlaps($0.reach) } ?? true
                }
            } == true
        }
        return world.isNull ? [] : ordered(selectedEdges.union(drawn))
    }

    private func ordered(_ edges: Set<EdgeID>) -> [EdgeID] { edges.compactMap { edgeStorage.index(forKey: $0) }.sorted().map { edgeStorage.keys[$0] } }
    private func collapsedGroup(of nodeID: NodeID) -> GraphGroup<NodeID>? { nodeStorage[nodeID]?.groupID.flatMap { groupStorage[$0] }.flatMap { $0.isCollapsed ? $0 : nil } }
    private func isConcealed(_ edge: GraphEdgeSpec<EdgeID, NodeID, PortID>) -> Bool { collapsedGroup(of: edge.sourceNodeID)?.memberNodeIDs.contains(edge.targetNodeID) == true }

    // --- [CONNECTIONS]

    public func validateConnection(
        from firstPortID: PortID, to secondPortID: PortID, policy: GraphConnectionPolicy<PortKind> = .init()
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

    private func neighbors(of nodeID: NodeID, from near: KeyPath<GraphEdgeSpec<EdgeID, NodeID, PortID>, NodeID>, to far: KeyPath<GraphEdgeSpec<EdgeID, NodeID, PortID>, NodeID>) -> [NodeID] {
        let edges = incidentEdges(of: CollectionOfOne(nodeID)).lazy.compactMap(edge(for:))
        return edges.compactMap { edge in edge[keyPath: near] == nodeID ? edge[keyPath: far] : nil }
    }

    @discardableResult public mutating func connect(
        id: EdgeID, from firstPortID: PortID, to secondPortID: PortID, style: GraphEdgeStyle = .obstacleAware(), relays: [CGPoint] = [], policy: GraphConnectionPolicy<PortKind> = .init()
    ) -> Result<GraphEdgeSpec<EdgeID, NodeID, PortID>, GraphConnectionRejection> {
        let connection = edgeStorage[id] == nil ? validateConnection(from: firstPortID, to: secondPortID, policy: policy) : .failure(.duplicateEdgeID)
        return connection.map { endpoints in
            let edge = GraphEdgeSpec(
                id: id, sourceNodeID: endpoints.sourceNode, sourcePortID: endpoints.sourcePort, targetNodeID: endpoints.targetNode, targetPortID: endpoints.targetPort, relays: relays, style: style)
            edgeStorage[id] = edge
            revise(.edges([id]))
            topology = revision
            incidence[edge.sourcePortID, default: []].insert(id)
            incidence[edge.targetPortID, default: []].insert(id)
            return edge
        }
    }

    @discardableResult public mutating func reroute(_ edgeID: EdgeID, style: GraphEdgeStyle? = nil, relays: [CGPoint]? = nil) -> Bool {
        let points = relays?.filter(\.isFinite)
        switch edgeStorage[edgeID] {
        case var edge? where (style ?? edge.style) != edge.style || (points ?? edge.relays) != edge.relays:
            edge.style = style ?? edge.style
            edge.relays = points ?? edge.relays
            edgeStorage[edgeID] = edge
            revise(.edges([edgeID]))
            return true
        default: return false
        }
    }

    @discardableResult public mutating func detach(edgeID: EdgeID) -> Bool { detach(CollectionOfOne(edgeID)) > 0 }
    @discardableResult public mutating func detachAll(for portID: PortID) -> Int { detach(incidence[portID] ?? []) }

    @discardableResult public mutating func detach(_ edges: some Sequence<EdgeID>) -> Int {
        let matching = Set(edges.filter { edgeStorage[$0] != nil })
        matching.compactMap(edge(for:)).forEach { edge in
            incidence[edge.sourcePortID]?.remove(edge.id)
            incidence[edge.targetPortID]?.remove(edge.id)
        }
        edgeStorage.removeAll { matching.contains($0.key) }
        selectedEdges.subtract(matching)
        revise(matching.isEmpty ? nil : .edges(matching))
        topology = matching.isEmpty ? topology : revision
        return matching.count
    }

    public func snapPort(
        near viewportPoint: CGPoint, from sourcePortID: PortID, in viewport: CanvasViewport, retaining lockedPortID: PortID? = nil, policy: GraphConnectionPolicy<PortKind> = .init(),
        style: GraphStyle.Port = .init(), where isShown: @escaping (PortID) -> Bool = { _ in true }
    ) -> (portID: PortID, geometry: GraphPortGeometry)? {
        visibleOwner(of: sourcePortID).flatMap { owner in
            let hit = candidate(near: viewportPoint, from: sourcePortID, in: viewport, retaining: lockedPortID, policy: policy, style: style, wouldCycle: cycles(from: owner), where: isShown)
            return hit.flatMap { hit in hit.reason == nil ? portPlacements[hit.id].map { (hit.id, $0) } : nil }
        }
    }

    func cycles(from owner: NodeID) -> (NodeID, NodeID) -> Bool {
        lazy var downstream = Set(Self.reachable(from: owner) { neighbors(of: $0, from: \.sourceNodeID, to: \.targetNodeID) })
        lazy var upstream = Set(Self.reachable(from: owner) { neighbors(of: $0, from: \.targetNodeID, to: \.sourceNodeID) })
        return { source, target in source == owner ? upstream.contains(target) : downstream.contains(source) }
    }

    func candidate(
        near point: CGPoint, from source: PortID, in viewport: CanvasViewport, retaining locked: PortID?, policy: GraphConnectionPolicy<PortKind>, style: GraphStyle.Port,
        wouldCycle: (NodeID, NodeID) -> Bool, where isShown: (PortID) -> Bool
    ) -> (id: PortID, reason: GraphConnectionRejection?)? {
        let snapping = CanvasPointSnapping(targets: portIndex, excluding: source, viewportRadii: style.snapViewportRadii, switchingDistance: max(0, style.snapSwitchingDistance))
        let transform = viewport.worldToViewport
        var denied: (id: PortID, reason: GraphConnectionRejection, distance: CGFloat)?
        let target = snapping?.target(near: point, in: transform, retaining: locked) { id in
            switch portPlacements[id] {
            case let port? where visibleOwner(of: id) != nil && isShown(id):
                switch connection(from: source, to: id, policy: policy, wouldCycle: wouldCycle) {
                case .success: return true
                case .failure(let reason):
                    let location = port.center.applying(transform)
                    let distance = hypot(location.x - point.x, location.y - point.y)
                    let closer = denied.map { (distance, id) < ($0.distance, $0.id) } ?? true
                    denied = distance <= style.snapViewportRadii.lowerBound && closer ? (id, reason, distance) : denied
                    return false
                }
            default: return false
            }
        }
        return switch target {
        case let target?: (target.key, nil)
        case nil: denied.map { ($0.id, $0.reason) }
        }
    }

    public func rejection(from firstPortID: PortID, to secondPortID: PortID, policy: GraphConnectionPolicy<PortKind> = .init()) -> GraphConnectionRejection? {
        validateConnection(from: firstPortID, to: secondPortID, policy: policy).failure
    }

    public func rejection(
        near viewportPoint: CGPoint, from sourcePortID: PortID, in viewport: CanvasViewport, policy: GraphConnectionPolicy<PortKind> = .init(),
        radius: CGFloat = GraphStyle.Port().snapViewportRadii.lowerBound, where isShown: (PortID) -> Bool = { _ in true }
    ) -> GraphConnectionRejection? {
        let nearest = portIndex.nearest(to: viewportPoint.applying(viewport.viewportToWorld), within: radius / viewport.scale) { entry in
            entry.id != sourcePortID && visibleOwner(of: entry.id) != nil && isShown(entry.id)
        }
        return nearest.flatMap { rejection(from: sourcePortID, to: $0.entry.id, policy: policy) }
    }

    // --- [ARRANGEMENT]

    @discardableResult public mutating func moveNodes(to origins: [NodeID: CGPoint]) -> Bool {
        let moved = origins.compactMap { id, origin -> GraphNodeSpec<NodeID, PortID, PortKind>? in
            switch nodeStorage[id] {
            case var node? where origin.isFinite && node.frame.origin != origin:
                node.frame.origin = origin
                return node
            default: return nil
            }
        }
        let previous = Dictionary(uniqueKeysWithValues: moved.compactMap { node in nodeStorage[node.id].map { ($0.id, $0.frame) } })
        nodeStorage.merge(moved.lazy.map { ($0.id, $0) }) { _, next in next }
        nodeIndex.update(moved.map { ($0.id, $0.frame) })
        let groups = Set(moved.compactMap(\.groupID))
        groupIndex.update(groups.compactMap { id in groupStorage[id].map { (id: id, bounds: bounds(of: $0)) } })
        focusableNodes = Self.readingOrder(of: focusableNodes, moving: moved.map(\.id)) { [nodeStorage] id in nodeStorage[id]?.frame.origin }
        let ports = moved.lazy.map(\.ports).joined().lazy.map(\.id)
        place(portGeometry(of: ports))
        let edit: Change = concealedNodeIDs.isDisjoint(with: previous.keys) ? .nodes(previous) : .groups
        revise(moved.isEmpty ? nil : edit)
        return !moved.isEmpty
    }

    private static func readingOrder<ID: Comparable & Hashable>(of order: OrderedSet<ID>, moving ids: some Sequence<ID>, at place: @escaping (ID) -> CGPoint?) -> OrderedSet<ID> {
        let moved = order.intersection(ids)
        let precedes = { (lhs: ID, rhs: ID) in
            let (first, second) = (place(lhs) ?? .zero, place(rhs) ?? .zero)
            return (first.y, first.x, lhs) < (second.y, second.x, rhs)
        }
        return moved.isEmpty ? order : OrderedSet(uncheckedUniqueElements: order.subtracting(moved).elements.merged(with: moved.elements.sorted(by: precedes), by: precedes))
    }

    public mutating func updateOrAppend(_ nodes: some Sequence<GraphNodeSpec<NodeID, PortID, PortKind>>) {
        let supplied = OrderedDictionary(nodes.lazy.map { ($0.id, $0) }) { _, last in last }
        let changes = supplied.filter { id, node in nodeStorage[id] != node }
        let structural = changes.first { id, node in
            var previous = nodeStorage[id]
            previous?.frame.origin = node.frame.origin
            return previous != node
        }
        switch structural {
        case .some: self = replacing(nodes: nodeStorage.merging(changes) { _, node in node }.values)
        case nil: moveNodes(to: Dictionary(uniqueKeysWithValues: changes.values.lazy.map { ($0.id, $0.frame.origin) }))
        }
    }

    private func replacing(nodes: some Collection<GraphNodeSpec<NodeID, PortID, PortKind>>) -> Self {
        let vacated = groups.map { group in
            var vacated = group
            vacated.memberNodeIDs = []
            return vacated
        }
        var next = Self(
            nodes: Array(nodes), edges: edges, groups: vacated, selection: selection, selectedEdges: selectedEdges, focusedNodeID: focusedNodeID, focusedPortID: focusedPortID,
            layoutDirection: layoutDirection)
        let owners = Set(portMeasurements.keys.compactMap(ownerNodeID(for:)))
        let unchanged = owners.compactMap(node(for:)).filter { next.node(for: $0.id)?.hasSamePortLayout(as: $0) == true }
        next.portMeasurements = measurements(of: unchanged.lazy.map(\.ports).joined())
        next.place(next.portGeometry(of: next.portMeasurements.keys))
        return next
    }

    @discardableResult public mutating func remove(nodes: Set<NodeID>, edges: Set<EdgeID> = []) -> Bool {
        let detached = !edges.isEmpty && detach(edges) > 0
        let removes = nodes.contains { nodeStorage[$0] != nil }
        self = removes ? replacing(nodes: nodeStorage.values.filter { !nodes.contains($0.id) }) : self
        return removes || detached
    }

    public mutating func applyMeasuredPorts(_ placements: [PortID: GraphPortGeometry]) {
        let offsets = placements.compactMapKeyedValues { id, geometry in
            ownerNodeID(for: id).flatMap(node(for:)).map { node in geometry.offset(by: CGVector(dx: -node.frame.minX, dy: -node.frame.minY)) }
        }
        self = measuring(offsets.filter { $0.value.center.isFinite }, replacing: [])
    }

    private func measurements(of ports: some Sequence<GraphPort<PortID, PortKind>>) -> [PortID: GraphPortGeometry] {
        Dictionary(uniqueKeysWithValues: ports.lazy.compactMap { port in portMeasurements[port.id].map { (port.id, $0) } })
    }

    func measured(_ offsets: [PortID: GraphPortGeometry], of node: GraphNodeSpec<NodeID, PortID, PortKind>, within tolerance: CGFloat) -> Self? {
        let held = measurements(of: node.ports)
        let next = offsets.filter { id, offset in offset.center.isFinite && ownerNodeID(for: id) == node.id }.mapKeyedValues { id, offset in
            held[id].flatMap { $0.matches(offset, within: tolerance) ? $0 : nil } ?? offset
        }
        return nodeStorage[node.id]?.hasSamePortLayout(as: node) == true && next != held ? measuring(next, replacing: held.keys) : nil
    }

    private func measuring(_ offsets: [PortID: GraphPortGeometry], replacing held: some Collection<PortID>) -> Self {
        let removed = held.filter { offsets[$0] == nil }
        let changed = offsets.filter { portMeasurements[$0.key] != $0.value }
        var measured = self
        removed.forEach { measured.portMeasurements[$0] = nil }
        measured.portMeasurements.merge(changed) { _, latest in latest }
        let moved = measured.place(measured.portGeometry(of: chain(removed, changed.keys)))
        let edit: Change? = moved.isEmpty ? nil : .edges(Set(incidentEdges(at: moved)))
        measured.revise(edit)
        return measured
    }

    private func portGeometry(of ids: some Sequence<PortID>) -> [PortID: GraphPortGeometry] {
        let owners = ids.lazy.compactMap { portOwners[$0] }
        let placements = owners.compactMap { owner -> (PortID, GraphPortGeometry)? in
            nodeStorage[owner.nodeID].map { spec in
                let measured = portMeasurements[owner.port.id]?.offset(by: CGVector(dx: spec.frame.minX, dy: spec.frame.minY))
                return (owner.port.id, owner.port.geometry(in: spec.frame, layoutDirection: layoutDirection, fraction: owner.fraction, measurement: measured))
            }
        }
        return Dictionary(uniqueKeysWithValues: placements)
    }

    private func bounds(of group: GraphGroup<NodeID>) -> CGRect { group.enclosing(group.memberNodeIDs.lazy.compactMap { nodeStorage[$0]?.frame }) ?? .null }

    private mutating func arrange() {
        groupIndex = SpatialIndex(groupStorage.values.map { (id: $0.id, bounds: bounds(of: $0)) })
        let collapsed = groupStorage.values.lazy.filter(\.isCollapsed)
        concealedNodeIDs = Set(collapsed.map(\.memberNodeIDs).joined())
        selectionAndFocus = (selection, selectedEdges, focusedNodeID, focusedPortID)
        let (nodes, ports) = (nodeStorage.keys.filter { visibleNode($0) != nil }, portPlacements.keys.filter { visibleOwner(of: $0) != nil })
        focusableNodes = Self.readingOrder(of: OrderedSet(nodes), moving: nodes) { [nodeStorage] id in nodeStorage[id]?.frame.origin }
        focusablePorts = Self.readingOrder(of: OrderedSet(ports), moving: ports) { [portPlacements] id in portPlacements[id]?.center }
    }

    @discardableResult private mutating func place(_ ports: [PortID: GraphPortGeometry]) -> some Collection<PortID> {
        let moved = ports.filter { id, geometry in portPlacements[id] != geometry }
        portPlacements.merge(moved) { _, placed in placed }
        portIndex.update(moved.map { id, geometry in (id: id, bounds: CGRect(origin: geometry.center, size: .zero)) })
        focusablePorts = Self.readingOrder(of: focusablePorts, moving: moved.keys) { [portPlacements] id in portPlacements[id]?.center }
        return moved.keys
    }

    public func origins(of nodes: Set<NodeID>, movedBy offset: CGVector) -> [NodeID: CGPoint] {
        Dictionary(uniqueKeysWithValues: nodes.lazy.compactMap { id in nodeStorage[id].map { (id, CGPoint(x: $0.frame.minX + offset.dx, y: $0.frame.minY + offset.dy)) } })
    }

    public func alignmentSnap(
        moving nodeID: NodeID, with members: Set<NodeID> = [], proposedOrigin: CGPoint, in viewport: CanvasViewport, tolerance: CGFloat = GraphStyle.Node().alignmentTolerance,
        searchMargin: CGFloat = GraphStyle.Node().alignmentSearchMargin
    ) -> CanvasAlignmentSnapResult {
        nodeStorage[nodeID].map { spec in
            let snapping = CanvasAlignmentSnapping(index: nodeIndex, viewportTolerance: tolerance)
            return snapping.snap(moving: CGRect(origin: proposedOrigin, size: spec.frame.size), excluding: concealedNodeIDs.union(members).union([nodeID]), in: viewport, searchMargin: searchMargin)
        } ?? CanvasAlignmentSnapResult(origin: proposedOrigin)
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
        let moving = nodeIDs.compactMap(node(for:)).filter { $0.groupID != groupID }
        switch groupStorage[groupID] {
        case var group? where !moving.isEmpty:
            group.memberNodeIDs.formUnion(moving.lazy.map(\.id))
            groupStorage[groupID] = group
            moving.forEach { nodeStorage[$0.id]?.groupID = groupID }
            let previous = moving.lazy.compactMap { spec in spec.groupID.map { ($0, spec.id) } }
            previous.forEach { group, id in groupStorage[group]?.memberNodeIDs.remove(id) }
            revise(.groups)
            arrange()
        default: ()
        }
    }

    @discardableResult public mutating func setCollapsed(_ isCollapsed: Bool, for groupID: UUID) -> Bool {
        switch groupStorage[groupID] {
        case var group? where group.isCollapsed != isCollapsed:
            group.isCollapsed = isCollapsed
            groupStorage[groupID] = group
            revise(.groups)
            arrange()
            return true
        default: return false
        }
    }

    // --- [SELECTION]

    var selectionAndFocus: (nodes: Set<NodeID>, edges: Set<EdgeID>, node: NodeID?, port: PortID?) {
        get { (selection, selectedEdges, focusedNodeID, focusedPortID) }
        set {
            setSelection(newValue.nodes)
            setSelectedEdges(newValue.edges)
            setFocus(node: newValue.node, port: newValue.port)
        }
    }

    public mutating func select(_ id: NodeID, modifiers: EventModifiers = []) {
        setSelection(selection.selecting([id], modifiers: modifiers))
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
        Self.focus(in: focusableNodes, from: current, direction: direction, wrapping: wrapping)
    }

    public func nextFocusablePort(from current: PortID?, direction: Int = 1, wrapping: Bool = true) -> PortID? {
        Self.focus(in: focusablePorts, from: current, direction: direction, wrapping: wrapping)
    }

    private static func focus<ID: Hashable>(in order: OrderedSet<ID>, from current: ID?, direction: Int, wrapping: Bool) -> ID? {
        let next = RovingFocus.step(in: order, current: current, offset: direction >= 0 ? 1 : -1, boundary: wrapping ? .wrap : .clamp)
        return next == current && !wrapping ? nil : next
    }

    // --- [ROUTING]

    private mutating func revise(_ edit: Change?) {
        switch edit {
        case let edit?:
            change = (revision, edit)
            revision = GraphRevision()
            layout =
                switch edit {
                case .nodes, .groups: revision
                case .edges: layout
                }
        case nil: ()
        }
    }

    public func routeRequest(for edge: GraphEdgeSpec<EdgeID, NodeID, PortID>, edgeStyle: GraphStyle.Edge = .standard, previewOrigins: [NodeID: CGPoint] = [:]) -> GraphRouteRequest? {
        let sourceGeometry = resolvedPortGeometry(for: edge.sourcePortID, ownedBy: edge.sourceNodeID, previewOrigins: previewOrigins)
        let targetGeometry = resolvedPortGeometry(for: edge.targetPortID, ownedBy: edge.targetNodeID, previewOrigins: previewOrigins)
        switch (sourceGeometry, targetGeometry) {
        case (let from?, let to?) where !isConcealed(edge):
            let obstacles: [CGRect]
            switch edge.style {
            case .obstacleAware(_, let clearance, let smooth):
                let extent = GraphRouteRequest.bounds(of: chain([from.center, to.center], edge.relays))
                let corridor = GraphRouteRequest.corridor(around: extent, clearance: clearance, smooth: smooth, edgeStyle: edgeStyle)
                let nearby = nodeIndex.entries(intersecting: corridor).map(\.id)
                let cards = groupIndex.entries(intersecting: corridor).compactMap { entry -> CGRect? in
                    switch groupStorage[entry.id] {
                    case let group? where group.isCollapsed && group.memberNodeIDs.isDisjoint(with: [edge.sourceNodeID, edge.targetNodeID]): entry.bounds
                    default: nil
                    }
                }
                let nodes: [CGRect] = chain(nearby, previewOrigins.keys).uniqued().compactMap { id in
                    nodeStorage[id].flatMap { spec in
                        let bounds = spec.frame(moving: previewOrigins)
                        return spec.isObstacle && !concealedNodeIDs.contains(id) && id != edge.sourceNodeID && id != edge.targetNodeID && corridor.overlaps(bounds) ? bounds : nil
                    }
                }
                obstacles = cards + nodes
            default: obstacles = []
            }
            return GraphRouteRequest(from: from, to: to, relays: edge.relays, style: edge.style, clearance: edgeStyle.obstacleClearance, obstacles: obstacles, edgeStyle: edgeStyle)
        default: return nil
        }
    }

    func routeRequests(edgeStyle: GraphStyle.Edge, since previous: (revision: GraphRevision, requests: GraphRouteRequests<EdgeID>)? = nil) -> GraphRouteRequests<EdgeID> {
        switch (previous, change) {
        case (let held?, _) where held.revision === revision: return held.requests.atRest
        case (let held?, let change?) where change.from === held.revision:
            let affected: Set<EdgeID> =
                switch change.edit {
                case .edges(let ids): ids
                case .nodes(let frames): affectedEdges(in: held.requests.atRest, moving: frames.keys, from: { frames[$0] }, to: { nodeStorage[$0]?.frame })
                case .groups: Set(edgeStorage.keys)
                }
            return held.requests.updating(affected) { id in edgeStorage[id].flatMap { routeRequest(for: $0, edgeStyle: edgeStyle) } }
        default: return GraphRouteRequests(Dictionary(uniqueKeysWithValues: edgeStorage.values.compactMap { edge in routeRequest(for: edge, edgeStyle: edgeStyle).map { (edge.id, $0) } }))
        }
    }

    func routeRequests(_ settled: GraphRouteRequests<EdgeID>, moving origins: [NodeID: CGPoint], edgeStyle: GraphStyle.Edge) -> GraphRouteRequests<EdgeID> {
        let affected = affectedEdges(in: settled, moving: origins.keys, from: { nodeStorage[$0]?.frame }, to: { nodeStorage[$0]?.frame(moving: origins) })
        var requests = settled
        requests.moved = Dictionary(
            uniqueKeysWithValues: affected.lazy.compactMap { id in
                edgeStorage[id].flatMap { routeRequest(for: $0, edgeStyle: edgeStyle, previewOrigins: origins) }.flatMap { $0 == settled[id] ? nil : (id, $0) }
            })
        return requests
    }

    private func affectedEdges(in settled: GraphRouteRequests<EdgeID>, moving ids: some Collection<NodeID>, from before: (NodeID) -> CGRect?, to after: (NodeID) -> CGRect?) -> Set<EdgeID> {
        let obstacles = ids.filter { nodeStorage[$0]?.isObstacle == true }
        let frames = obstacles.flatMap { [before($0), after($0)].compacted() }
        let nearby = frames.flatMap { settled.edges(near: $0) }
        let routed = nearby.filter { id in
            switch edgeStorage[id]?.style {
            case .obstacleAware?: true
            default: false
            }
        }
        return Set(chain(incidentEdges(of: ids), routed))
    }

    func resolvedPortGeometry(for portID: PortID, ownedBy nodeID: NodeID, previewOrigins: [NodeID: CGPoint]) -> GraphPortGeometry? {
        switch (portPlacements[portID], portOwners[portID]) {
        case (let geometry?, let owner?) where owner.nodeID == nodeID:
            let card = collapsedGroup(of: nodeID).flatMap { groupBounds(for: $0) }
            let docked = card.map { owner.port.geometry(in: $0, layoutDirection: layoutDirection) }
            return docked ?? nodeStorage[nodeID].map { spec in geometry.carried(from: spec.frame, to: spec.frame(moving: previewOrigins)) }
        default: return nil
        }
    }
}

public enum GraphConnectionRejection: Error, Hashable, Sendable {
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

    func frame(moving origins: [NodeID: CGPoint]) -> CGRect { CGRect(origin: origins[id] ?? frame.origin, size: frame.size) }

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

    fileprivate func enclosing(_ frames: some Sequence<CGRect>) -> CGRect? {
        let bounds = frames.reduce(CGRect.null) { rect, frame in rect.union(frame) }
        return (bounds.isNull ? nil : bounds.insetBy(dx: -padding, dy: -padding)).map { open in isCollapsed ? CGRect(origin: open.origin, size: collapsedSize) : open }
    }
}

final class GraphRevision: Sendable {}
