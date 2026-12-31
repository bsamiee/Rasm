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
        let relays: [CGPoint]
        let clearance: CGFloat
        let searchMargin: CGFloat
        let cornerRadius: CGFloat
        let bendPenalty: CGFloat
    }

    fileprivate let constraints: Constraints
    public let source: GraphPortGeometry
    public let target: GraphPortGeometry
    public let waypoints: [CGPoint]
    public let style: GraphEdgeStyle
    public let cornerRadius: CGFloat
    public let curvature: CGFloat
    public let path: Path
    public let labelAnchor: CGPoint
    public let boundingBox: CGRect
    public let cost: CGFloat

    public var start: CGPoint { source.center }
    public var end: CGPoint { target.center }
}

public struct GraphRouteRequest: Equatable, Hashable, Sendable {
    private static let splineScale: CGFloat = 1 / 6

    public let source: GraphPortGeometry
    public let target: GraphPortGeometry
    public let relays: [CGPoint]
    public let style: GraphEdgeStyle
    public let clearance: CGFloat?
    public let obstacles: [CGRect]
    public private(set) var edgeStyle: GraphStyle.Edge

    public init(
        from source: GraphPortGeometry, to target: GraphPortGeometry, relays: [CGPoint] = [], style: GraphEdgeStyle = .bezier(), clearance: CGFloat? = nil, obstacles: [CGRect] = [],
        edgeStyle: GraphStyle.Edge = .standard
    ) {
        self.source = source
        self.target = target
        self.relays = relays.filter(\.isFinite)
        self.style = style
        self.clearance = Self.validClearance(clearance)
        self.obstacles = obstacles.filter(\.isFiniteNonEmpty).map(\.standardized).sorted { lhs, rhs in (lhs.minX, lhs.minY, lhs.maxX, lhs.maxY) < (rhs.minX, rhs.minY, rhs.maxX, rhs.maxY) }
        self.edgeStyle = edgeStyle
    }

    public var start: CGPoint { source.center }
    public var end: CGPoint { target.center }

    private var anchors: [CGPoint] { ([start] + relays + [end]).chunked(by: ==).compactMap(\.first) }
    var extent: CGRect { Self.bounds(of: anchors) }

    private var lead: CGFloat? {
        switch style {
        case .obstacleAware(_, let requested, _): Self.validClearance(requested) ?? clearance ?? edgeStyle.portClearance
        default: clearance
        }
    }

    private var constraints: GraphEdgeRoute.Constraints {
        let radius: CGFloat? =
            switch style {
            case .orthogonal(let radius), .obstacleAware(let radius, _, false): radius
            case .straight, .bezier, .obstacleAware: 0
            }
        let cornerRadius = [radius, edgeStyle.orthogonalCornerRadius].compacted().first { $0.isFinite } ?? 0
        let distance = lead ?? edgeStyle.portClearance
        return .init(
            relays: relays, clearance: distance, searchMargin: edgeStyle.searchMargin, cornerRadius: max(0, cornerRadius), bendPenalty: Self.validClearance(edgeStyle.bendPenalty) ?? distance * 2)
    }

    private var curvature: CGFloat {
        switch style {
        case .bezier(let requested):
            let preferred = [requested, edgeStyle.curvature].compacted().first(where: \.isFinite) ?? 0
            return max(0, preferred, edgeStyle.minimumCurvature.isFinite ? edgeStyle.minimumCurvature : 0)
        case .obstacleAware(_, _, true): return Self.splineScale
        default: return 0
        }
    }

    private var minimumHandle: CGFloat {
        switch style {
        case .bezier: clearance ?? 0
        case .orthogonal, .straight, .obstacleAware: 0
        }
    }

    var reach: CGRect {
        switch style {
        case .straight: extent
        case .orthogonal: Self.bounds(of: routeOrthogonalThroughRelays())
        case .bezier: Self.bounds(of: chain([start], cubics(through: anchors, curvature: curvature).lazy.flatMap { [$0.control1, $0.control2, $0.end] }))
        case .obstacleAware(_, _, let smooth): Self.corridor(along: anchors, clearance: lead, smooth: smooth, edgeStyle: edgeStyle).union(Self.bounds(of: routeOrthogonalThroughRelays()))
        }
    }

    public func styled(by edgeStyle: GraphStyle.Edge) -> Self {
        var styled = self
        styled.edgeStyle = edgeStyle
        return styled
    }

    func orthogonalVertices() -> [CGPoint] {
        let (startEdge, endEdge) = (source.edge, target.edge)
        let delta = CGVector(dx: abs(end.x - start.x), dy: abs(end.y - start.y))
        func distance(for edge: Edge) -> CGFloat {
            let span = edge.isHorizontal ? delta.dx : delta.dy
            return lead ?? (span > 0 ? span : max(delta.dx, delta.dy)) / 4
        }
        let startLead = distance(for: startEdge)
        let endLead = distance(for: endEdge)
        let (outward, inward) = (startEdge.outwardNormal, endEdge.outwardNormal)
        let (exit, entry) = (source.lead(startLead), target.lead(endLead))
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

    static func corridor(along points: [CGPoint], clearance requested: CGFloat?, smooth: Bool, edgeStyle: GraphStyle.Edge) -> CGRect {
        let support = edgeStyle.searchMargin + (validClearance(requested) ?? edgeStyle.portClearance) * 1.5
        let search = bounds(of: points).insetBy(dx: -support, dy: -support)
        let handle = smooth ? max(search.width, search.height) * Self.splineScale : 0
        return search.insetBy(dx: -handle, dy: -handle)
    }

    static func bounds(of points: some Sequence<CGPoint>) -> CGRect { points.reduce(.null) { bounds, point in bounds.union(CGRect(origin: point, size: .zero)) } }

    private func cubics(through vertices: [CGPoint], curvature: CGFloat) -> [(control1: CGPoint, control2: CGPoint, end: CGPoint)] {
        vertices.indices.dropLast().map { index in
            let (p0, p1, p2, p3) = (vertices[max(0, index - 1)], vertices[index], vertices[index + 1], vertices[min(vertices.count - 1, index + 2)])
            let (handle, scale) = (max(minimumHandle, hypot(p2.x - p1.x, p2.y - p1.y) * curvature), Self.splineScale)
            let c1 = index == 0 ? source.lead(handle) : CGPoint(x: p1.x + (p2.x - p0.x) * scale, y: p1.y + (p2.y - p0.y) * scale)
            let c2 = index + 2 == vertices.count ? target.lead(handle) : CGPoint(x: p2.x - (p3.x - p1.x) * scale, y: p2.y - (p3.y - p1.y) * scale)
            return (c1, c2, p2)
        }
    }

    private static func validClearance(_ proposed: CGFloat?) -> CGFloat? { proposed.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
}

extension GraphRouteRequest {
    private enum Interruption: Error, Equatable {
        case cancelled
        case failed(GraphRouteFailure)
    }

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

    // --- [ROUTING]

    public func route(previous: GraphEdgeRoute? = nil) -> Result<GraphEdgeRoute, GraphRouteFailure> { route(previous: previous) { false } ?? .failure(.noFeasiblePath) }

    func route(previous: GraphEdgeRoute?, isCancelled: @escaping () -> Bool) -> Result<GraphEdgeRoute, GraphRouteFailure>? {
        switch style {
        case _ where !start.isFinite || !end.isFinite: .failure(.invalidEndpoints)
        case .straight, .bezier: .success(buildRoute(waypoints: anchors))
        case .orthogonal: .success(buildRoute(waypoints: routeOrthogonalThroughRelays()))
        case .obstacleAware: routeObstacleAware(previous: previous, isCancelled: isCancelled)
        }
    }

    func preview() -> Result<GraphEdgeRoute, GraphRouteFailure> {
        switch style {
        case .obstacleAware where start.isFinite && end.isFinite: .success(buildRoute(waypoints: routeOrthogonalThroughRelays(), styled: false))
        case .bezier, .orthogonal, .straight, .obstacleAware: route()
        }
    }

    private func routeOrthogonalThroughRelays() -> [CGPoint] {
        let usesEdgeNormals = source.tangent == source.edge.outwardNormal && target.tangent == target.edge.outwardNormal
        var throughAnchors: [CGPoint] {
            let clearance = constraints.clearance
            let entry = target.lead(clearance)
            let anchors = [source.lead(clearance)] + relays + [entry]
            let stitched: [CGPoint] = anchors.adjacentPairs().flatMap { from, to -> [CGPoint] in [from, CGPoint(x: to.x, y: from.y)] }
            return [start] + stitched + [entry, end]
        }
        let vertices =
            switch (relays.isEmpty, usesEdgeNormals) {
            case (true, true): orthogonalVertices()
            default: throughAnchors
            }
        return Self.collapseCollinear(vertices, preserving: Set(relays))
    }

    private func routeObstacleAware(previous: GraphEdgeRoute?, isCancelled: @escaping () -> Bool) -> Result<GraphEdgeRoute, GraphRouteFailure>? {
        let constraints = self.constraints
        let clearanceBand = constraints.clearance / 2
        let (exit, entry) = (source.lead(constraints.clearance), target.lead(constraints.clearance))
        let inflated = obstacles.map { $0.insetBy(dx: -clearanceBand, dy: -clearanceBand) }.filter(\.isFiniteNonEmpty)
        let legs = ([exit] + relays + [entry]).adjacentPairs().filter { from, to in from != to }
        func retained() -> GraphEdgeRoute? {
            previous.flatMap { prior in
                let isSameLink = prior.source == source && prior.target == target && prior.style == style && prior.constraints == constraints
                let valid = isSameLink && !prior.waypoints.adjacentPairs().contains { from, to in Self.segmentBlocked(from, to, by: inflated) }
                return valid && !Self.intersects(prior.path, obstacles: obstacles, clearance: clearanceBand) ? prior : nil
            }
        }
        switch (exit.isFinite && entry.isFinite, Self.segmentBlocked(start, exit, by: inflated), Self.segmentBlocked(entry, end, by: inflated)) {
        case (false, _, _): return .failure(.invalidEndpoints)
        case (_, true, _): return .failure(.endpointObstructed(isSource: true))
        case (_, _, true): return .failure(.endpointObstructed(isSource: false))
        case (true, false, false):
            do throws(Interruption) {
                let last = legs.count - 1
                let first = Direction(from: start, to: exit)
                let pending = (legs: legs.enumerated().makeIterator(), steps: max(0, edgeStyle.maximumRouteSteps), incoming: first)
                let searched = sequence(state: pending) { search -> Result<[CGPoint], Interruption>? in
                    search.legs.next().map { index, leg in
                        let outgoing = index == last ? Direction(from: entry, to: end) : .unspecified
                        let answer = Self.shortestOrthogonalLeg(
                            from: leg.0, to: leg.1, incoming: search.incoming, outgoing: outgoing, obstacles: inflated, constraints: constraints, steps: search.steps, isCancelled: isCancelled)
                        return answer.map { points, visited in
                            search.steps -= visited
                            search.incoming = points.suffix(2).adjacentPairs().first.map { from, to in Direction(from: from, to: to) } ?? search.incoming
                            return points
                        }
                    }
                }
                let completed = try searched.map { outcome throws(Interruption) in try outcome.get().dropFirst() }
                let waypoints = Self.collapseCollinear([start, exit] + completed.joined() + [end], preserving: Set(relays + [exit, entry]))
                let styled = buildRoute(waypoints: waypoints)
                let candidate =
                    (styled.curvature > 0 || styled.cornerRadius > 0) && Self.intersects(styled.path, obstacles: obstacles, clearance: clearanceBand)
                    ? buildRoute(waypoints: waypoints, styled: false) : styled
                return .success(
                    retained().flatMap { prior in
                        let closeCost = prior.cost <= candidate.cost + edgeStyle.hysteresisMargin
                        return prior.cornerRadius == candidate.cornerRadius && prior.curvature == candidate.curvature && closeCost ? prior : nil
                    } ?? candidate)
            } catch {
                return switch error {
                case .cancelled: nil
                case .failed(.stepLimitReached): retained().map { .success($0) } ?? .failure(.stepLimitReached)
                case .failed(let failure): .failure(failure)
                }
            }
        }
    }

    // --- [SEARCH]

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
        from start: CGPoint, to end: CGPoint, incoming: Direction, outgoing: Direction, obstacles: [CGRect], constraints: GraphEdgeRoute.Constraints, steps: Int, isCancelled: @escaping () -> Bool
    ) -> Result<([CGPoint], Int), Interruption> {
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
        let goal = (xs.partitioningIndex { $0 >= end.x }, ys.partitioningIndex { $0 >= end.y })
        let origin = GridState(ix: source.0, iy: source.1, direction: incoming)
        let first = FrontierNode(state: origin, gCost: 0, fCost: manhattan(start, end), bends: 0)
        let seed = (open: Heap([first]), best: [origin: CGFloat.zero], parent: [GridState: GridState]())
        let visits = sequence(state: seed) { search -> Result<[CGPoint], Interruption>? in
            switch search.open.popMin() {
            case _ where isCancelled(): return .failure(.cancelled)
            case nil: return .failure(.failed(.noFeasiblePath))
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
                    let distance = manhattan(point, target)
                    let cost = current.gCost + distance + CGFloat(bends) * constraints.bendPenalty
                    switch cost {
                    case ..<search.best[next, default: .infinity] where !Self.segmentBlocked(point, target, by: nearby):
                        search.best[next] = cost
                        search.parent[next] = current.state
                        let estimate = cost + manhattan(target, end)
                        search.open.insert(FrontierNode(state: next, gCost: cost, fCost: estimate, bends: current.bends + bends))
                    default: ()
                    }
                }
                return .success([])
            }
        }
        let resolved = zip(0..<steps, visits).first { _, outcome in outcome != .success([]) }
        return resolved.map { index, outcome in outcome.map { points in (points, index + 1) } } ?? .failure(.failed(.stepLimitReached))
    }

    private static func manhattan(_ a: CGPoint, _ b: CGPoint) -> CGFloat { abs(b.x - a.x) + abs(b.y - a.y) }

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

    // --- [GEOMETRY]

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
            return fixed || Self.bends(vertices[index - 1], at: point, toward: vertices[index + 1]) ? point : nil
        }
    }

    private func buildRoute(waypoints: [CGPoint], styled: Bool = true) -> GraphEdgeRoute {
        let constraints = self.constraints
        let cornerRadius = styled ? constraints.cornerRadius : 0
        let curvature = styled ? self.curvature : 0
        let builtPath = Path { path in
            switch style {
            case .straight: path.addLines(waypoints)
            case .obstacleAware where curvature > 0, .bezier:
                path.move(to: start)
                cubics(through: waypoints, curvature: curvature).forEach { path.addCurve(to: $0.end, control1: $0.control1, control2: $0.control2) }
            case .orthogonal, .obstacleAware: path.addLines(waypoints, cornerRadius: cornerRadius, preserving: Set(constraints.relays))
            }
        }
        let (anchor, bounds) =
            switch waypoints.count {
            case ...1: (start, extent)
            default: (builtPath.trimmedPath(from: 0, to: 0.5).currentPoint ?? start, builtPath.boundingRect)
            }
        let totalLength = waypoints.adjacentPairs().reduce(CGFloat.zero) { sum, pair in sum + hypot(pair.1.x - pair.0.x, pair.1.y - pair.0.y) }
        let bendCount = waypoints.indices.dropFirst().dropLast().count { index in Self.bends(waypoints[index - 1], at: waypoints[index], toward: waypoints[index + 1]) }
        let cost = totalLength + CGFloat(bendCount) * constraints.bendPenalty
        return GraphEdgeRoute(
            constraints: constraints, source: source, target: target, waypoints: waypoints, style: style, cornerRadius: cornerRadius, curvature: curvature, path: builtPath, labelAnchor: anchor,
            boundingBox: bounds, cost: cost)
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
}
