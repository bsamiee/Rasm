internal import Algorithms
public import CoreGraphics
internal import Desktop
public import Foundation
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphEdgeStyle: Equatable, Hashable, Sendable {
    case bezier(curvature: CGFloat? = nil)
    case orthogonal(cornerRadius: CGFloat? = nil)
    case straight
    case obstacleAware(cornerRadius: CGFloat? = nil, clearance: CGFloat? = nil, smooth: Bool = false)
}

public enum GraphRouteFailure: Equatable, Hashable, Sendable {
    case invalidEndpoints
    case endpointObstructed(isSource: Bool)
    case noFeasiblePath

    public var label: LocalizedStringResource {
        switch self {
        case .invalidEndpoints: .init("Invalid connection endpoints", bundle: .module)
        case .endpointObstructed(true): .init("Source port obstructed", bundle: .module)
        case .endpointObstructed(false): .init("Destination port obstructed", bundle: .module)
        case .noFeasiblePath: .init("No unobstructed route available", bundle: .module)
        }
    }
}

public struct GraphEdgeRoute: Equatable, Sendable {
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

    public func applying(_ transform: CGAffineTransform) -> Self {
        let transformedWaypoints = waypoints.map { $0.applying(transform) }
        let transformedPath = path.applying(transform)
        return Self(
            waypoints: transformedWaypoints, style: style, startEdge: startEdge, endEdge: endEdge, cornerRadius: cornerRadius, curvature: curvature, path: transformedPath,
            labelAnchor: labelAnchor.applying(transform), boundingBox: transformedPath.boundingRect, cost: cost)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.waypoints == rhs.waypoints && lhs.style == rhs.style && lhs.startEdge == rhs.startEdge && lhs.endEdge == rhs.endEdge && lhs.cornerRadius == rhs.cornerRadius
            && lhs.curvature == rhs.curvature && lhs.labelAnchor == rhs.labelAnchor && lhs.boundingBox == rhs.boundingBox && lhs.cost == rhs.cost
    }
}

public enum GraphRouteOutcome: Equatable, Sendable {
    case routed(GraphEdgeRoute)
    case noRoute(GraphRouteFailure)

    public var route: GraphEdgeRoute? {
        switch self {
        case .routed(let route): route
        case .noRoute: nil
        }
    }

    public var failure: GraphRouteFailure? {
        switch self {
        case .routed: nil
        case .noRoute(let reason): reason
        }
    }

    public func applying(_ transform: CGAffineTransform) -> Self {
        switch self {
        case .routed(let route): .routed(route.applying(transform))
        case .noRoute(let failure): .noRoute(failure)
        }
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
    public let edgeStyle: GraphStyle.Edge

    public init(
        start: CGPoint, end: CGPoint, startEdge: Edge = .trailing, endEdge: Edge = .leading, startTangent: CGVector? = nil, endTangent: CGVector? = nil, relays: [CGPoint] = [],
        style: GraphEdgeStyle = .bezier(), clearance: CGFloat? = nil, obstacles: [CGRect] = [], edgeStyle: GraphStyle.Edge = .standard
    ) {
        self.start = start
        self.end = end
        self.startEdge = startEdge
        self.endEdge = endEdge
        self.startTangent = startTangent.flatMap { vector in
            let length = hypot(vector.dx, vector.dy)
            return length.isFinite && length > 1e-6 ? CGVector(dx: vector.dx / length, dy: vector.dy / length) : nil
        }
        self.endTangent = endTangent.flatMap { vector in
            let length = hypot(vector.dx, vector.dy)
            return length.isFinite && length > 1e-6 ? CGVector(dx: vector.dx / length, dy: vector.dy / length) : nil
        }
        self.relays = relays.filter(\.isFinite)
        self.style = style
        self.clearance = clearance.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.obstacles = obstacles.filter(\.isFiniteNonEmpty).map(\.standardized).sorted { lhs, rhs in
            (lhs.minX, lhs.minY, lhs.maxX, lhs.maxY) < (rhs.minX, rhs.minY, rhs.maxX, rhs.maxY)
        }
        self.edgeStyle = edgeStyle
    }
}

// --- [MODELS] --------------------------------------------------------------------------

struct GraphEdgeGeometry: Equatable, Sendable {
    let start: CGPoint
    let end: CGPoint
    let startEdge: Edge
    let endEdge: Edge
    let style: GraphEdgeStyle
    let clearance: CGFloat?
    let edgeStyle: GraphStyle.Edge

    init(start: CGPoint, end: CGPoint, startEdge: Edge = .trailing, endEdge: Edge = .leading, style: GraphEdgeStyle = .bezier(), clearance: CGFloat? = nil, edgeStyle: GraphStyle.Edge = .standard) {
        self.start = start
        self.end = end
        self.startEdge = startEdge
        self.endEdge = endEdge
        self.style = style
        self.clearance = clearance.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.edgeStyle = edgeStyle
    }

    var isValid: Bool { start.isFinite && end.isFinite }

    var controlPoints: (c1: CGPoint, c2: CGPoint) {
        let distance = hypot(end.x - start.x, end.y - start.y)
        let curvature: CGFloat =
            switch style {
            case .bezier(let factor): factor.flatMap { value in value.isFinite ? max(edgeStyle.minimumCurvature, value) : nil } ?? edgeStyle.curvature
            case .orthogonal, .straight, .obstacleAware: 0
            }
        let handle = max(clearance ?? 0, distance * curvature)
        let n1 = startEdge.outwardNormal
        let n2 = endEdge.outwardNormal
        return (CGPoint(x: start.x + n1.dx * handle, y: start.y + n1.dy * handle), CGPoint(x: end.x + n2.dx * handle, y: end.y + n2.dy * handle))
    }

    var midpoint: CGPoint { path.trimmedPath(from: 0, to: 0.5).currentPoint ?? start }

    var path: Path {
        isValid
            ? Path { path in
                path.move(to: start)
                switch style {
                case .straight: path.addLine(to: end)
                case .bezier:
                    let (c1, c2) = controlPoints
                    path.addCurve(to: end, control1: c1, control2: c2)
                case .orthogonal(let cornerRadius):
                    let vertices = orthogonalVertices()
                    let radius = cornerRadius.flatMap { value in value.isFinite ? max(0, value) : nil } ?? edgeStyle.orthogonalCornerRadius
                    Self.appendOrthogonal(vertices, cornerRadius: radius, to: &path)
                case .obstacleAware(let cornerRadius, _, let smooth):
                    let vertices = orthogonalVertices()
                    let radius = cornerRadius.flatMap { value in value.isFinite ? max(0, value) : nil } ?? edgeStyle.orthogonalCornerRadius
                    switch smooth {
                    case true: Self.appendSmooth(vertices, to: &path)
                    case false: Self.appendOrthogonal(vertices, cornerRadius: radius, to: &path)
                    }
                }
            } : Path()
    }

    func orthogonalVertices() -> [CGPoint] {
        let delta = CGVector(dx: abs(end.x - start.x), dy: abs(end.y - start.y))
        let startLead = clearance ?? (startEdge.isHorizontal ? delta.dx : delta.dy) / 4
        let endLead = clearance ?? (endEdge.isHorizontal ? delta.dx : delta.dy) / 4
        let outward = startEdge.outwardNormal
        let inward = endEdge.outwardNormal
        let exit = CGPoint(x: start.x + outward.dx * startLead, y: start.y + outward.dy * startLead)
        let entry = CGPoint(x: end.x + inward.dx * endLead, y: end.y + inward.dy * endLead)
        let middle: [CGPoint]
        switch outward.dx * inward.dy - outward.dy * inward.dx {
        case 0:
            let horizontal = outward.dy == 0
            let from = horizontal ? exit : CGPoint(x: exit.y, y: exit.x)
            let to = horizontal ? entry : CGPoint(x: entry.y, y: entry.x)
            let forward = horizontal ? outward.dx : outward.dy
            let shoulder = max(startLead, endLead, delta.dx / 4, delta.dy / 4)
            let lane: [CGPoint]
            switch (outward.dx * inward.dx + outward.dy * inward.dy, from.y - to.y, (to.x - from.x) * forward) {
            case (1, let separation, _) where separation != 0:
                let x = forward > 0 ? max(from.x, to.x) : min(from.x, to.x)
                lane = [CGPoint(x: x, y: from.y), CGPoint(x: x, y: to.y)]
            case (-1, _, 0...):
                let x = from.x / 2 + to.x / 2
                lane = [CGPoint(x: x, y: from.y), CGPoint(x: x, y: to.y)]
            default:
                let y = from.y == to.y ? from.y + shoulder : from.y / 2 + to.y / 2
                lane = [CGPoint(x: from.x, y: y), CGPoint(x: to.x, y: y)]
            }
            middle = horizontal ? lane : lane.map { CGPoint(x: $0.y, y: $0.x) }
        default:
            let startsHorizontal = outward.dy == 0
            let horizontal = startsHorizontal ? exit : entry
            let vertical = startsHorizontal ? entry : exit
            let xDirection = startsHorizontal ? outward.dx : inward.dx
            let yDirection = startsHorizontal ? inward.dy : outward.dy
            let bend = CGPoint(x: vertical.x, y: horizontal.y)
            let x = xDirection > 0 ? max(horizontal.x, bend.x) : min(horizontal.x, bend.x)
            let y = yDirection > 0 ? max(vertical.y, bend.y) : min(vertical.y, bend.y)
            let route = bend == CGPoint(x: x, y: y) ? [bend] : [CGPoint(x: x, y: horizontal.y), CGPoint(x: x, y: y), CGPoint(x: vertical.x, y: y)]
            middle = startsHorizontal ? route : Array(route.reversed())
        }
        return [start, exit] + middle + [entry, end]
    }

    internal static func appendOrthogonal(_ vertices: [CGPoint], cornerRadius: CGFloat, to path: inout Path) {
        switch cornerRadius {
        case 0... where cornerRadius > 0 && vertices.count >= 3:
            vertices.windows(ofCount: 3).forEach { window in
                let previous = window[window.startIndex]
                let corner = window[window.startIndex + 1]
                let next = window[window.startIndex + 2]
                let incoming = CGVector(dx: corner.x - previous.x, dy: corner.y - previous.y)
                let outgoing = CGVector(dx: next.x - corner.x, dy: next.y - corner.y)
                let before = hypot(incoming.dx, incoming.dy)
                let after = hypot(outgoing.dx, outgoing.dy)
                switch min(before, after) {
                case 0.0001...:
                    let radius = min(cornerRadius, before / 2, after / 2)
                    let start = CGPoint(x: corner.x - incoming.dx / before * radius, y: corner.y - incoming.dy / before * radius)
                    let end = CGPoint(x: corner.x + outgoing.dx / after * radius, y: corner.y + outgoing.dy / after * radius)
                    path.addLine(to: start)
                    path.addQuadCurve(to: end, control: corner)
                default: path.addLine(to: corner)
                }
            }
            switch vertices.last {
            case let end?: path.addLine(to: end)
            case nil: break
            }
        default: path.addLines(vertices)
        }
    }

    internal static func appendSmooth(_ vertices: [CGPoint], to path: inout Path) {
        switch vertices.count {
        case ..<2: ()
        case 2: path.addLine(to: vertices[1])
        default:
            let segments = vertices.indices.dropLast()
            segments.forEach { index in
                let p0 = vertices[max(0, index - 1)]
                let p1 = vertices[index]
                let p2 = vertices[index + 1]
                let p3 = vertices[min(vertices.count - 1, index + 2)]
                let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
                let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
                path.addCurve(to: p2, control1: c1, control2: c2)
            }
        }
    }
}

public enum GraphEdgeRouter: Sendable {
    private enum AxisDirection: Int, Hashable, Sendable {
        case none = 0
        case horizontal = 1
        case vertical = 2
    }

    private struct GridState: Hashable, Sendable {
        let ix: Int
        let iy: Int
        let direction: AxisDirection
    }

    private struct FrontierNode: Sendable {
        let state: GridState
        let gCost: CGFloat
        let fCost: CGFloat
        let bends: Int
    }

    public static func route(_ request: GraphRouteRequest, previous: GraphEdgeRoute? = nil) -> GraphRouteOutcome {
        switch request.start.isFinite && request.end.isFinite {
        case false: return .noRoute(.invalidEndpoints)
        case true:
            switch request.style {
            case .straight:
                let waypoints = collapseCollinear([request.start] + request.relays + [request.end])
                return .routed(buildRoute(waypoints: waypoints, request: request, cornerRadius: 0, curvature: 0, smooth: false))
            case .bezier(let curvature):
                let resolvedCurvature = curvature.flatMap { $0.isFinite ? max(request.edgeStyle.minimumCurvature, $0) : nil } ?? request.edgeStyle.curvature
                let waypoints = collapseCollinear([request.start] + request.relays + [request.end])
                return .routed(buildRoute(waypoints: waypoints, request: request, cornerRadius: 0, curvature: resolvedCurvature, smooth: true))
            case .orthogonal(let cornerRadius):
                let resolvedRadius = cornerRadius.flatMap { $0.isFinite ? max(0, $0) : nil } ?? request.edgeStyle.orthogonalCornerRadius
                let waypoints = routeOrthogonalThroughRelays(request: request)
                return .routed(buildRoute(waypoints: waypoints, request: request, cornerRadius: resolvedRadius, curvature: 0, smooth: false))
            case .obstacleAware(let cornerRadius, let requestedClearance, let smooth):
                let resolvedRadius = cornerRadius.flatMap { $0.isFinite ? max(0, $0) : nil } ?? request.edgeStyle.orthogonalCornerRadius
                let clearance = max(2, requestedClearance ?? request.clearance ?? request.edgeStyle.obstacleClearance)
                return routeObstacleAware(request: request, previous: previous, cornerRadius: resolvedRadius, clearance: clearance, smooth: smooth)
            }
        }
    }

    private static func routeOrthogonalThroughRelays(request: GraphRouteRequest) -> [CGPoint] {
        switch request.relays.isEmpty {
        case true:
            let base = GraphEdgeGeometry(
                start: request.start, end: request.end, startEdge: request.startEdge, endEdge: request.endEdge, style: request.style, clearance: request.clearance,
                edgeStyle: request.edgeStyle)
            return collapseCollinear(base.orthogonalVertices())
        case false:
            let startNormal = request.startTangent ?? request.startEdge.outwardNormal
            let endNormal = request.endTangent ?? request.endEdge.outwardNormal
            let lead = request.clearance ?? request.edgeStyle.obstacleClearance
            let exit = CGPoint(x: request.start.x + startNormal.dx * lead, y: request.start.y + startNormal.dy * lead)
            let entry = CGPoint(x: request.end.x + endNormal.dx * lead, y: request.end.y + endNormal.dy * lead)
            let anchors = [exit] + request.relays + [entry]
            let stitched: [CGPoint] = anchors.adjacentPairs().flatMap { pair -> [CGPoint] in
                let mid = CGPoint(x: pair.1.x, y: pair.0.y)
                return [pair.0, mid, pair.1]
            }
            return collapseCollinear([request.start] + stitched + [request.end])
        }
    }

    private static func routeObstacleAware(
        request: GraphRouteRequest, previous: GraphEdgeRoute?, cornerRadius: CGFloat, clearance: CGFloat, smooth: Bool
    ) -> GraphRouteOutcome {
        let obstacles = request.obstacles
        let startNormal = request.startTangent ?? request.startEdge.outwardNormal
        let endNormal = request.endTangent ?? request.endEdge.outwardNormal
        let exit = CGPoint(x: request.start.x + startNormal.dx * clearance, y: request.start.y + startNormal.dy * clearance)
        let entry = CGPoint(x: request.end.x + endNormal.dx * clearance, y: request.end.y + endNormal.dy * clearance)

        let sourceBlocked = obstacles.contains { obstacle in isStrictlyInside(request.start, obstacle, margin: 0.5) && isStrictlyInside(exit, obstacle, margin: 0.5) }
            || obstacles.contains { obstacle in isStrictlyInside(exit, obstacle, margin: 0.5) }
        let targetBlocked = obstacles.contains { obstacle in isStrictlyInside(request.end, obstacle, margin: 0.5) && isStrictlyInside(entry, obstacle, margin: 0.5) }
            || obstacles.contains { obstacle in isStrictlyInside(entry, obstacle, margin: 0.5) }

        switch (sourceBlocked, targetBlocked) {
        case (true, _): return .noRoute(.endpointObstructed(isSource: true))
        case (false, true): return .noRoute(.endpointObstructed(isSource: false))
        case (false, false): ()
        }

        let inflated = obstacles.map { rect in rect.insetBy(dx: -max(0.5, clearance * 0.5), dy: -max(0.5, clearance * 0.5)) }
        let relayBlocked = request.relays.contains { relay in obstacles.contains { obstacle in isStrictlyInside(relay, obstacle, margin: 0.5) } }
        switch relayBlocked {
        case true: return .noRoute(.noFeasiblePath)
        case false: ()
        }

        let legs = Array(([exit] + request.relays + [entry]).adjacentPairs())
        let routedLegs: [[CGPoint]]? = legs.reduce(Optional([[CGPoint]]())) { accumulated, pair in
            accumulated.flatMap { built in
                shortestOrthogonalLeg(from: pair.0, to: pair.1, obstacles: obstacles, inflated: inflated, clearance: clearance, bendPenalty: clearance * 2).map { leg in built + [leg] }
            }
        }
        switch routedLegs {
        case nil: return .noRoute(.noFeasiblePath)
        case let legPaths?:
            let combined = collapseCollinear([request.start] + legPaths.flatMap(\.self) + [request.end])
            let candidate = buildRoute(waypoints: combined, request: request, cornerRadius: cornerRadius, curvature: 0, smooth: smooth)
            switch previous {
            case let prior?
            where shouldRetainPrior(prior, candidate: candidate, request: request, obstacles: obstacles, margin: request.edgeStyle.hysteresisMargin):
                return .routed(prior)
            default: return .routed(candidate)
            }
        }
    }

    private static func shouldRetainPrior(
        _ prior: GraphEdgeRoute, candidate: GraphEdgeRoute, request: GraphRouteRequest, obstacles: [CGRect], margin: CGFloat
    ) -> Bool {
        let tolerance: CGFloat = 0.5
        let sameStart = hypot(prior.start.x - request.start.x, prior.start.y - request.start.y) <= tolerance
        let sameEnd = hypot(prior.end.x - request.end.x, prior.end.y - request.end.y) <= tolerance
        let sameStyle = prior.style == request.style && prior.startEdge == request.startEdge && prior.endEdge == request.endEdge
        let relaysMatch = request.relays.allSatisfy { relay in prior.waypoints.contains { hypot($0.x - relay.x, $0.y - relay.y) <= tolerance } }
        let clear = prior.waypoints.count >= 2 && prior.waypoints.dropFirst().dropLast().adjacentPairs().allSatisfy { pair in !segmentBlocked(pair.0, pair.1, by: obstacles) }
        return sameStart && sameEnd && sameStyle && relaysMatch && clear && prior.cost <= candidate.cost + margin
    }

    private static func shortestOrthogonalLeg(
        from start: CGPoint, to end: CGPoint, obstacles: [CGRect], inflated: [CGRect], clearance: CGFloat, bendPenalty: CGFloat
    ) -> [CGPoint]? {
        let rawBounds = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y)
        ).insetBy(dx: -clearance * 4, dy: -clearance * 4)
        let relevant = zip(obstacles, inflated).filter { pair in pair.1.intersects(rawBounds) }
        let relevantRaw = relevant.map(\.0)
        let relevantInflated = relevant.map(\.1)

        let outerX = [min(start.x, end.x) - clearance * 2, max(start.x, end.x) + clearance * 2]
        let outerY = [min(start.y, end.y) - clearance * 2, max(start.y, end.y) + clearance * 2]
        let obstacleX = relevantInflated.flatMap { [ $0.minX, $0.maxX ] }
        let obstacleY = relevantInflated.flatMap { [ $0.minY, $0.maxY ] }
        let xs = deduplicatedCoordinates([start.x, end.x] + obstacleX + outerX)
        let ys = deduplicatedCoordinates([start.y, end.y] + obstacleY + outerY)

        let startIX = nearestIndex(in: xs, to: start.x)
        let startIY = nearestIndex(in: ys, to: start.y)
        let goalIX = nearestIndex(in: xs, to: end.x)
        let goalIY = nearestIndex(in: ys, to: end.y)

        switch (startIX, startIY, goalIX, goalIY) {
        case (let sx?, let sy?, let gx?, let gy?):
            return runOrthogonalSearch(xs: xs, ys: ys, start: (sx, sy), goal: (gx, gy), obstacles: relevantRaw, bendPenalty: bendPenalty)
        default: return nil
        }
    }

    private static func runOrthogonalSearch(
        xs: [CGFloat], ys: [CGFloat], start: (Int, Int), goal: (Int, Int), obstacles: [CGRect], bendPenalty: CGFloat
    ) -> [CGPoint]? {
        struct SearchState {
            var open: [FrontierNode]
            var bestG: [GridState: CGFloat]
            var parent: [GridState: GridState]
            var closed: Set<GridState>
            var expansions: Int
        }
        let startState = GridState(ix: start.0, iy: start.1, direction: .none)
        let seed = SearchState(
            open: [FrontierNode(state: startState, gCost: 0, fCost: manhattan(xs[start.0], ys[start.1], xs[goal.0], ys[goal.1]), bends: 0)],
            bestG: [startState: 0], parent: [:], closed: [], expansions: 0)
        enum StepOutcome {
            case continuing
            case solved([CGPoint])
            case exhausted
        }
        let result = sequence(state: seed) { state -> StepOutcome? in
            switch (state.open.isEmpty, state.expansions >= 2048) {
            case (true, _), (_, true): return .exhausted
            case (false, false):
                let bestIndex = state.open.indices.min { lhs, rhs in precedes(state.open[lhs], state.open[rhs]) } ?? 0
                let current = state.open.remove(at: bestIndex)
                state.expansions += 1
                switch (current.state.ix == goal.0 && current.state.iy == goal.1, state.closed.insert(current.state).inserted) {
                case (true, _):
                    let reversed = Array(sequence(first: current.state) { node in state.parent[node] })
                    return .solved(reversed.reversed().map { node in CGPoint(x: xs[node.ix], y: ys[node.iy]) })
                case (false, false):
                    return .continuing
                case (false, true):
                    let cx = xs[current.state.ix]
                    let cy = ys[current.state.iy]
                    let neighbors: [(Int, Int, AxisDirection)] = [
                        current.state.ix > 0 ? (current.state.ix - 1, current.state.iy, .horizontal) : nil,
                        current.state.ix + 1 < xs.count ? (current.state.ix + 1, current.state.iy, .horizontal) : nil,
                        current.state.iy > 0 ? (current.state.ix, current.state.iy - 1, .vertical) : nil,
                        current.state.iy + 1 < ys.count ? (current.state.ix, current.state.iy + 1, .vertical) : nil
                    ].compactMap(\.self)
                    neighbors.forEach { nx, ny, dir in
                        let p1 = CGPoint(x: cx, y: cy)
                        let p2 = CGPoint(x: xs[nx], y: ys[ny])
                        let nextState = GridState(ix: nx, iy: ny, direction: dir)
                        switch !state.closed.contains(nextState) && !segmentBlocked(p1, p2, by: obstacles) {
                        case false: ()
                        case true:
                            let stepLength = abs(p2.x - p1.x) + abs(p2.y - p1.y)
                            let isBend = current.state.direction != .none && current.state.direction != dir
                            let tentativeG = current.gCost + stepLength + (isBend ? bendPenalty : 0)
                            let existing = state.bestG[nextState] ?? .infinity
                            switch tentativeG + 1e-4 < existing {
                            case true:
                                state.bestG[nextState] = tentativeG
                                state.parent[nextState] = current.state
                                let h = manhattan(p2.x, p2.y, xs[goal.0], ys[goal.1])
                                state.open.append(FrontierNode(state: nextState, gCost: tentativeG, fCost: tentativeG + h, bends: current.bends + (isBend ? 1 : 0)))
                            case false: ()
                            }
                        }
                    }
                    return .continuing
                }
            }
        }.first { outcome in
            switch outcome {
            case .continuing: false
            case .solved, .exhausted: true
            }
        }
        return switch result {
        case .solved(let points)?: points
        default: nil
        }
    }

    private static func precedes(_ lhs: FrontierNode, _ rhs: FrontierNode) -> Bool {
        let eps: CGFloat = 1e-4
        return switch abs(lhs.fCost - rhs.fCost) > eps {
        case true: lhs.fCost < rhs.fCost
        case false: (lhs.bends, lhs.state.iy, lhs.state.ix, lhs.state.direction.rawValue) < (rhs.bends, rhs.state.iy, rhs.state.ix, rhs.state.direction.rawValue)
        }
    }

    private static func manhattan(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) -> CGFloat { abs(x2 - x1) + abs(y2 - y1) }

    private static func isStrictlyInside(_ point: CGPoint, _ rect: CGRect, margin: CGFloat) -> Bool {
        point.x > rect.minX + margin && point.x < rect.maxX - margin && point.y > rect.minY + margin && point.y < rect.maxY - margin
    }

    private static func segmentBlocked(_ a: CGPoint, _ b: CGPoint, by obstacles: [CGRect]) -> Bool {
        let eps: CGFloat = 0.5
        let minX = min(a.x, b.x)
        let maxX = max(a.x, b.x)
        let minY = min(a.y, b.y)
        let maxY = max(a.y, b.y)
        return obstacles.contains { rect in
            switch abs(a.y - b.y) <= eps {
            case true:
                let y = (a.y + b.y) * 0.5
                return y > rect.minY + eps && y < rect.maxY - eps && maxX > rect.minX + eps && minX < rect.maxX - eps
            case false:
                let x = (a.x + b.x) * 0.5
                return x > rect.minX + eps && x < rect.maxX - eps && maxY > rect.minY + eps && minY < rect.maxY - eps
            }
        }
    }

    private static func deduplicatedCoordinates(_ values: [CGFloat]) -> [CGFloat] {
        let sorted = values.filter(\.isFinite).sorted()
        return sorted.reduce(into: [CGFloat]()) { unique, value in
            switch unique.last {
            case let last? where abs(last - value) < 0.5: ()
            default: unique.append(value)
            }
        }
    }

    private static func nearestIndex(in sorted: [CGFloat], to target: CGFloat) -> Int? {
        sorted.indices.min { lhs, rhs in abs(sorted[lhs] - target) < abs(sorted[rhs] - target) }
    }

    private static func collapseCollinear(_ points: [CGPoint]) -> [CGPoint] {
        let deduped = points.reduce(into: [CGPoint]()) { result, point in
            switch result.last {
            case let prev? where hypot(prev.x - point.x, prev.y - point.y) < 1e-4: ()
            default: result.append(point)
            }
        }
        return deduped.reduce(into: [CGPoint]()) { result, point in
            switch result.count >= 2 {
            case true:
                let a = result[result.count - 2]
                let b = result[result.count - 1]
                let cross = (b.x - a.x) * (point.y - b.y) - (b.y - a.y) * (point.x - b.x)
                switch abs(cross) < 1e-3 {
                case true: result[result.count - 1] = point
                case false: result.append(point)
                }
            case false: result.append(point)
            }
        }
    }

    private static func buildRoute(waypoints: [CGPoint], request: GraphRouteRequest, cornerRadius: CGFloat, curvature: CGFloat, smooth: Bool) -> GraphEdgeRoute {
        let builtPath = Path { path in
            switch waypoints.first {
            case nil: ()
            case let first?:
                path.move(to: first)
                switch (request.style, waypoints.count) {
                case (.straight, _): path.addLines(waypoints)
                case (.bezier, 2):
                    let distance = hypot(request.end.x - request.start.x, request.end.y - request.start.y)
                    let handle = max(request.clearance ?? 0, distance * curvature)
                    let n1 = request.startTangent ?? request.startEdge.outwardNormal
                    let n2 = request.endTangent ?? request.endEdge.outwardNormal
                    let c1 = CGPoint(x: request.start.x + n1.dx * handle, y: request.start.y + n1.dy * handle)
                    let c2 = CGPoint(x: request.end.x + n2.dx * handle, y: request.end.y + n2.dy * handle)
                    path.addCurve(to: request.end, control1: c1, control2: c2)
                case (.bezier, _): GraphEdgeGeometry.appendSmooth(waypoints, to: &path)
                case (.orthogonal, _): GraphEdgeGeometry.appendOrthogonal(waypoints, cornerRadius: cornerRadius, to: &path)
                case (.obstacleAware, _) where smooth: GraphEdgeGeometry.appendSmooth(waypoints, to: &path)
                case (.obstacleAware, _): GraphEdgeGeometry.appendOrthogonal(waypoints, cornerRadius: cornerRadius, to: &path)
                }
            }
        }
        let anchor = builtPath.trimmedPath(from: 0, to: 0.5).currentPoint ?? request.start
        let bounds = builtPath.boundingRect
        let totalLength = waypoints.adjacentPairs().reduce(CGFloat.zero) { sum, pair in sum + hypot(pair.1.x - pair.0.x, pair.1.y - pair.0.y) }
        let bendCount = max(0, waypoints.count - 2)
        let cost = totalLength + CGFloat(bendCount) * (request.clearance ?? request.edgeStyle.obstacleClearance) * 2
        return GraphEdgeRoute(
            waypoints: waypoints, style: request.style, startEdge: request.startEdge, endEdge: request.endEdge, cornerRadius: cornerRadius, curvature: curvature, path: builtPath,
            labelAnchor: anchor, boundingBox: bounds, cost: cost)
    }
}

public struct GraphRouteCache<EdgeID: Hashable & Sendable>: Equatable, Sendable {
    private struct Entry: Equatable, Sendable {
        let request: GraphRouteRequest
        let outcome: GraphRouteOutcome
    }

    private var entries: [EdgeID: Entry] = [:]

    public init() {}

    public var count: Int { entries.count }

    public func cachedOutcome(for edgeID: EdgeID) -> GraphRouteOutcome? { entries[edgeID]?.outcome }

    public func cachedRoute(for edgeID: EdgeID) -> GraphEdgeRoute? { entries[edgeID]?.outcome.route }

    public mutating func resolve(edgeID: EdgeID, request: GraphRouteRequest) -> GraphRouteOutcome {
        switch entries[edgeID] {
        case let existing? where existing.request == request: return existing.outcome
        case let existing?:
            let outcome = GraphEdgeRouter.route(request, previous: existing.outcome.route)
            entries[edgeID] = Entry(request: request, outcome: outcome)
            return outcome
        case nil:
            let outcome = GraphEdgeRouter.route(request)
            entries[edgeID] = Entry(request: request, outcome: outcome)
            return outcome
        }
    }

    public mutating func invalidate(_ edgeIDs: some Sequence<EdgeID>) { edgeIDs.forEach { entries.removeValue(forKey: $0) } }

    public mutating func prune(keeping activeIDs: Set<EdgeID>) { entries = entries.filter { activeIDs.contains($0.key) } }

    public mutating func clear() { entries.removeAll() }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GraphEdge<Label: View>: View {
    private enum Source {
        case endpoints(start: CGPoint, end: CGPoint, startEdge: Edge, endEdge: Edge, style: GraphEdgeStyle, clearance: CGFloat?)
        case precomputed(GraphRouteOutcome, fallbackStart: CGPoint, fallbackEnd: CGPoint)
    }

    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.accessibilityDifferentiateWithoutColor) private var usesNonColorCue
    @Environment(\.canvasPlacementViewport) private var viewport
    @State private var isHovered = false

    private let source: Source
    private let isSelected: Bool
    private let requestedLineWidth: CGFloat?
    private let dash: [CGFloat]
    private let accessibilityLabel: LocalizedStringResource?
    private let color: Color?
    private let isViewportScaled: Bool
    private let action: (() -> Void)?
    private let label: Label

    public init(
        from start: CGPoint, to end: CGPoint, startEdge: Edge = .trailing, endEdge: Edge = .leading, style: GraphEdgeStyle = .bezier(), clearance: CGFloat? = nil, isSelected: Bool = false,
        lineWidth: CGFloat? = nil, dash: [CGFloat] = [], color: Color? = nil, accessibilityLabel: LocalizedStringResource? = nil, isViewportScaled: Bool = false, action: (() -> Void)? = nil,
        @ContentBuilder label: () -> Label = { EmptyView() }
    ) {
        source = .endpoints(start: start, end: end, startEdge: startEdge, endEdge: endEdge, style: style, clearance: clearance)
        self.isSelected = isSelected
        requestedLineWidth = lineWidth
        self.color = color
        self.dash = dash.filter { length in length.isFinite && length > 0 }
        self.accessibilityLabel = accessibilityLabel
        self.isViewportScaled = isViewportScaled
        self.action = action
        self.label = label()
    }

    public init(
        outcome: GraphRouteOutcome, fallbackStart: CGPoint = .zero, fallbackEnd: CGPoint = .zero, isSelected: Bool = false, lineWidth: CGFloat? = nil, dash: [CGFloat] = [], color: Color? = nil,
        accessibilityLabel: LocalizedStringResource? = nil, isViewportScaled: Bool = false, action: (() -> Void)? = nil, @ContentBuilder label: () -> Label = { EmptyView() }
    ) {
        source = .precomputed(outcome, fallbackStart: fallbackStart, fallbackEnd: fallbackEnd)
        self.isSelected = isSelected
        requestedLineWidth = lineWidth
        self.color = color
        self.dash = dash.filter { length in length.isFinite && length > 0 }
        self.accessibilityLabel = accessibilityLabel
        self.isViewportScaled = isViewportScaled
        self.action = action
        self.label = label()
    }

    public var body: some View {
        let edgeStyle = graphStyle.edge
        let resolved: (path: Path, anchor: CGPoint?, failure: GraphRouteFailure?) =
            switch source {
            case .endpoints(let start, let end, let startEdge, let endEdge, let style, let clearance):
                {
                    let geometry = GraphEdgeGeometry(start: start, end: end, startEdge: startEdge, endEdge: endEdge, style: style, clearance: clearance, edgeStyle: edgeStyle)
                    return (geometry.path, geometry.isValid ? geometry.midpoint : nil, nil)
                }()
            case .precomputed(.routed(let route), _, _):
                (route.path, route.labelAnchor, nil)
            case .precomputed(.noRoute(let failure), let fallbackStart, let fallbackEnd):
                {
                    let fallbackPath =
                        fallbackStart.isFinite && fallbackEnd.isFinite
                        ? Path { path in
                            path.move(to: fallbackStart)
                            path.addLine(to: fallbackEnd)
                        } : Path()
                    let mid = fallbackStart.isFinite && fallbackEnd.isFinite ? CGPoint(x: (fallbackStart.x + fallbackEnd.x) * 0.5, y: (fallbackStart.y + fallbackEnd.y) * 0.5) : nil
                    return (fallbackPath, mid, failure)
                }()
            }
        let adaptiveStroke: AdaptiveColor =
            switch (resolved.failure, isSelected || isHovered) {
            case (.some, _): theme.colors.warning
            case (nil, true): theme.colors.accent
            case (nil, false): theme.colors.border
            }
        let resolvedColor = color ?? adaptiveStroke.color(for: colorScheme, contrast: contrast).swiftUIColor
        let lineWidth = requestedLineWidth.flatMap { width in width.isFinite ? max(edgeStyle.minimumLineWidth, width) : nil } ?? edgeStyle.lineWidth
        let selectedMinimum = edgeStyle.selectedLineWidthMinimum ?? theme.controls.focusRingWidth
        let strokeWidth = isSelected ? max(selectedMinimum, lineWidth + edgeStyle.selectedLineWidthIncrement) : lineWidth
        let viewportScale = isViewportScaled ? CGFloat(1) : (viewport.map { max(0.001, $0.scale) } ?? 1)
        let hitWidth = max(edgeStyle.minimumHitWidth, strokeWidth * edgeStyle.hitWidthMultiplier) / viewportScale
        let hitPath = resolved.path.strokedPath(StrokeStyle(lineWidth: hitWidth))
        let strokeDash: [CGFloat] =
            switch (resolved.failure, usesNonColorCue && isSelected && dash.isEmpty) {
            case (.some, _): [theme.spacing.xs, theme.spacing.xs]
            case (nil, true): edgeStyle.selectedDashPattern ?? [theme.spacing.xxs, theme.spacing.xxs]
            case (nil, false): dash
            }
        let interactivePath = resolved.path.stroke(resolvedColor, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round, dash: strokeDash)).contentShape(hitPath)
            .onHoverIntent { admitted in isHovered = admitted }.pointerStyle(isEnabled && !suppressesPointerHover && action != nil ? .link : nil)

        ZStack {
            switch action {
            case let activate?:
                Button(action: activate) { interactivePath }.buttonStyle(.plain)
                    .accessibilityLabel(accessibilityLabel.map(Text.init) ?? Text("Connection", bundle: .module))
                    .accessibilityValue(resolved.failure.map { Text($0.label) } ?? Text(verbatim: ""), isEnabled: resolved.failure != nil)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
            case nil:
                interactivePath.allowsHitTesting(false).accessibilityHidden(resolved.failure == nil)
                    .accessibilityLabel(resolved.failure.map { Text($0.label) } ?? Text(verbatim: ""))
            }
            resolved.anchor.map { label.position($0) }
        }.layoutDirectionBehavior(.fixed)
    }
}
