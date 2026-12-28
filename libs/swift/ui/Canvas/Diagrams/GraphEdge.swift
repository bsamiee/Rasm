internal import Algorithms
public import CoreGraphics
internal import Desktop
public import Foundation
internal import HeapModule
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphEdgeStyle: Equatable, Hashable, Sendable {
    case bezier(curvature: CGFloat? = nil)
    case orthogonal(cornerRadius: CGFloat? = nil)
    case straight
    case obstacleAware(cornerRadius: CGFloat? = nil, clearance: CGFloat? = nil, smooth: Bool = false)
}

public enum GraphRouteFailure: Error, Equatable, Hashable, Sendable {
    case invalidEndpoints
    case endpointObstructed(isSource: Bool)
    case noFeasiblePath
    case stepLimitReached

    public var label: LocalizedStringResource {
        switch self {
        case .invalidEndpoints: .init("Invalid connection endpoints", bundle: .module)
        case .endpointObstructed(true): .init("Source port obstructed", bundle: .module)
        case .endpointObstructed(false): .init("Destination port obstructed", bundle: .module)
        case .noFeasiblePath: .init("No unobstructed route available", bundle: .module)
        case .stepLimitReached: .init("Too many obstacles between the ports", bundle: .module)
        }
    }
}

public struct GraphEdgeRoute: Equatable, Sendable {
    fileprivate struct Constraints: Equatable, Sendable {
        let departure: CGVector
        let arrival: CGVector
        let relays: [CGPoint]
        let clearance: CGFloat
        let searchMargin: CGFloat
        let cornerRadius: CGFloat

        var bendPenalty: CGFloat { clearance * 2 }

        func offset(_ point: CGPoint, along normal: CGVector, distance: CGFloat? = nil) -> CGPoint {
            let distance = distance ?? clearance
            return CGPoint(x: point.x.addingProduct(normal.dx, distance), y: point.y.addingProduct(normal.dy, distance))
        }
    }

    fileprivate let constraints: Constraints
    public let waypoints: [CGPoint]
    public let style: GraphEdgeStyle
    public let startEdge: Edge
    public let endEdge: Edge
    public let cornerRadius: CGFloat
    public let curvature: CGFloat
    public let path: Path
    public let labelAnchor: CGPoint
    public let boundingBox: CGRect
    public let cost: CGFloat

    public var start: CGPoint { waypoints.first ?? .zero }
    public var end: CGPoint { waypoints.last ?? .zero }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.constraints == rhs.constraints && lhs.waypoints == rhs.waypoints && lhs.style == rhs.style && lhs.startEdge == rhs.startEdge && lhs.endEdge == rhs.endEdge
            && lhs.cornerRadius == rhs.cornerRadius && lhs.curvature == rhs.curvature && lhs.labelAnchor == rhs.labelAnchor && lhs.boundingBox == rhs.boundingBox && lhs.cost == rhs.cost
    }
}

public struct GraphRouteRequest: Equatable, Hashable, Sendable {
    public let start: CGPoint
    public let end: CGPoint
    public let startEdge: Edge
    public let endEdge: Edge
    public let startTangent: CGVector?
    public let endTangent: CGVector?
    public let relays: [CGPoint]
    public let style: GraphEdgeStyle
    public let clearance: CGFloat?
    public let obstacles: [CGRect]
    public private(set) var edgeStyle: GraphStyle.Edge

    public init(
        start: CGPoint, end: CGPoint, startEdge: Edge = .trailing, endEdge: Edge = .leading, startTangent: CGVector? = nil, endTangent: CGVector? = nil, relays: [CGPoint] = [],
        style: GraphEdgeStyle = .bezier(), clearance: CGFloat? = nil, obstacles: [CGRect] = [], edgeStyle: GraphStyle.Edge = .standard
    ) {
        self.start = start
        self.end = end
        self.startEdge = startEdge
        self.endEdge = endEdge
        self.startTangent = startTangent?.unit
        self.endTangent = endTangent?.unit
        self.relays = relays.filter(\.isFinite)
        self.style = style
        self.clearance = Self.validClearance(clearance)
        self.obstacles = obstacles.filter(\.isFiniteNonEmpty).map(\.standardized).sorted { lhs, rhs in (lhs.minX, lhs.minY, lhs.maxX, lhs.maxY) < (rhs.minX, rhs.minY, rhs.maxX, rhs.maxY) }
        self.edgeStyle = edgeStyle
    }

    public func styled(by edgeStyle: GraphStyle.Edge) -> Self {
        var styled = self
        styled.edgeStyle = edgeStyle
        return styled
    }

    fileprivate var lead: CGFloat? {
        switch style {
        case .obstacleAware(_, let requested, _): Self.validClearance(requested) ?? clearance ?? edgeStyle.portClearance
        default: clearance
        }
    }

    fileprivate var constraints: GraphEdgeRoute.Constraints {
        let radius: CGFloat? =
            switch style {
            case .orthogonal(let radius), .obstacleAware(let radius, _, false): radius
            case .straight, .bezier, .obstacleAware: 0
            }
        let cornerRadius = [radius, edgeStyle.orthogonalCornerRadius].compacted().first { $0.isFinite } ?? 0
        return .init(
            departure: startTangent ?? startEdge.outwardNormal, arrival: endTangent ?? endEdge.outwardNormal, relays: relays, clearance: lead ?? edgeStyle.portClearance,
            searchMargin: edgeStyle.searchMargin, cornerRadius: max(0, cornerRadius))
    }

    fileprivate var curvature: CGFloat {
        switch style {
        case .bezier(let requested):
            let preferred = [requested, edgeStyle.curvature].compacted().first(where: \.isFinite) ?? 0
            return max(0, preferred, edgeStyle.minimumCurvature.isFinite ? edgeStyle.minimumCurvature : 0)
        case .obstacleAware(_, _, true): return GraphEdgeRouter.splineScale
        default: return 0
        }
    }

    func orthogonalVertices() -> [CGPoint] {
        let delta = CGVector(dx: abs(end.x - start.x), dy: abs(end.y - start.y))
        func distance(for edge: Edge) -> CGFloat {
            let span = edge.isHorizontal ? delta.dx : delta.dy
            return lead ?? (span > 0 ? span : max(delta.dx, delta.dy)) / 4
        }
        let startLead = distance(for: startEdge)
        let endLead = distance(for: endEdge)
        let outward = startEdge.outwardNormal
        let inward = endEdge.outwardNormal
        let exit = CGPoint(x: start.x + outward.dx * startLead, y: start.y + outward.dy * startLead)
        let entry = CGPoint(x: end.x + inward.dx * endLead, y: end.y + inward.dy * endLead)
        let middle: [CGPoint]
        switch endEdge {
        case _ where startEdge.isHorizontal == endEdge.isHorizontal:
            let horizontal = startEdge.isHorizontal
            let from = horizontal ? exit : CGPoint(x: exit.y, y: exit.x)
            let to = horizontal ? entry : CGPoint(x: entry.y, y: entry.x)
            let forward = horizontal ? outward.dx : outward.dy
            let shoulder = max(startLead, endLead, delta.dx / 4, delta.dy / 4)
            let lane: [CGPoint]
            switch endEdge {
            case startEdge where from.y != to.y:
                let x = forward > 0 ? max(from.x, to.x) : min(from.x, to.x)
                lane = [CGPoint(x: x, y: from.y), CGPoint(x: x, y: to.y)]
            case startEdge.opposite where (to.x - from.x) * forward >= 0:
                let x = from.x / 2 + to.x / 2
                lane = [CGPoint(x: x, y: from.y), CGPoint(x: x, y: to.y)]
            default:
                let y = from.y == to.y ? from.y + shoulder : from.y / 2 + to.y / 2
                lane = [CGPoint(x: from.x, y: y), CGPoint(x: to.x, y: y)]
            }
            middle = horizontal ? lane : lane.map { CGPoint(x: $0.y, y: $0.x) }
        default:
            let (horizontal, vertical) = startEdge.isHorizontal ? (exit, entry) : (entry, exit)
            let bend = CGPoint(x: vertical.x, y: horizontal.y)
            let x = outward.dx + inward.dx > 0 ? max(horizontal.x, bend.x) : min(horizontal.x, bend.x)
            let y = outward.dy + inward.dy > 0 ? max(vertical.y, bend.y) : min(vertical.y, bend.y)
            let route = bend == CGPoint(x: x, y: y) ? [bend] : [CGPoint(x: x, y: horizontal.y), CGPoint(x: x, y: y), CGPoint(x: vertical.x, y: y)]
            middle = startEdge.isHorizontal ? route : Array(route.reversed())
        }
        return [start, exit] + middle + [entry, end]
    }

    var extent: CGRect { Self.bounds(of: [start] + relays + [end]) }

    var reach: CGRect {
        switch style {
        case .obstacleAware(_, _, let smooth):
            let corridor = Self.corridor(along: [start] + relays + [end], clearance: lead, smooth: smooth, edgeStyle: edgeStyle)
            return relays.isEmpty && !obstacles.isEmpty ? corridor.union(Self.bounds(of: orthogonalVertices())) : corridor
        case .bezier, .orthogonal, .straight: return (try? GraphEdgeRouter.route(self).get().boundingBox) ?? extent
        }
    }

    static func corridor(along points: [CGPoint], clearance requested: CGFloat?, smooth: Bool, edgeStyle: GraphStyle.Edge) -> CGRect {
        let support = edgeStyle.searchMargin + (validClearance(requested) ?? edgeStyle.portClearance) * 1.5
        let search = bounds(of: points).insetBy(dx: -support, dy: -support)
        let handle = smooth ? max(search.width, search.height) * GraphEdgeRouter.splineScale : 0
        return search.insetBy(dx: -handle, dy: -handle)
    }

    static func bounds(of points: some Sequence<CGPoint>) -> CGRect { points.reduce(.null) { bounds, point in bounds.union(CGRect(origin: point, size: .zero)) } }

    private static func validClearance(_ proposed: CGFloat?) -> CGFloat? { proposed.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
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

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.settled === rhs.settled && lhs.moved == rhs.moved }

    subscript(id: EdgeID) -> GraphRouteRequest? { moved[id] ?? settled.requests[id] }

    func removed(since previous: Self) -> [EdgeID] { previous.settled === settled ? [] : previous.settled.requests.keys.filter { self[$0] == nil } }

    var all: some Sequence<(key: EdgeID, value: GraphRouteRequest)> { chain(moved, settled.requests.lazy.filter { [moved] entry in moved[entry.key] == nil }) }

    func edges(near rect: CGRect) -> [EdgeID] { rect.isNull ? [] : settled.reach.entries(intersecting: rect).map(\.id) + moved.keys }
}

public struct GraphRouteCache<EdgeID: Hashable & Sendable>: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let request: GraphRouteRequest
        let outcome: Result<GraphEdgeRoute, GraphRouteFailure>
    }

    private var entries: [EdgeID: Entry] = [:]

    public init() {}

    public var count: Int { entries.count }

    public func cachedOutcome(for edgeID: EdgeID) -> Result<GraphEdgeRoute, GraphRouteFailure>? { entries[edgeID]?.outcome }

    public func cachedRoute(for edgeID: EdgeID) -> GraphEdgeRoute? { entries[edgeID].flatMap { try? $0.outcome.get() } }

    func cachedOutcome(for edgeID: EdgeID, request: GraphRouteRequest) -> Result<GraphEdgeRoute, GraphRouteFailure>? { entries[edgeID].flatMap { $0.request == request ? $0.outcome : nil } }

    public mutating func resolve(edgeID: EdgeID, request: GraphRouteRequest) -> Result<GraphEdgeRoute, GraphRouteFailure> {
        cachedOutcome(for: edgeID, request: request)
            ?? {
                let outcome = GraphEdgeRouter.route(request, previous: cachedRoute(for: edgeID))
                entries[edgeID] = Task.isCancelled ? entries[edgeID] : Entry(request: request, outcome: outcome)
                return outcome
            }()
    }

    @concurrent func resolving(_ requests: GraphRouteRequests<EdgeID>) async -> Self {
        let pending = requests.all.lazy.prefix { _ in !Task.isCancelled }
        let unanswered = pending.filter { entry in cachedOutcome(for: entry.key, request: entry.value) == nil }
        let completed = unanswered.lazy.compactMap { next -> (EdgeID, Entry)? in
            let outcome = GraphEdgeRouter.route(next.value, previous: cachedRoute(for: next.key))
            return Task.isCancelled ? nil : (next.key, Entry(request: next.value, outcome: outcome))
        }
        var found = Self()
        found.entries = Dictionary(uniqueKeysWithValues: completed)
        return found
    }

    mutating func add(_ found: Self, for requests: GraphRouteRequests<EdgeID>) {
        let current = found.entries.lazy.compactMap { id, entry in requests[id] == entry.request ? (id, entry) : nil }
        entries.merge(current) { held, resolved in held.request == resolved.request ? held : resolved }
    }

    public mutating func invalidate(_ edgeIDs: some Sequence<EdgeID>) { edgeIDs.forEach { entries.removeValue(forKey: $0) } }

    public mutating func prune(keeping activeIDs: Set<EdgeID>) { entries = entries.filter { activeIDs.contains($0.key) } }

    public mutating func clear() { entries.removeAll() }
}

@MainActor struct GraphRouteSearch<EdgeID: Hashable & Sendable>: DynamicProperty {
    @State private var active: GraphRouteRequests<EdgeID>?
    @State private(set) var cache = GraphRouteCache<EdgeID>()

    func resolve(_ requests: GraphRouteRequests<EdgeID>?) async {
        switch (Task.isCancelled, requests) {
        case (false, let requests?):
            cache.invalidate(active.map { requests.removed(since: $0) } ?? [])
            active = requests
            let found = await cache.resolving(requests)
            switch (active, found.count) {
            case (let live?, 1...): cache.add(found, for: live)
            default: ()
            }
        case (false, nil) where active != nil:
            active = nil
            cache.clear()
        default: ()
        }
    }
}

public struct GraphEdge<Label: View>: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.accessibilityDifferentiateWithoutColor) private var usesNonColorCue
    @Environment(\.canvasScale) private var canvasScale
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var isHovered = false
    private var searched = GraphRouteSearch<Int>()

    private let request: GraphRouteRequest
    private let outcome: Result<GraphEdgeRoute, GraphRouteFailure>?
    private let transform: CGAffineTransform
    private let isSelected: Bool
    private let requestedLineWidth: CGFloat?
    private let dash: [CGFloat]
    private let color: Color?
    private let accessibilityLabel: LocalizedStringResource?
    private let action: (() -> Void)?
    private let label: Label

    public init(
        _ request: GraphRouteRequest, outcome: Result<GraphEdgeRoute, GraphRouteFailure>? = nil, transform: CGAffineTransform = .identity, isSelected: Bool = false, lineWidth: CGFloat? = nil,
        dash: [CGFloat] = [], color: Color? = nil, accessibilityLabel: LocalizedStringResource? = nil, action: (() -> Void)? = nil, @ContentBuilder label: () -> Label = { EmptyView() }
    ) {
        self.request = request
        self.outcome = outcome
        self.transform = transform
        self.isSelected = isSelected
        requestedLineWidth = lineWidth
        self.dash = dash.visible
        self.color = color
        self.accessibilityLabel = accessibilityLabel
        self.action = action
        self.label = label()
    }

    public var body: some View {
        let edgeStyle = graphStyle.edge
        let request = request.styled(by: edgeStyle)
        let search: GraphRouteRequest? =
            switch request.style {
            case .obstacleAware where outcome == nil && !request.obstacles.isEmpty: request
            default: nil
            }
        let (start, end) = (request.start, request.end)
        let drawn: (path: Path, anchor: CGPoint?, failure: GraphRouteFailure?) =
            switch outcome ?? searched.cache.cachedOutcome(for: 0, request: request) ?? GraphEdgeRouter.preview(request) {
            case .success(let route): (route.path, route.labelAnchor, nil)
            case .failure(.invalidEndpoints): (Path(), nil, .invalidEndpoints)
            case .failure(let failure): (Path { $0.addLines([start, end]) }, CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2), failure)
            }
        let resolved = (path: drawn.path.applying(transform), anchor: drawn.anchor?.applying(transform), failure: drawn.failure)
        let adaptiveStroke: AdaptiveColor =
            switch (resolved.failure, isSelected || isHovered) {
            case (.some, _): theme.colors.warning
            case (nil, true): theme.colors.accent
            case (nil, false): theme.colors.border
            }
        let ink = color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(adaptiveStroke)
        let lineWidth = max(edgeStyle.minimumLineWidth, requestedLineWidth ?? edgeStyle.lineWidth)
        let selectedMinimum = edgeStyle.selectedLineWidthMinimum ?? theme.controls.focusRingWidth
        let strokeWidth = isSelected ? max(selectedMinimum, lineWidth + edgeStyle.selectedLineWidthIncrement) : lineWidth
        let viewportScale = transform.isIdentity ? canvasScale : 1
        let hitWidth = max(edgeStyle.minimumHitWidth, strokeWidth * edgeStyle.hitWidthMultiplier) / viewportScale
        let strokeDash: [CGFloat] =
            switch (resolved.failure, usesNonColorCue && isSelected && dash.isEmpty) {
            case (.some, _): [theme.spacing.xs, theme.spacing.xs]
            case (nil, true): edgeStyle.selectedDash(at: strokeWidth)
            case (nil, false): dash
            }
        let interactivePath = resolved.path.stroke(ink, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round, dash: strokeDash)).contentShape(
            resolved.path.stroke(style: StrokeStyle(lineWidth: hitWidth))
        ).onHoverIntent { admitted in isHovered = admitted }.pointerStyle(.interactive(isEnabled: isEnabled && !suppressesPointerHover, canActivate: action != nil))

        ZStack {
            switch action {
            case let activate?:
                Button(action: activate) { interactivePath }.buttonStyle(.plain).accessibilityLabel(accessibilityLabel.map(Text.init) ?? Text("Connection", bundle: .module)).accessibilityValue(
                    resolved.failure.map { Text($0.label) } ?? Text(verbatim: ""), isEnabled: resolved.failure != nil
                ).accessibilityAddTraits(isSelected ? .isSelected : [])
            case nil: interactivePath.allowsHitTesting(false).accessibilityHidden(resolved.failure == nil).accessibilityLabel(resolved.failure.map { Text($0.label) } ?? Text(verbatim: ""))
            }
            resolved.anchor.map { label.environment(\.layoutDirection, layoutDirection).position($0) }
        }.environment(\.layoutDirection, .leftToRight).task(id: search) { await searched.resolve(search.map { GraphRouteRequests([0: $0]) }) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect { func overlaps(_ other: CGRect) -> Bool { !isNull && !other.isNull && minX <= other.maxX && maxX >= other.minX && minY <= other.maxY && maxY >= other.minY } }

extension Path {
    mutating func addLines(_ vertices: [CGPoint], cornerRadius: CGFloat, preserving required: Set<CGPoint> = []) {
        switch (vertices.first, vertices.last) {
        case (let first?, let last?) where cornerRadius.isFinite && cornerRadius > 0 && vertices.count >= 3:
            move(to: first)
            vertices.windows(ofCount: 3).forEach { window in
                let previous = window[window.startIndex]
                let corner = window[window.startIndex + 1]
                let next = window[window.startIndex + 2]
                let squareTurn = previous.x == corner.x && corner.y == next.y || previous.y == corner.y && corner.x == next.x
                switch corner {
                case _ where squareTurn && previous != corner && corner != next && !required.contains(corner):
                    let before = hypot(corner.x - previous.x, corner.y - previous.y)
                    let after = hypot(next.x - corner.x, next.y - corner.y)
                    addArc(tangent1End: corner, tangent2End: next, radius: min(cornerRadius, before / 2, after / 2))
                default: addLine(to: corner)
                }
            }
            addLine(to: last)
        default: addLines(vertices)
        }
    }

    fileprivate mutating func addCurve(through vertices: [CGPoint], constrainedBy constraints: GraphEdgeRoute.Constraints, curvature: CGFloat, minimumHandle: CGFloat) {
        switch vertices.first {
        case nil: ()
        case let first?:
            move(to: first)
            let segments = vertices.indices.dropLast()
            segments.forEach { index in
                let p0 = vertices[max(0, index - 1)]
                let p1 = vertices[index]
                let p2 = vertices[index + 1]
                let p3 = vertices[min(vertices.count - 1, index + 2)]
                func attachment(_ point: CGPoint, along tangent: CGVector) -> CGPoint {
                    let handle = hypot(p2.x - p1.x, p2.y - p1.y) * curvature
                    return constraints.offset(point, along: tangent, distance: max(minimumHandle, handle))
                }
                let scale = GraphEdgeRouter.splineScale
                let c1 = index == vertices.startIndex ? attachment(p1, along: constraints.departure) : CGPoint(x: p1.x + (p2.x - p0.x) * scale, y: p1.y + (p2.y - p0.y) * scale)
                let c2 = index + 1 == vertices.count - 1 ? attachment(p2, along: constraints.arrival) : CGPoint(x: p2.x - (p3.x - p1.x) * scale, y: p2.y - (p3.y - p1.y) * scale)
                addCurve(to: p2, control1: c1, control2: c2)
            }
        }
    }
}

public enum GraphEdgeRouter: Sendable {
    fileprivate static let splineScale: CGFloat = 1 / 6

    private enum Direction: Comparable, Hashable, Sendable {
        case unspecified
        case left
        case right
        case up
        case down
        case diagonal

        init(from start: CGPoint, to end: CGPoint) {
            self =
                switch (end.x - start.x, end.y - start.y) {
                case (0, 0): .unspecified
                case (..<0, 0): .left
                case (0..., 0): .right
                case (0, ..<0): .up
                case (0, 0...): .down
                default: .diagonal
                }
        }

        func bends(toward other: Self) -> Bool { self != .unspecified && other != .unspecified && self != other }
    }

    private struct GridState: Hashable, Sendable {
        let ix: Int
        let iy: Int
        let direction: Direction
    }

    private struct FrontierNode: Comparable, Sendable {
        let state: GridState
        let gCost: CGFloat
        let fCost: CGFloat
        let bends: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.fCost, lhs.bends, lhs.state.iy, lhs.state.ix, lhs.state.direction, lhs.gCost) < (rhs.fCost, rhs.bends, rhs.state.iy, rhs.state.ix, rhs.state.direction, rhs.gCost)
        }
    }

    public static func route(_ request: GraphRouteRequest, previous: GraphEdgeRoute? = nil) -> Result<GraphEdgeRoute, GraphRouteFailure> {
        switch request.style {
        case _ where !request.start.isFinite || !request.end.isFinite: return .failure(.invalidEndpoints)
        case .straight, .bezier:
            let anchors = [request.start] + request.relays + [request.end]
            let waypoints: [CGPoint] = anchors.chunked(by: ==).compactMap(\.first)
            return .success(buildRoute(waypoints: waypoints, request: request))
        case .orthogonal: return .success(buildRoute(waypoints: routeOrthogonalThroughRelays(request: request), request: request))
        case .obstacleAware: return routeObstacleAware(request: request, previous: previous)
        }
    }

    static func preview(_ request: GraphRouteRequest) -> Result<GraphEdgeRoute, GraphRouteFailure> {
        switch request.style {
        case .obstacleAware where !request.obstacles.isEmpty && request.start.isFinite && request.end.isFinite:
            .success(buildRoute(waypoints: routeOrthogonalThroughRelays(request: request), request: request, styled: false))
        default: route(request)
        }
    }

    private static func routeOrthogonalThroughRelays(request: GraphRouteRequest) -> [CGPoint] {
        let constraints = request.constraints
        let usesEdgeNormals = constraints.departure == request.startEdge.outwardNormal && constraints.arrival == request.endEdge.outwardNormal
        var throughAnchors: [CGPoint] {
            let exit = constraints.offset(request.start, along: constraints.departure)
            let entry = constraints.offset(request.end, along: constraints.arrival)
            let anchors = [exit] + request.relays + [entry]
            let stitched: [CGPoint] = anchors.adjacentPairs().flatMap { from, to -> [CGPoint] in [from, CGPoint(x: to.x, y: from.y)] }
            return [request.start] + stitched + [entry, request.end]
        }
        let vertices =
            switch (request.relays.isEmpty, usesEdgeNormals) {
            case (true, true): request.orthogonalVertices()
            default: throughAnchors
            }
        return collapseCollinear(vertices, preserving: Set(request.relays))
    }

    private static func routeObstacleAware(request: GraphRouteRequest, previous: GraphEdgeRoute?) -> Result<GraphEdgeRoute, GraphRouteFailure> {
        let constraints = request.constraints
        let obstacles = request.obstacles
        let clearanceBand = constraints.clearance / 2
        let exit = constraints.offset(request.start, along: constraints.departure)
        let entry = constraints.offset(request.end, along: constraints.arrival)
        let inflated = obstacles.map { $0.insetBy(dx: -clearanceBand, dy: -clearanceBand) }.filter(\.isFiniteNonEmpty)
        let legs = ([exit] + request.relays + [entry]).adjacentPairs().filter { from, to in from != to }
        func retained() -> GraphEdgeRoute? {
            previous.flatMap { prior in
                let sameAttachment = prior.start == request.start && prior.end == request.end && prior.startEdge == request.startEdge && prior.endEdge == request.endEdge
                let sameShape = prior.style == request.style && prior.constraints == constraints
                let blocked = {
                    prior.waypoints.adjacentPairs().contains { from, to in segmentBlocked(from, to, by: inflated) } || intersects(prior.path, obstacles: obstacles, clearance: clearanceBand)
                }
                return sameAttachment && sameShape && !blocked() ? prior : nil
            }
        }
        switch (exit.isFinite && entry.isFinite, segmentBlocked(request.start, exit, by: inflated), segmentBlocked(entry, request.end, by: inflated)) {
        case (false, _, _): return .failure(.invalidEndpoints)
        case (_, true, _): return .failure(.endpointObstructed(isSource: true))
        case (_, _, true): return .failure(.endpointObstructed(isSource: false))
        case (true, false, false):
            do throws(GraphRouteFailure) {
                let last = legs.count - 1
                let first = Direction(from: request.start, to: exit)
                let pending = (legs: legs.enumerated().makeIterator(), steps: max(0, request.edgeStyle.maximumRouteSteps), incoming: first)
                let searched = sequence(state: pending) { search -> Result<[CGPoint], GraphRouteFailure>? in
                    search.legs.next().map { index, leg in
                        let outgoing = index == last ? Direction(from: entry, to: request.end) : .unspecified
                        let answer = shortestOrthogonalLeg(from: leg.0, to: leg.1, incoming: search.incoming, outgoing: outgoing, obstacles: inflated, constraints: constraints, steps: search.steps)
                        return answer.map { points, visited in
                            search.steps -= visited
                            search.incoming = points.suffix(2).adjacentPairs().first.map { from, to in Direction(from: from, to: to) } ?? search.incoming
                            return points
                        }
                    }
                }
                let completed = try searched.map { outcome throws(GraphRouteFailure) in try outcome.get().dropFirst() }
                let waypoints = collapseCollinear([request.start, exit] + completed.joined() + [request.end], preserving: Set(request.relays + [exit, entry]))
                let styled = buildRoute(waypoints: waypoints, request: request)
                let candidate =
                    (styled.curvature > 0 || styled.cornerRadius > 0) && intersects(styled.path, obstacles: obstacles, clearance: clearanceBand)
                    ? buildRoute(waypoints: waypoints, request: request, styled: false) : styled
                return .success(
                    retained().flatMap { prior in
                        let closeCost = prior.cost <= candidate.cost + request.edgeStyle.hysteresisMargin
                        return prior.cornerRadius == candidate.cornerRadius && prior.curvature == candidate.curvature && closeCost ? prior : nil
                    } ?? candidate)
            } catch {
                return switch error {
                case .stepLimitReached: retained().map { .success($0) } ?? .failure(error)
                default: .failure(error)
                }
            }
        }
    }

    private static func intersects(_ path: Path, obstacles: [CGRect], clearance: CGFloat) -> Bool {
        let overlap = path.boundingRect.insetBy(dx: -clearance, dy: -clearance)
        lazy var line = path.cgPath
        lazy var region = line.copy(strokingWithWidth: clearance * 2, lineCap: .round, lineJoin: .round, miterLimit: 0)
        return obstacles.contains { obstacle in
            switch clearance {
            case 0: !line.lineIntersection(Path(obstacle).cgPath).isEmpty
            default: obstacle.intersects(overlap) && region.intersects(Path(obstacle).cgPath)
            }
        }
    }

    private static func shortestOrthogonalLeg(
        from start: CGPoint, to end: CGPoint, incoming: Direction, outgoing: Direction, obstacles: [CGRect], constraints: GraphEdgeRoute.Constraints, steps: Int
    ) -> Result<([CGPoint], Int), GraphRouteFailure> {
        let search = GraphRouteRequest.bounds(of: [start, end]).insetBy(dx: -constraints.searchMargin, dy: -constraints.searchMargin)
        let nearby = obstacles.filter(search.overlaps)
        func coordinates(_ a: CGFloat, _ b: CGFloat, _ lower: KeyPath<CGRect, CGFloat>, _ upper: KeyPath<CGRect, CGFloat>) -> [CGFloat] {
            let extent = search[keyPath: lower]...search[keyPath: upper]
            let stops = nearby.flatMap { [$0[keyPath: lower], $0[keyPath: upper]] }
            return Set([a, b, extent.lowerBound, extent.upperBound] + stops.filter(extent.contains)).sorted()
        }
        let xs = coordinates(start.x, end.x, \.minX, \.maxX)
        let ys = coordinates(start.y, end.y, \.minY, \.maxY)
        let source = (xs.partitioningIndex { $0 >= start.x }, ys.partitioningIndex { $0 >= start.y })
        let target = (xs.partitioningIndex { $0 >= end.x }, ys.partitioningIndex { $0 >= end.y })
        return runOrthogonalSearch(xs: xs, ys: ys, start: source, goal: target, incoming: incoming, outgoing: outgoing, obstacles: nearby, bendPenalty: constraints.bendPenalty, steps: steps)
    }

    private static func runOrthogonalSearch(
        xs: [CGFloat], ys: [CGFloat], start: (Int, Int), goal: (Int, Int), incoming: Direction, outgoing: Direction, obstacles: [CGRect], bendPenalty: CGFloat, steps: Int
    ) -> Result<([CGPoint], Int), GraphRouteFailure> {
        let origin = GridState(ix: start.0, iy: start.1, direction: incoming)
        let first = FrontierNode(state: origin, gCost: 0, fCost: manhattan(xs[start.0], ys[start.1], xs[goal.0], ys[goal.1]), bends: 0)
        let seed = (open: Heap([first]), best: [origin: CGFloat.zero], parent: [GridState: GridState]())
        let visits = sequence(state: seed) { search -> Result<[CGPoint], GraphRouteFailure>? in
            switch Task.isCancelled ? nil : search.open.popMin() {
            case nil: return .failure(.noFeasiblePath)
            case let current? where current.gCost != search.best[current.state]: return .success([])
            case let current? where current.state.ix == goal.0 && current.state.iy == goal.1:
                let parents = search.parent
                return .success(sequence(first: current.state) { parents[$0] }.reversed().map { CGPoint(x: xs[$0.ix], y: ys[$0.iy]) })
            case let current?:
                let point = CGPoint(x: xs[current.state.ix], y: ys[current.state.iy])
                let neighbors: [(Int, Int, Direction)] = [
                    (current.state.ix - 1, current.state.iy, .left), (current.state.ix + 1, current.state.iy, .right), (current.state.ix, current.state.iy - 1, .up),
                    (current.state.ix, current.state.iy + 1, .down)
                ]
                neighbors.filter { x, y, _ in xs.indices.contains(x) && ys.indices.contains(y) }.forEach { x, y, direction in
                    let next = GridState(ix: x, iy: y, direction: direction)
                    let target = CGPoint(x: xs[x], y: ys[y])
                    let initialBend = current.state.direction.bends(toward: direction) ? 1 : 0
                    let finalBend = x == goal.0 && y == goal.1 && direction.bends(toward: outgoing) ? 1 : 0
                    let bends = initialBend + finalBend
                    let distance = manhattan(point.x, point.y, target.x, target.y)
                    let cost = current.gCost + distance + CGFloat(bends) * bendPenalty
                    switch cost {
                    case ..<search.best[next, default: .infinity] where !segmentBlocked(point, target, by: obstacles):
                        search.best[next] = cost
                        search.parent[next] = current.state
                        let estimate = cost + manhattan(target.x, target.y, xs[goal.0], ys[goal.1])
                        search.open.insert(FrontierNode(state: next, gCost: cost, fCost: estimate, bends: current.bends + bends))
                    default: ()
                    }
                }
                return .success([])
            }
        }
        let resolved = zip(0..<steps, visits).first { _, outcome in outcome != .success([]) }
        return resolved.map { index, outcome in outcome.map { points in (points, index + 1) } } ?? .failure(.stepLimitReached)
    }

    private static func manhattan(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) -> CGFloat { abs(x2 - x1) + abs(y2 - y1) }

    private static func segmentBlocked(_ a: CGPoint, _ b: CGPoint, by obstacles: [CGRect]) -> Bool {
        func interval(_ origin: CGFloat, _ delta: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> (lower: CGFloat, upper: CGFloat)? {
            switch delta {
            case 0: lower < origin && origin < upper ? (-.infinity, .infinity) : nil
            case ..<0: ((upper - origin) / delta, (lower - origin) / delta)
            default: ((lower - origin) / delta, (upper - origin) / delta)
            }
        }
        return obstacles.contains { rect in
            switch (interval(a.x, b.x - a.x, rect.minX, rect.maxX), interval(a.y, b.y - a.y, rect.minY, rect.maxY)) {
            case (let x?, let y?): max(0, x.lower, y.lower) < min(1, x.upper, y.upper)
            default: false
            }
        }
    }

    private static func bends(_ start: CGPoint, at corner: CGPoint, toward end: CGPoint) -> Bool {
        let (dx, dy) = (corner.x - start.x, corner.y - start.y)
        let (ex, ey) = (end.x - corner.x, end.y - corner.y)
        switch (dx, dy, ex, ey) {
        case (0, _, 0, _): return dy.sign != ey.sign
        case (_, 0, _, 0): return dx.sign != ex.sign
        case (0, _, _, _), (_, 0, _, _), (_, _, 0, _), (_, _, _, 0): return true
        default:
            let first = max(abs(dx), abs(dy))
            let second = max(abs(ex), abs(ey))
            let left = (dx / first) * (ey / second)
            let right = (dy / first) * (ex / second)
            return dx.sign != ex.sign || dy.sign != ey.sign || abs(left - right) > (abs(left) + abs(right)).ulp
        }
    }

    private static func collapseCollinear(_ points: [CGPoint], preserving preserved: Set<CGPoint> = []) -> [CGPoint] {
        let vertices: [CGPoint] = points.chunked(by: ==).compactMap(\.first)
        return vertices.indices.compactMap { index in
            let point = vertices[index]
            let fixed = index == vertices.startIndex || index == vertices.endIndex - 1 || preserved.contains(point)
            return fixed || bends(vertices[index - 1], at: point, toward: vertices[index + 1]) ? point : nil
        }
    }

    private static func buildRoute(waypoints: [CGPoint], request: GraphRouteRequest, styled: Bool = true) -> GraphEdgeRoute {
        let constraints = request.constraints
        let cornerRadius = styled ? constraints.cornerRadius : 0
        let curvature = styled ? request.curvature : 0
        let builtPath = Path { path in
            switch request.style {
            case .straight: path.addLines(waypoints)
            case .bezier: path.addCurve(through: waypoints, constrainedBy: constraints, curvature: curvature, minimumHandle: request.clearance ?? 0)
            case .obstacleAware where curvature > 0: path.addCurve(through: waypoints, constrainedBy: constraints, curvature: curvature, minimumHandle: 0)
            case .orthogonal, .obstacleAware: path.addLines(waypoints, cornerRadius: cornerRadius, preserving: Set(constraints.relays))
            }
        }
        let (anchor, bounds) =
            switch waypoints.count {
            case ...1: (request.start, request.extent)
            default: (builtPath.trimmedPath(from: 0, to: 0.5).currentPoint ?? request.start, builtPath.boundingRect)
            }
        let totalLength = waypoints.adjacentPairs().reduce(CGFloat.zero) { sum, pair in sum + hypot(pair.1.x - pair.0.x, pair.1.y - pair.0.y) }
        let bendCount = waypoints.indices.dropFirst().dropLast().count { index in bends(waypoints[index - 1], at: waypoints[index], toward: waypoints[index + 1]) }
        let cost = totalLength + CGFloat(bendCount) * constraints.bendPenalty
        return GraphEdgeRoute(
            constraints: constraints, waypoints: waypoints, style: request.style, startEdge: request.startEdge, endEdge: request.endEdge, cornerRadius: cornerRadius, curvature: curvature,
            path: builtPath, labelAnchor: anchor, boundingBox: bounds, cost: cost)
    }
}
