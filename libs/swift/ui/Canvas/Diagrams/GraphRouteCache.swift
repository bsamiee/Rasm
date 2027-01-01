internal import CoreGraphics
internal import Encoding
internal import Interface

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
            let prior = entries[id]?.outcome.success ?? previous?.entries[id]?.outcome.success
            return request.route(previous: prior) { Task.isCancelled }.map { outcome in (id, Entry(request: request, outcome: outcome)) }
        }
        var found = Self()
        found.entries = Dictionary(uniqueKeysWithValues: completed)
        return found
    }

    mutating func add(_ found: Self, for requests: GraphRouteRequests<EdgeID>) {
        let pending = requests.pending
        let current = found.entries.filter { id, entry in pending[id] == entry.request }
        entries.merge(current) { held, resolved in held.request == resolved.request && held.outcome.success != nil ? held : resolved }
    }
}

struct GraphRouteRequests<EdgeID: Hashable & Sendable>: Equatable, Sendable {
    private let revision = GraphRevision()
    private let settled: [EdgeID: GraphRouteRequest]
    private let reach: SpatialIndex<EdgeID>
    var moved: [EdgeID: GraphRouteRequest] = [:]

    init(_ requests: [EdgeID: GraphRouteRequest]) {
        settled = requests
        reach = SpatialIndex(requests.lazy.map { id, request in (id: id, bounds: request.reach) })
    }

    private init(updating prior: Self, with changes: [EdgeID: GraphRouteRequest?]) {
        let replacements = changes.compactMapValues(\.self)
        let kept = changes.count == replacements.count ? prior.settled : prior.settled.filter { !changes.keys.contains($0.key) }
        settled = kept.merging(replacements) { _, new in new }
        var index = prior.reach
        index.update(changes.lazy.map { id, request in (id: id, bounds: request?.reach ?? .null) })
        reach = index
    }

    var atRest: Self {
        var settled = self
        settled.moved = [:]
        return settled
    }

    var pending: [EdgeID: GraphRouteRequest] { moved.isEmpty ? settled : moved }

    subscript(id: EdgeID) -> GraphRouteRequest? { moved[id] ?? settled[id] }

    func edges(near rect: CGRect) -> Set<EdgeID> { rect.isNull ? [] : reach.ids(intersecting: rect).union(moved.keys) }

    func updating(_ affected: Set<EdgeID>, request: (EdgeID) -> GraphRouteRequest?) -> Self {
        let changes = affected.compactMap { id -> (EdgeID, GraphRouteRequest?)? in
            let next = request(id)
            return settled[id] == next ? nil : (id, next)
        }
        return changes.isEmpty ? atRest : Self(updating: self, with: Dictionary(uniqueKeysWithValues: changes))
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.revision === rhs.revision && lhs.moved == rhs.moved }
}
