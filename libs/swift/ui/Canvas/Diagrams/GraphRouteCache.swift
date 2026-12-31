internal import CoreGraphics
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.settled === rhs.settled && lhs.moved == rhs.moved }

    subscript(id: EdgeID) -> GraphRouteRequest? { moved[id] ?? settled.requests[id] }

    var atRest: Self {
        var settled = self
        settled.moved = [:]
        return settled
    }

    var pending: [EdgeID: GraphRouteRequest] { moved.isEmpty ? settled.requests : moved }

    func edges(near rect: CGRect) -> Set<EdgeID> { rect.isNull ? [] : Set(settled.reach.entries(intersecting: rect).lazy.map(\.id)).union(moved.keys) }
}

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

    private func route(for edgeID: EdgeID) -> GraphEdgeRoute? { outcome(for: edgeID).flatMap { outcome in try? outcome.get() } }

    public mutating func resolve(edgeID: EdgeID, request: GraphRouteRequest) -> Result<GraphEdgeRoute, GraphRouteFailure> {
        let answer = outcome(for: edgeID, request: request) ?? request.route(previous: route(for: edgeID))
        entries[edgeID] = Task.isCancelled ? entries[edgeID] : Entry(request: request, outcome: answer)
        return answer
    }

    @concurrent func resolving(_ requests: GraphRouteRequests<EdgeID>) async -> Self {
        let unanswered = requests.pending.lazy.prefix { _ in !Task.isCancelled }.filter { entry in outcome(for: entry.key, request: entry.value) == nil }
        let completed = unanswered.compactMap { id, request in request.route(previous: route(for: id)) { Task.isCancelled }.map { outcome in (id, Entry(request: request, outcome: outcome)) } }
        var found = Self()
        found.entries = Dictionary(uniqueKeysWithValues: completed)
        return found
    }

    func overlaid(by newer: Self) -> Self {
        var overlaid = self
        overlaid.entries.merge(newer.entries) { _, later in later }
        return overlaid
    }

    mutating func add(_ found: Self, for requests: GraphRouteRequests<EdgeID>) {
        let current = found.entries.lazy.compactMap { id, entry in requests[id] == entry.request ? (id, entry) : nil }
        entries.merge(current) { held, resolved in held.request == resolved.request ? held : resolved }
    }

    public mutating func invalidate(_ edgeIDs: some Sequence<EdgeID>) { edgeIDs.forEach { id in entries[id] = nil } }

    public mutating func prune(keeping activeIDs: some Sequence<EdgeID>) {
        let active = Set(activeIDs)
        entries = entries.filter { active.contains($0.key) }
    }
}

@MainActor struct GraphRouteSearch<EdgeID: Hashable & Sendable>: DynamicProperty {
    @State private var live: GraphRouteRequests<EdgeID>?
    @State private var settled = GraphRouteCache<EdgeID>()
    @State private var moved = GraphRouteCache<EdgeID>()

    func outcome(for id: EdgeID, request: GraphRouteRequest) -> Result<GraphEdgeRoute, GraphRouteFailure>? { moved.outcome(for: id, request: request) ?? settled.outcome(for: id, request: request) }

    func settle(_ requests: GraphRouteRequests<EdgeID>) async {
        settled = settled.overlaid(by: moved)
        settled.prune(keeping: requests.atRest.pending.keys)
        (moved, live) = (.init(), requests)
        let found = await settled.resolving(requests.atRest)
        settled.add(found, for: live?.atRest ?? requests)
    }

    func follow(_ requests: GraphRouteRequests<EdgeID>) async {
        moved.prune(keeping: live?.atRest == requests.atRest ? requests.moved.keys : requests.pending.keys)
        live = requests
        let found = await requests.moved.isEmpty ? .init() : settled.overlaid(by: moved).resolving(requests)
        moved.add(found, for: live ?? requests)
    }
}
