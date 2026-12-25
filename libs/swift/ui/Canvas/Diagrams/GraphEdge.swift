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
            labelAnchor: labelAnchor.applying(transform), boundingBox: boundingBox.applying(transform), cost: cost)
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
        func unit(_ vector: CGVector) -> CGVector? {
            let length = hypot(vector.dx, vector.dy)
            return length.isFinite && length > 1e-6 ? CGVector(dx: vector.dx / length, dy: vector.dy / length) : nil
        }
        self.startTangent = startTangent.flatMap(unit)
        self.endTangent = endTangent.flatMap(unit)
        self.relays = relays.filter(\.isFinite)
        self.style = style
        self.clearance = clearance.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.obstacles = obstacles.filter(\.isFiniteNonEmpty).map(\.standardized).sorted { lhs, rhs in (lhs.minX, lhs.minY, lhs.maxX, lhs.maxY) < (rhs.minX, rhs.minY, rhs.maxX, rhs.maxY) }
        self.edgeStyle = edgeStyle
    }

    var extent: CGRect { Self.bounds(of: [start] + relays + [end]) }

    static func bounds(of points: some Sequence<CGPoint>) -> CGRect { points.reduce(.null) { bounds, point in bounds.union(CGRect(origin: point, size: .zero)) } }

    static func clearance(_ proposed: CGFloat?, default fallback: CGFloat) -> CGFloat { max(2, proposed.flatMap { $0.isFinite ? $0 : nil } ?? fallback) }
}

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
                case .obstacleAware(_, _, true): Self.appendSmooth(orthogonalVertices(), to: &path)
                case .orthogonal(let cornerRadius), .obstacleAware(let cornerRadius, _, false):
                    let vertices = orthogonalVertices()
                    let radius = cornerRadius.flatMap { value in value.isFinite ? max(0, value) : nil } ?? edgeStyle.orthogonalCornerRadius
                    Self.appendOrthogonal(vertices, cornerRadius: radius, to: &path)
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
                    let handle = 4 * (CGFloat(2).squareRoot() - 1) / 3
                    let toward = { (point: CGPoint) in CGPoint(x: point.x + (corner.x - point.x) * handle, y: point.y + (corner.y - point.y) * handle) }
                    path.addLine(to: start)
                    path.addCurve(to: end, control1: toward(start), control2: toward(end))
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

    func cachedOutcome(for edgeID: EdgeID, request: GraphRouteRequest) -> GraphRouteOutcome? { entries[edgeID].flatMap { $0.request == request ? $0.outcome : nil } }

    public mutating func resolve(edgeID: EdgeID, request: GraphRouteRequest) -> GraphRouteOutcome {
        switch cachedOutcome(for: edgeID, request: request) {
        case let outcome?: return outcome
        case nil:
            let outcome = GraphEdgeRouter.route(request, previous: cachedRoute(for: edgeID))
            entries[edgeID] = Task.isCancelled ? entries[edgeID] : Entry(request: request, outcome: outcome)
            return outcome
        }
    }

    @concurrent func resolving(_ requests: [EdgeID: GraphRouteRequest]) async -> Self {
        var updated = self
        updated.prune(keeping: Set(requests.keys))
        return requests.lazy.prefix { _ in !Task.isCancelled }.reduce(into: updated) { cache, entry in _ = cache.resolve(edgeID: entry.key, request: entry.value) }
    }

    func adding(_ found: Self, since started: Self) -> Self {
        var merged = self
        merged.entries.merge(found.entries.filter { id, _ in entries[id] == started.entries[id] }) { _, resolved in resolved }
        return merged
    }

    public mutating func invalidate(_ edgeIDs: some Sequence<EdgeID>) { edgeIDs.forEach { entries.removeValue(forKey: $0) } }

    public mutating func prune(keeping activeIDs: Set<EdgeID>) { entries = entries.filter { activeIDs.contains($0.key) } }

    public mutating func clear() { entries.removeAll() }
}

public struct GraphEdge<Label: View>: View {
    private enum Source {
        case endpoints(start: CGPoint, end: CGPoint, startEdge: Edge, endEdge: Edge, style: GraphEdgeStyle, clearance: CGFloat?)
        case precomputed(GraphRouteOutcome, fallbackStart: CGPoint, fallbackEnd: CGPoint)
    }

    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.accessibilityDifferentiateWithoutColor) private var usesNonColorCue
    @Environment(\.canvasPlacementViewport) private var viewport
    @Environment(\.layoutDirection) private var layoutDirection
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
            case .precomputed(.routed(let route), _, _): (route.path, route.labelAnchor, nil)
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
        let ink = color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(adaptiveStroke)
        let lineWidth = requestedLineWidth.flatMap { width in width.isFinite ? max(edgeStyle.minimumLineWidth, width) : nil } ?? edgeStyle.lineWidth
        let selectedMinimum = edgeStyle.selectedLineWidthMinimum ?? theme.controls.focusRingWidth
        let strokeWidth = isSelected ? max(selectedMinimum, lineWidth + edgeStyle.selectedLineWidthIncrement) : lineWidth
        let viewportScale = isViewportScaled ? CGFloat(1) : (viewport.map { max(0.001, $0.scale) } ?? 1)
        let hitWidth = max(edgeStyle.minimumHitWidth, strokeWidth * edgeStyle.hitWidthMultiplier) / viewportScale
        let strokeDash: [CGFloat] =
            switch (resolved.failure, usesNonColorCue && isSelected && dash.isEmpty) {
            case (.some, _): [theme.spacing.xs, theme.spacing.xs]
            case (nil, true): edgeStyle.selectedDash(at: strokeWidth)
            case (nil, false): dash
            }
        let interactivePath = resolved.path.stroke(ink, style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round, dash: strokeDash)).contentShape(
            resolved.path.stroke(style: StrokeStyle(lineWidth: hitWidth))
        ).onHoverIntent { admitted in isHovered = admitted }.pointerStyle(isEnabled && !suppressesPointerHover && action != nil ? .link : nil)

        ZStack {
            switch action {
            case let activate?:
                Button(action: activate) { interactivePath }.buttonStyle(.plain).accessibilityLabel(accessibilityLabel.map(Text.init) ?? Text("Connection", bundle: .module)).accessibilityValue(
                    resolved.failure.map { Text($0.label) } ?? Text(verbatim: ""), isEnabled: resolved.failure != nil
                ).accessibilityAddTraits(isSelected ? .isSelected : [])
            case nil: interactivePath.allowsHitTesting(false).accessibilityHidden(resolved.failure == nil).accessibilityLabel(resolved.failure.map { Text($0.label) } ?? Text(verbatim: ""))
            }
            resolved.anchor.map { label.environment(\.layoutDirection, layoutDirection).position($0) }
        }.environment(\.layoutDirection, .leftToRight)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum GraphEdgeRouter: Sendable {
    private enum AxisDirection: Int, Hashable, Sendable {
        case unspecified = 0
        case horizontal = 1
        case vertical = 2
    }

    private struct GridState: Hashable, Sendable {
        let ix: Int
        let iy: Int
        let direction: AxisDirection
    }

    private struct FrontierNode: Comparable, Sendable {
        let state: GridState
        let gCost: CGFloat
        let fCost: CGFloat
        let bends: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.fCost, lhs.bends, lhs.state.iy, lhs.state.ix, lhs.state.direction.rawValue, lhs.gCost) < (rhs.fCost, rhs.bends, rhs.state.iy, rhs.state.ix, rhs.state.direction.rawValue, rhs.gCost)
        }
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
                let clearance = GraphRouteRequest.clearance(requestedClearance ?? request.clearance, default: request.edgeStyle.obstacleClearance)
                return routeObstacleAware(request: request, previous: previous, cornerRadius: resolvedRadius, clearance: clearance, smooth: smooth)
            }
        }
    }

    static func preview(_ request: GraphRouteRequest) -> GraphRouteOutcome {
        switch request.style {
        case .obstacleAware where request.start.isFinite && request.end.isFinite:
            .routed(buildRoute(waypoints: routeOrthogonalThroughRelays(request: request), request: request, cornerRadius: 0, curvature: 0, smooth: false))
        default: route(request)
        }
    }

    private static func routeOrthogonalThroughRelays(request: GraphRouteRequest) -> [CGPoint] {
        switch request.relays.isEmpty {
        case true:
            let base = GraphEdgeGeometry(
                start: request.start, end: request.end, startEdge: request.startEdge, endEdge: request.endEdge, style: request.style, clearance: request.clearance, edgeStyle: request.edgeStyle)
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

    private static func routeObstacleAware(request: GraphRouteRequest, previous: GraphEdgeRoute?, cornerRadius: CGFloat, clearance: CGFloat, smooth: Bool) -> GraphRouteOutcome {
        let obstacles = request.obstacles
        let clearanceBand = clearance / 2
        func offset(_ point: CGPoint, normal: CGVector) -> CGPoint { CGPoint(x: point.x.addingProduct(normal.dx, clearance), y: point.y.addingProduct(normal.dy, clearance)) }
        let exit = offset(request.start, normal: request.startTangent ?? request.startEdge.outwardNormal)
        let entry = offset(request.end, normal: request.endTangent ?? request.endEdge.outwardNormal)
        let inflated = obstacles.map { $0.insetBy(dx: -clearanceBand, dy: -clearanceBand) }.filter(\.isFiniteNonEmpty)
        let legs = ([exit] + request.relays + [entry]).adjacentPairs()
        switch (exit.isFinite && entry.isFinite, segmentBlocked(request.start, exit, by: inflated), segmentBlocked(entry, request.end, by: inflated)) {
        case (false, _, _): return .noRoute(.invalidEndpoints)
        case (_, true, _): return .noRoute(.endpointObstructed(isSource: true))
        case (_, _, true): return .noRoute(.endpointObstructed(isSource: false))
        case (true, false, false):
            do throws(GraphRouteFailure) {
                let completed = try legs.map { leg throws(GraphRouteFailure) in
                    try shortestOrthogonalLeg(
                        from: leg.0, to: leg.1, obstacles: inflated, searchMargin: request.edgeStyle.routingMargin, bendPenalty: clearance * 2,
                        steps: max(1, request.edgeStyle.maximumRouteSteps / legs.count))
                }
                let waypoints = collapseCollinear([request.start] + completed.joined() + [request.end], preserving: Set(request.relays + [exit, entry]))
                let styled = buildRoute(waypoints: waypoints, request: request, cornerRadius: cornerRadius, curvature: 0, smooth: smooth)
                let candidate =
                    (smooth || cornerRadius > 0) && intersects(styled.path, obstacles: obstacles, clearance: clearanceBand)
                    ? buildRoute(waypoints: waypoints, request: request, cornerRadius: 0, curvature: 0, smooth: false) : styled
                return .routed(
                    previous.flatMap { prior in
                        let sameAttachment = prior.start == request.start && prior.end == request.end && prior.startEdge == request.startEdge && prior.endEdge == request.endEdge
                        let sameShape = prior.style == request.style && prior.cornerRadius == candidate.cornerRadius && request.relays.allSatisfy(prior.waypoints.contains)
                        let closeCost = prior.cost <= candidate.cost + request.edgeStyle.hysteresisMargin
                        return sameAttachment && sameShape && closeCost && !intersects(prior.path, obstacles: obstacles, clearance: clearanceBand) ? prior : nil
                    } ?? candidate)
            } catch { return .noRoute(error) }
        }
    }

    private static func intersects(_ path: Path, obstacles: [CGRect], clearance: CGFloat) -> Bool {
        let overlap = path.boundingRect.insetBy(dx: -clearance, dy: -clearance)
        let region = path.cgPath.copy(strokingWithWidth: clearance * 2, lineCap: .round, lineJoin: .round, miterLimit: 0)
        return obstacles.contains { obstacle in obstacle.intersects(overlap) && region.intersects(Path(obstacle).cgPath) }
    }

    private static func shortestOrthogonalLeg(from start: CGPoint, to end: CGPoint, obstacles: [CGRect], searchMargin: CGFloat, bendPenalty: CGFloat, steps: Int) throws(GraphRouteFailure) -> [CGPoint]
    {
        let search = GraphRouteRequest.bounds(of: [start, end]).insetBy(dx: -searchMargin, dy: -searchMargin)
        let nearby = obstacles.filter { $0.intersects(search) }
        func coordinates(_ a: CGFloat, _ b: CGFloat, _ lower: KeyPath<CGRect, CGFloat>, _ upper: KeyPath<CGRect, CGFloat>) -> [CGFloat] {
            let extent = search[keyPath: lower]...search[keyPath: upper]
            let stops = nearby.flatMap { [$0[keyPath: lower], $0[keyPath: upper]] }
            return Set([a, b, extent.lowerBound, extent.upperBound] + stops.filter(extent.contains)).sorted()
        }
        let xs = coordinates(start.x, end.x, \.minX, \.maxX)
        let ys = coordinates(start.y, end.y, \.minY, \.maxY)
        let source = (xs.partitioningIndex { $0 >= start.x }, ys.partitioningIndex { $0 >= start.y })
        let target = (xs.partitioningIndex { $0 >= end.x }, ys.partitioningIndex { $0 >= end.y })
        switch xs.indices.contains(source.0) && ys.indices.contains(source.1) && xs.indices.contains(target.0) && ys.indices.contains(target.1) {
        case true: ()
        case false: throw .noFeasiblePath
        }
        return try runOrthogonalSearch(xs: xs, ys: ys, start: source, goal: target, obstacles: nearby, bendPenalty: bendPenalty, steps: steps).get()
    }

    private static func runOrthogonalSearch(
        xs: [CGFloat], ys: [CGFloat], start: (Int, Int), goal: (Int, Int), obstacles: [CGRect], bendPenalty: CGFloat, steps: Int
    ) -> Result<[CGPoint], GraphRouteFailure> {
        let origin = GridState(ix: start.0, iy: start.1, direction: .unspecified)
        let first = FrontierNode(state: origin, gCost: 0, fCost: manhattan(xs[start.0], ys[start.1], xs[goal.0], ys[goal.1]), bends: 0)
        let seed = (open: Heap([first]), best: [origin: CGFloat.zero], parent: [GridState: GridState]())
        return sequence(state: seed) { search -> Result<[CGPoint], GraphRouteFailure>? in
            switch Task.isCancelled ? nil : search.open.popMin() {
            case nil: return .failure(.noFeasiblePath)
            case let current? where current.gCost != search.best[current.state]: return .success([])
            case let current? where current.state.ix == goal.0 && current.state.iy == goal.1:
                let parents = search.parent
                return .success(sequence(first: current.state) { parents[$0] }.reversed().map { CGPoint(x: xs[$0.ix], y: ys[$0.iy]) })
            case let current?:
                let point = CGPoint(x: xs[current.state.ix], y: ys[current.state.iy])
                let neighbors: [(Int, Int, AxisDirection)] = [
                    (current.state.ix - 1, current.state.iy, .horizontal), (current.state.ix + 1, current.state.iy, .horizontal), (current.state.ix, current.state.iy - 1, .vertical),
                    (current.state.ix, current.state.iy + 1, .vertical)
                ]
                neighbors.filter { x, y, _ in xs.indices.contains(x) && ys.indices.contains(y) }.forEach { x, y, direction in
                    let next = GridState(ix: x, iy: y, direction: direction)
                    let target = CGPoint(x: xs[x], y: ys[y])
                    let bend = current.state.direction != .unspecified && current.state.direction != direction
                    let cost = current.gCost + manhattan(point.x, point.y, target.x, target.y) + (bend ? bendPenalty : 0)
                    let better = cost + 1e-4 < search.best[next, default: .infinity] && !segmentBlocked(point, target, by: obstacles)
                    (better ? next : nil).map { node in
                        search.best[node] = cost
                        search.parent[node] = current.state
                        let estimate = cost + manhattan(target.x, target.y, xs[goal.0], ys[goal.1])
                        search.open.insert(FrontierNode(state: node, gCost: cost, fCost: estimate, bends: current.bends + (bend ? 1 : 0)))
                    }
                }
                return .success([])
            }
        }.prefix(steps).first { $0 != .success([]) } ?? .failure(.stepLimitReached)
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

    private static func collapseCollinear(_ points: [CGPoint], preserving preserved: Set<CGPoint> = []) -> [CGPoint] {
        points.reduce(into: [CGPoint]()) { result, point in
            switch result.last {
            case point?: break
            case let last? where result.count > 1:
                let prior = result[result.count - 2]
                let cross = (last.x - prior.x) * (point.y - last.y) - (last.y - prior.y) * (point.x - last.x)
                let direction = (last.x - prior.x) * (point.x - last.x) + (last.y - prior.y) * (point.y - last.y)
                let index = abs(cross) < 1e-3 && direction >= 0 && !preserved.contains(last) ? result.endIndex - 1 : result.endIndex
                result.replaceSubrange(index..., with: CollectionOfOne(point))
            default: result.append(point)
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
            waypoints: waypoints, style: request.style, startEdge: request.startEdge, endEdge: request.endEdge, cornerRadius: cornerRadius, curvature: curvature, path: builtPath, labelAnchor: anchor,
            boundingBox: bounds, cost: cost)
    }
}
