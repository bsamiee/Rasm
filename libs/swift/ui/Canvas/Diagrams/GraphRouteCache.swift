internal import CoreGraphics
internal import Encoding
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct GraphRouteCache<EdgeID: Hashable & Sendable>: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let request: GraphRouteRequest
        let outcome: Result<GraphEdgeRoute, GraphRouteFailure>
    }

    private var entries: [EdgeID: Entry] = [:]

    public init() {}

    public var count: Int { entries.count }

    public func outcome(for edgeID: EdgeID, request: GraphRouteRequest? = nil) -> Result<GraphEdgeRoute, GraphRouteFailure>? {
        entries[edgeID].flatMap { entry in request == nil || entry.request == request ? entry.outcome : nil }
    }

    private func route(for edgeID: EdgeID) -> GraphEdgeRoute? { outcome(for: edgeID)?.success }

    public mutating func resolve(edgeID: EdgeID, request: GraphRouteRequest) -> Result<GraphEdgeRoute, GraphRouteFailure> {
        switch entries[edgeID] {
        case let held? where held.request == request: return held.outcome
        case let previous:
            let answer = request.route(previous: previous?.outcome.success)
            entries[edgeID] = Task.isCancelled ? previous : Entry(request: request, outcome: answer)
            return answer
        }
    }

    public mutating func invalidate(_ edgeIDs: some Sequence<EdgeID>) { edgeIDs.forEach { id in entries[id] = nil } }

    public mutating func prune(keeping activeIDs: some Sequence<EdgeID>) {
        let active = Set(activeIDs)
        entries = entries.filter { active.contains($0.key) }
    }

    @concurrent func resolving(_ requests: GraphRouteRequests<EdgeID>, previous: Self? = nil) async -> Self {
        let unanswered = requests.pending.lazy.prefix { _ in !Task.isCancelled }.filter { id, request in
            outcome(for: id, request: request) == nil && previous?.outcome(for: id, request: request) == nil
        }
        let completed = unanswered.compactMap { id, request in
            request.route(previous: route(for: id) ?? previous?.route(for: id)) { Task.isCancelled }.map { outcome in (id, Entry(request: request, outcome: outcome)) }
        }
        var found = Self()
        found.entries = Dictionary(uniqueKeysWithValues: completed)
        return found
    }

    mutating func add(_ found: Self, for requests: GraphRouteRequests<EdgeID>) {
        let pending = requests.pending
        let current = found.entries.lazy.compactMap { id, entry in pending[id] == entry.request ? (id, entry) : nil }
        entries.merge(current) { held, resolved in held.request == resolved.request ? held : resolved }
    }
}

struct GraphRouteRequests<EdgeID: Hashable & Sendable>: Equatable, Sendable {
    private final class Settled: Sendable {
        let requests: [EdgeID: GraphRouteRequest]
        let reach: SpatialIndex<EdgeID>

        init(_ requests: [EdgeID: GraphRouteRequest]) {
            self.requests = requests
            reach = SpatialIndex(requests.map { id, request in (id: id, bounds: request.reach) })
        }
    }

    private let settled: Settled
    var moved: [EdgeID: GraphRouteRequest] = [:]

    init(_ requests: [EdgeID: GraphRouteRequest]) { settled = Settled(requests) }

    var atRest: Self {
        var settled = self
        settled.moved = [:]
        return settled
    }

    var pending: [EdgeID: GraphRouteRequest] { moved.isEmpty ? settled.requests : moved }

    subscript(id: EdgeID) -> GraphRouteRequest? { moved[id] ?? settled.requests[id] }

    func edges(near rect: CGRect) -> Set<EdgeID> { rect.isNull ? [] : settled.reach.ids(intersecting: rect).union(moved.keys) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.settled === rhs.settled && lhs.moved == rhs.moved }
}

@MainActor struct GraphRouteSearch<EdgeID: Hashable & Sendable>: DynamicProperty {
    @State private var live: GraphRouteRequests<EdgeID>?
    @State private var settled = GraphRouteCache<EdgeID>()
    @State private var moved = GraphRouteCache<EdgeID>()

    func outcome(for id: EdgeID, request: GraphRouteRequest) -> Result<GraphEdgeRoute, GraphRouteFailure>? { moved.outcome(for: id, request: request) ?? settled.outcome(for: id, request: request) }

    func update(_ requests: GraphRouteRequests<EdgeID>) {
        switch live?.atRest {
        case requests.atRest: moved.prune(keeping: requests.moved.keys)
        default:
            settled.add(moved, for: requests.atRest)
            settled.prune(keeping: requests.atRest.pending.keys)
            moved = .init()
        }
        live = requests
    }

    func settle(_ requests: GraphRouteRequests<EdgeID>) async {
        let found = await settled.resolving(requests.atRest)
        settled.add(found, for: live?.atRest ?? requests.atRest)
    }

    func follow(_ requests: GraphRouteRequests<EdgeID>) async {
        let found = await requests.moved.isEmpty ? .init() : moved.resolving(requests, previous: settled)
        switch live {
        case let current? where !current.moved.isEmpty: moved.add(found, for: current)
        case .some, nil: ()
        }
    }
}
