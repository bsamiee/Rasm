internal import Algorithms
internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Canvas
@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

extension OffscreenWindow {
    var contacts: [ContactRecognizer] {
        func contacts(in view: NSView) -> [ContactRecognizer] { view.gestureRecognizers.compactMap { $0 as? ContactRecognizer } + view.subviews.flatMap { contacts(in: $0) } }
        layoutIfNeeded()
        return contentView.map { contacts(in: $0) } ?? []
    }
}

extension ContactRecognizer {
    func drag(from start: CGPoint, to end: CGPoint, modifiers: EventModifiers = [], cancel: Bool = false, moving: () -> Void = {}) throws {
        let down = Contact(start: start, location: start, localLocation: .zero, timestamp: 1, modifiers: modifiers)
        try #require(shouldBegin?(down) == true)
        changed?(down)
        let travel = CGSize(width: end.x - start.x, height: end.y - start.y)
        let moved = Contact(start: start, location: end, localLocation: .zero, translation: travel, timestamp: 2, duration: 1, modifiers: modifiers)
        changed?(moved)
        moving()
        ended?(cancel ? nil : moved)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct DiagramTests {
    private static let pair = GraphGroup(title: "Pair", memberNodeIDs: ["a", "b"], padding: 0, collapsedSize: CGSize(width: 120, height: 40))
    private static let outlet = GraphPortGeometry(center: CGPoint(x: 92, y: 31), edge: .trailing)

    private static func node(_ id: String, x: Int = 0, y: Int = 0) -> GraphNodeSpec<String, String, String> {
        GraphNodeSpec(
            id: id, frame: CGRect(x: x, y: y, width: 100, height: 50),
            ports: [GraphPort(id: "\(id).in", edge: .leading, kind: "value", direction: .input), GraphPort(id: "\(id).out", edge: .trailing, kind: "value", direction: .output)])
    }

    private static func edge(_ id: String, from source: String, to target: String) -> GraphEdgeSpec<String, String, String> {
        GraphEdgeSpec(id: id, sourceNodeID: source, sourcePortID: "\(source).out", targetNodeID: target, targetPortID: "\(target).in")
    }

    private static func chain(groups: [GraphGroup<String>] = []) -> GraphModel<String, String, String, String> {
        let ids = ["a", "b", "c"]
        let nodes = ids.enumerated().map { index, id in node(id, x: index * 200) }
        let edges = ids.adjacentPairs().map { source, target in edge("\(source)-\(target)", from: source, to: target) }
        return GraphModel(nodes: nodes, edges: edges, groups: groups)
    }

    // --- [CONTACTS]

    @MainActor @Test(arguments: [false, true]) func aPortDragConnectsOnlyOnReleaseAndAMarqueeCanRestoreItsBaseline(cancel: Bool) throws {
        let size = CGSize(width: 480, height: 240)
        let nodes = [("a", 40, Edge.trailing, GraphPortDirection.output), ("b", 240, Edge.leading, GraphPortDirection.input)].map { id, x, edge, direction in
            GraphNodeSpec(id: id, frame: CGRect(x: x, y: 60, width: 100, height: 50), ports: [GraphPort(id: id, edge: edge, kind: "value", direction: direction)])
        }
        var graph = GraphModel<String, String, String, String>(nodes: nodes, edges: [])
        var viewport = try #require(CanvasViewport(viewportSize: size))
        let canvas = GraphCanvas(
            model: Binding(get: { graph }, set: { graph = $0 }), viewport: Binding(get: { viewport }, set: { viewport = $0 }), connections: GraphConnections(makeEdgeID: +),
            nodeLabel: { Text(verbatim: $0.id) }, background: { _ in Color.clear }
        ) { _, _, _ in Color.blue }.graphStyle { $0.port.drag = .init(allowsSimultaneousRecognition: true, scrollsAtEdges: true) }
        let window = OffscreenWindow(size: size)
        defer { window.close() }
        window.contentView = Offscreen().host(canvas, size: size)
        let ports = window.contacts.filter { $0.drag?.allowsSimultaneousRecognition == true && $0.drag?.scrollsAtEdges == true }
        try #require(ports.count == 2)
        let a = try #require(graph.portPlacements["a"]?.center.applying(viewport.worldToViewport))
        let b = try #require(graph.portPlacements["b"]?.center.applying(viewport.worldToViewport))
        let port = ports[0]
        try port.drag(from: a, to: a)
        let first = try #require(graph.focusedPortID)
        try port.drag(from: a, to: a)
        try port.drag(from: first == "a" ? a : b, to: first == "a" ? b : a, cancel: cancel) { #expect(graph.edges.isEmpty) }
        expectNoDifference(graph.edges.map(\.id), cancel ? [] : ["ab"])
        let marquee = try #require(window.contacts.first { $0.drag?.scrollsAtEdges == true && $0.drag?.isCancellableByScrollGesture == false })
        try marquee.drag(from: CGPoint(x: 25, y: 45), to: CGPoint(x: 150, y: 120), modifiers: .shift, cancel: cancel) { #expect(graph.selection == ["a"]) }
        #expect(graph.selection == (cancel ? [] : ["a"]))
    }

    // --- [ROUTING]

    @Test(arguments: [CGFloat(1), 2, 6]) func theDashOfASelectedEdgeLeavesAGapBetweenItsRoundCaps(width: CGFloat) {
        let dash = GraphStyle.Edge().selectedDash(at: width)
        #expect(dash[1] - width >= width)
    }

    @Test(arguments: [[0, 0], [CGFloat.nan], [1e-9, 1e-9], [-3]] as [[CGFloat]]) func aDashTooShortToSeeIsASolidLine(_ pattern: [CGFloat]) {
        expectNoDifference(GraphStyle.Edge(selectedDashPattern: pattern).selectedDash(at: 2), [])
    }

    @Test(arguments: [CGFloat.nan, .infinity]) func anEdgeIsDrawnWithAClearanceThatIsNoLength(_ clearance: CGFloat) throws {
        let request = GraphRouteRequest(
            from: GraphPortGeometry(center: .zero, edge: .trailing), to: GraphPortGeometry(center: CGPoint(x: 200, y: 90), edge: .leading), relays: [CGPoint(x: 80, y: 40)], style: .orthogonal(),
            edgeStyle: GraphStyle.Edge(obstacleClearance: clearance))
        let route = try request.route().get()
        expectNoDifference(route.waypoints.filter { !$0.x.isFinite || !$0.y.isFinite }, [])
        #expect(route.cost.isFinite)
        expectNoDifference([route.start, route.end], [.zero, CGPoint(x: 200, y: 90)])
    }

    @Test func aRouteSearchThroughACrowdedGraphEndsAtItsLimit() {
        let boxes = product(0..<12, 0..<12).map { column, row in CGRect(x: 100 + 60 * column, y: 60 * row, width: 40, height: 40) }
        func route(_ limits: GraphStyle.Edge) -> Result<GraphEdgeRoute, GraphRouteFailure> {
            GraphRouteRequest(
                from: GraphPortGeometry(center: CGPoint(x: 0, y: 20), edge: .trailing), to: GraphPortGeometry(center: CGPoint(x: 900, y: 680), edge: .leading), style: .obstacleAware(clearance: 8),
                obstacles: boxes, edgeStyle: limits
            ).route()
        }
        #expect(throws: GraphRouteFailure.stepLimitReached) { try route(GraphStyle.Edge(maximumRouteSteps: 10)).get() }
        #expect(throws: Never.self) { try route(.standard).get() }
    }

    @Test func aRoundedCornerOfAnEdgeIsAnArcOfItsRadius() {
        var path = Path()
        path.move(to: .zero)
        path.addLines([.zero, CGPoint(x: 4_000, y: 0), CGPoint(x: 4_000, y: 4_000)], cornerRadius: 1_000)
        let middle = CGPoint(x: 3_000 + 1_000 * cos(CGFloat.pi / 4), y: 1_000 - 1_000 * sin(CGFloat.pi / 4))
        let stroke = path.strokedPath(StrokeStyle(lineWidth: 20))
        #expect(stroke.contains(middle))
    }

    @Test func aRouteThatStillFitsOutlivesASearchCutShort() throws {
        func request(around obstacles: [CGRect], steps: Int) -> GraphRouteRequest {
            GraphRouteRequest(
                from: GraphPortGeometry(center: .zero, edge: .trailing), to: GraphPortGeometry(center: CGPoint(x: 300, y: 100), edge: .leading), style: .obstacleAware(clearance: 8),
                obstacles: obstacles, edgeStyle: GraphStyle.Edge(maximumRouteSteps: steps))
        }
        let held = try request(around: [], steps: 100_000).route().get()
        let kept = try request(around: [CGRect(x: 100, y: 400, width: 40, height: 40)], steps: 1).route(previous: held).get()
        #expect(kept == held)
        let wall = CGRect(origin: held.labelAnchor, size: .zero).insetBy(dx: -10, dy: -10)
        #expect(throws: GraphRouteFailure.stepLimitReached) { try request(around: [wall], steps: 1).route(previous: held).get() }
    }

    private static func request(to x: CGFloat) -> GraphRouteRequest {
        GraphRouteRequest(from: GraphPortGeometry(center: .zero, edge: .trailing), to: GraphPortGeometry(center: CGPoint(x: x, y: 90), edge: .leading), style: .obstacleAware())
    }

    @Test func aCancelledRoutingPassKeepsWhatItFoundAndNoFalseFailure() async throws {
        let original = Self.request(to: 200)
        let moved = Self.request(to: 300)
        let requests = [0: original, 1: moved]
        let live = GraphRouteRequests(requests)
        let cancelled = await Task {
            Task.cancelCurrent()
            return await GraphRouteCache<Int>().resolving(live)
        }.value
        #expect(cancelled.count == 0)
        requests.forEach { id, request in #expect(cancelled.outcome(for: id, request: request) == nil) }

        let start = GraphRouteCache<Int>()
        let early = await start.resolving(GraphRouteRequests([0: original, 1: original]))
        let late = await start.resolving(GraphRouteRequests([1: moved]))
        let earlyRoute = try #require(early.outcome(for: 1, request: original)).get()
        #expect(earlyRoute.end == original.end)
        try [(early, late), (late, early)].forEach { first, second in
            var cache = start
            cache.add(first, for: live)
            #expect(cache.outcome(for: 1, request: original) == nil)
            cache.add(second, for: live)
            try requests.forEach { id, request in
                let route = try #require(cache.outcome(for: id, request: request)).get()
                #expect(route.start == request.start)
                #expect(route.end == request.end)
            }
        }
    }

    @Test func aCancelledSolveAnswersAndHoldsNothing() async {
        let request = Self.request(to: 200)
        var cache = GraphRouteCache<Int>()
        let answer = cache.resolve(edgeID: 0, request: request)
        #expect(cache.outcome(for: 0) == answer)
        cache.invalidate([0])
        #expect(cache.count == 0)
        let (answered, count) = await Task {
            Task.cancelCurrent()
            var cache = GraphRouteCache<Int>()
            let route = cache.resolve(edgeID: 0, request: request)
            return (route, cache.count)
        }.value
        #expect(count == 0)
        #expect(answered == answer)
    }

    @Test(arguments: Edge.allCases, Edge.allCases) func anOrthogonalEdgeLeavesAndMeetsItsPortsOutward(startEdge: Edge, endEdge: Edge) throws {
        let ends = [CGPoint(x: 120, y: 80), CGPoint(x: -120, y: 80), CGPoint(x: 0, y: 80), CGPoint(x: 120, y: 0), CGPoint(x: -60, y: -200)]
        try ends.forEach { end in
            let vertices = GraphRouteRequest(from: GraphPortGeometry(center: .zero, edge: startEdge), to: GraphPortGeometry(center: end, edge: endEdge), style: .orthogonal(), clearance: 10)
                .orthogonalVertices()
            let legs = vertices.adjacentPairs().map { from, to in CGVector(dx: to.x - from.x, dy: to.y - from.y) }
            func outward(_ leg: CGVector, _ edge: Edge) -> CGFloat { leg.dx * edge.outwardNormal.dx + leg.dy * edge.outwardNormal.dy }
            let orthogonal = legs.allSatisfy { leg in leg.dx == 0 || leg.dy == 0 }
            #expect(orthogonal, "to \(end)")
            try #require(legs.count >= 2, "to \(end)")
            #expect(outward(legs[0], startEdge) > 0, "to \(end)")
            #expect(outward(legs[1], startEdge) >= 0, "to \(end)")
            #expect(outward(legs[legs.count - 1], endEdge) < 0, "to \(end)")
            #expect(outward(legs[legs.count - 2], endEdge) <= 0, "to \(end)")
        }
    }

    // --- [MODEL]

    @Test(arguments: [([], ["b"]), (.shift, ["a", "b"]), (.command, ["a", "b"]), ([.command, .numericPad], ["a", "b"])] as [(EventModifiers, Set<String>)]) func aClickOnANodeSelectsIt(
        modifiers: EventModifiers, selection: Set<String>
    ) {
        var graph = Self.chain()
        graph.select("a")
        graph.select("b", modifiers: modifiers)
        expectNoDifference(graph.selection, selection)
        graph.select("b", modifiers: .command)
        expectNoDifference(graph.selection, selection.subtracting(["b"]))
    }

    @Test func aRemovedNodeTakesItsConnections() {
        var graph = Self.chain()
        let isChanged = graph.remove(nodes: ["b"])
        #expect(isChanged)
        expectNoDifference(graph.nodes.map(\.id), ["a", "c"])
        expectNoDifference(graph.edges, [])
        expectNoDifference(graph.edgeCount(for: "a.out"), 0)
        expectNoDifference(graph.portPlacements.keys.sorted(), ["a.in", "a.out", "c.in", "c.out"])
    }

    @Test func aDetachedPortTakesAConnectionAgain() {
        var graph = Self.chain()
        let refused = graph.rejection(from: "a.out", to: "b.in")
        let detached = graph.detachAll(for: "a.out")
        let accepted = graph.rejection(from: "a.out", to: "b.in")
        expectNoDifference([refused, accepted], [.duplicateEdge, nil])
        expectNoDifference(detached, 1)
        expectNoDifference(graph.incidentEdgeIDs(for: "b"), ["b-c"])
    }

    @Test func nodesMovedTogetherKeepTheirDistance() {
        var graph = Self.chain()
        let isMoved = graph.moveNodes(to: graph.origins(of: ["a", "b"], movedBy: CGVector(dx: 30, dy: -10)))
        #expect(isMoved)
        expectNoDifference(graph.nodes.map(\.frame.origin), [CGPoint(x: 30, y: -10), CGPoint(x: 230, y: -10), CGPoint(x: 400, y: 0)])
        expectNoDifference(graph.portPlacements["b.in"]?.center, CGPoint(x: 230, y: 15))
        graph.moveNodes(to: ["c": CGPoint(x: 0, y: -20)])
        expectNoDifference(Array(graph.focusableNodes), ["c", "a", "b"])
    }

    @Test func aDragAsksForNewRoutesOfTheEdgesItTouchesAlone() {
        let ids = (0..<40).map { "n\($0)" }
        let nodes = ids.enumerated().map { index, id in Self.node(id, y: 1_000 * index) }
        let edges = ids.map { id in Self.edge(id, from: id, to: id) }
        let graph = GraphModel(nodes: nodes, edges: edges)
        let settled = graph.routeRequests(edgeStyle: .standard)
        let moving = graph.routeRequests(settled, moving: ["n5": CGPoint(x: 10, y: 5000)], edgeStyle: .standard)
        expectNoDifference(Set(moving.moved.keys), ["n5"])
        expectNoDifference(Set(moving.pending.keys), ["n5"])
        expectNoDifference(moving.atRest, settled)
        expectNoDifference(moving["n5"]?.start, CGPoint(x: 110, y: 5025))
        expectNoDifference(moving["n6"], settled["n6"])
    }

    @MainActor @Test func movingAnObstacleBackBeforeTheDetourArrivesRetainsTheOriginalRoute() async throws {
        let obstacle = GraphNodeSpec<String, String, String>(id: "wall", frame: CGRect(x: 140, y: 200, width: 40, height: 40))
        let chain = Self.chain()
        var graph = GraphModel(nodes: chain.nodes + [obstacle], edges: [try #require(chain.edge(for: "a-b"))])
        let layout = GraphArrangement<String, String, String, String>()
        let settled = layout.routes(of: graph, edgeStyle: .standard).requests
        let original = try #require(settled["a-b"])
        var cache = await GraphRouteCache<String>().resolving(settled)
        let route = try #require(cache.outcome(for: "a-b", request: original)).get()
        expectNoDifference([route.start, route.end], [CGPoint(x: 100, y: 25), CGPoint(x: 200, y: 25)])

        let blocked = graph.routeRequests(settled, moving: ["wall": CGPoint(x: 130, y: 5)], edgeStyle: .standard)
        expectNoDifference(Set(blocked.moved.keys), ["a-b"])
        let detour = try #require(blocked["a-b"])
        expectNoDifference(detour.obstacles, [CGRect(x: 130, y: 5, width: 40, height: 40)])
        let late = await cache.resolving(blocked)
        #expect(late.count == 1)
        let restored = graph.routeRequests(settled, moving: ["wall": obstacle.frame.origin], edgeStyle: .standard)
        expectNoDifference(restored.moved, [:])
        graph.setFocus(node: "a", port: "a.out")
        let focused = layout.routes(of: graph, edgeStyle: .standard).requests
        #expect(restored == focused)
        cache.add(late, for: focused)
        expectNoDifference(cache.outcome(for: "a-b", request: original), .success(route))
        #expect(cache.outcome(for: "a-b", request: detour) == nil)
        let viewport = try #require(CanvasViewport(viewportSize: CGSize(width: 300, height: 60)))
        let visible = graph.visibleEdgeIDs(in: viewport.region, requests: focused, margin: 0) { id, request in cache.outcome(for: id, request: request) }
        expectNoDifference(visible, ["a-b"])
        let pending = await cache.resolving(focused)
        #expect(pending.count == 0)
    }

    @Test func reverseConnectionStartResolvesSourceBeforeTargetUnderAsymmetricPolicy() throws {
        let scalar = GraphNodeSpec(id: "s", frame: CGRect(x: 0, y: 0, width: 80, height: 40), ports: [GraphPort(id: "s.out", edge: .trailing, kind: "scalar", direction: .output)])
        let vector = GraphNodeSpec(id: "v", frame: CGRect(x: 200, y: 0, width: 80, height: 40), ports: [GraphPort(id: "v.in", edge: .leading, kind: "vector", direction: .input)])
        let graph = GraphModel<String, String, String, String>(nodes: [scalar, vector])
        let policy = GraphConnectionPolicy<String>(areKindsCompatible: { source, target in source == "scalar" && target == "vector" })
        let oriented = try graph.validateConnection(from: "v.in", to: "s.out", policy: policy).get()
        expectNoDifference([oriented.sourceNode, oriented.sourcePort, oriented.targetNode, oriented.targetPort], ["s", "s.out", "v", "v.in"])
    }

    @Test(
        arguments: [
            ("a corner of the box around it", CGRect(x: 1, y: 1, width: 0.2, height: 0.2), []), ("a strip through its middle", CGRect(x: -2, y: -0.1, width: 4, height: 0.2), ["square"]),
            ("a strip past its point", CGRect(x: -0.1, y: 1.5, width: 0.2, height: 1), [])
        ] as [(String, CGRect, Set<String>)]) func aMarqueeOverATurnedNodeTakesItWhereTheyMeet(name: String, marquee: CGRect, taken: Set<String>) throws
    {
        let square = GraphNodeSpec<String, String, String>(id: "square", frame: CGRect(x: -1, y: -1, width: 2, height: 2), ports: [])
        let group = GraphGroup(title: "Closed", memberNodeIDs: ["hidden"], isCollapsed: true)
        let graph = GraphModel<String, String, String, String>(nodes: [square, GraphNodeSpec(id: "hidden", frame: square.frame, ports: [])], groups: [group])
        let turned = try #require(CanvasViewport(rotation: .degrees(45)))
        expectNoDifference(graph.nodes(touching: marquee, in: turned), taken, name)
    }

    @Test func measuredPortOffsetsSurviveNodeTranslation() throws {
        var graph = Self.chain()
        let node = try #require(graph.node(for: "a"))
        graph.applyMeasuredPorts(["a.out": Self.outlet])
        expectNoDifference(graph.portPlacements["a.out"]?.center, Self.outlet.center)
        expectNoDifference(graph.measured(["a.out": GraphPortGeometry(center: CGPoint(x: 92.2, y: 31), edge: .trailing)], of: node, within: 0.5), nil)
        let adjusted = try #require(graph.measured(["a.out": GraphPortGeometry(center: CGPoint(x: 95, y: 31), edge: .trailing)], of: node, within: 0.5))
        expectNoDifference(adjusted.portPlacements["a.out"]?.center, CGPoint(x: 95, y: 31))
        graph.moveNodes(to: ["a": CGPoint(x: 50, y: -20)])
        expectNoDifference(graph.portPlacements["a.out"]?.center, CGPoint(x: 142, y: 11))
    }

    @Test func aPortNoLongerMeasuredReturnsToItsDeclaredPlace() throws {
        var graph = Self.chain()
        let offset = GraphPortGeometry(center: CGPoint(x: 4, y: 9), edge: .leading)
        graph.applyMeasuredPorts(["a.in": offset, "a.out": Self.outlet])
        let node = try #require(graph.node(for: "a"))
        let withdrawn = try #require(graph.measured(["a.in": offset], of: node, within: 0.5))
        expectNoDifference(["a.in", "a.out"].map { id in withdrawn.portPlacements[id]?.center }, [CGPoint(x: 4, y: 9), CGPoint(x: 100, y: 25)])
    }

    @MainActor @Test func duplicatedPortAnchorsFallBackWithoutDroppingOtherMeasurements() throws {
        let graph = Self.chain()
        let node = try #require(graph.node(for: "a"))
        let inlet = try #require(graph.port(for: "a.in"))
        let outlet = try #require(graph.port(for: "a.out"))
        var measured: [String: GraphPortGeometry] = [:]
        let ports = HStack(spacing: 0) {
            GraphPortView(inlet, diameter: 10)
            GraphPortView(inlet, diameter: 10)
            GraphPortView(outlet, diameter: 10)
        }.graphConnections(for: String.self) { placements in Color.clear.onChange(of: placements, initial: true) { measured = placements } }
        let host = Offscreen().host(ports, size: CGSize(width: 30, height: 10))
        try withExtendedLifetime(host) {
            expectNoDifference(measured.keys.sorted(), ["a.out"])
            let updated = try #require(graph.measured(measured, of: node, within: 0.5))
            expectNoDifference(updated.portPlacements["a.in"]?.center, CGPoint(x: 0, y: 25))
            expectNoDifference(updated.portPlacements["a.out"]?.center, CGPoint(x: 25, y: 5))
        }
    }

    @Test func aReplacementPortAtTheSameIDDiscardsTheOldGeometryAndConnectionPolicy() throws {
        var graph = Self.chain()
        graph.detachAll(for: "a.out")
        graph.applyMeasuredPorts(["a.out": Self.outlet])
        let old = try #require(graph.port(for: "a.out"))
        let destination = try #require(graph.port(for: "b.in"))
        expectNoDifference(old.connection(to: destination)?.source, "a.out")
        var node = try #require(graph.node(for: "a"))
        node.ports = [GraphPort(id: "a.out", edge: .bottom, kind: "value", direction: .input)]
        graph.updateOrAppend([node])
        expectNoDifference(graph.portPlacements["a.out"]?.center, CGPoint(x: 50, y: 50))
        let result = graph.connect(id: "wire", from: "a.out", to: "b.in")
        expectNoDifference(result, .failure(.incompatibleDirection))
        expectNoDifference(graph.incidentEdgeIDs(for: "a"), [])
    }

    @Test func keyboardFocusFollowsWhereNodesAndPortsStand() {
        let nodes = [("bottom", 300), ("top", 0)].map { id, y in
            GraphNodeSpec(
                id: id, frame: CGRect(x: 0, y: y, width: 100, height: 50), ports: [GraphPort(id: "\(id).in", edge: .leading, kind: "value"), GraphPort(id: "\(id).out", edge: .trailing, kind: "value")]
            )
        }
        var graph = GraphModel<String, String, String, String>(nodes: nodes)
        expectNoDifference(graph.nodes.map(\.id), ["bottom", "top"])
        expectNoDifference([nil, "top", "bottom"].map { id in graph.nextFocusableNode(from: id, wrapping: false) }, ["top", "bottom", nil])
        expectNoDifference([nil, "bottom", "top"].map { id in graph.nextFocusableNode(from: id, direction: -1, wrapping: false) }, ["bottom", "top", nil])
        expectNoDifference(graph.nextFocusablePort(from: nil), "top.in")
        graph.applyMeasuredPorts(["top.out": GraphPortGeometry(center: CGPoint(x: 50, y: 0), edge: .top)])
        expectNoDifference([nil, "top.out", "top.in"].map { id in graph.nextFocusablePort(from: id) }, ["top.out", "top.in", "bottom.in"])
        expectNoDifference(Array(graph.focusableNodes), ["top", "bottom"])
    }

    @Test(
        arguments: [
            ("c.out", "a.in", GraphConnectionRejection.cycleDisallowed), ("b.out", "b.in", .selfLinkDisallowed), ("a.in", "b.in", .incompatibleDirection), ("a.out", "b.in", .duplicateEdge),
            ("a.out", "c.in", nil)
        ] as [(String, String, GraphConnectionRejection?)]) func aPortUnderTheWireSaysWhyItRefuses(source: String, target: String, reason: GraphConnectionRejection?) throws
    {
        let graph = Self.chain()
        let point = try #require(graph.portPlacements[target]).center
        expectNoDifference(graph.rejection(near: point, from: source, in: CanvasViewport()), reason)
        expectNoDifference(graph.rejection(near: CGPoint(x: point.x, y: point.y + 40), from: source, in: CanvasViewport()), nil)
    }

    @Test func aCollapsedGroupHidesAndDeselectsItsNodesUntilItOpens() throws {
        var graph = Self.chain(groups: [Self.pair])
        graph.setSelection(["a", "c"])
        let viewport = try #require(CanvasViewport(viewportSize: CGSize(width: 800, height: 400)))
        let shown = [true, false].map { isCollapsed in
            graph.setCollapsed(isCollapsed, for: Self.pair.id)
            return (graph.visibleNodeIDs(in: viewport.region), Array(graph.focusableNodes))
        }
        expectNoDifference(shown.map(\.0), [["c"], ["a", "b", "c"]])
        expectNoDifference(shown.map(\.1), [["c"], ["a", "b", "c"]])
        expectNoDifference(graph.selection, ["c"])
    }

    @Test func aConnectionOfACollapsedGroupStartsAtItsCardAndOneInsideItIsNotDrawn() {
        var graph = Self.chain(groups: [Self.pair])
        graph.setCollapsed(true, for: Self.pair.id)
        expectNoDifference(graph.edges.map { edge in graph.routeRequest(for: edge)?.start }, [nil, CGPoint(x: 120, y: 20)])
    }

    // --- [DOCUMENT]

    @MainActor @Test func aHeldNudgeIsOneStepBackAndOneForward() {
        let undoManager = UndoManager()
        var graph = Self.chain()
        graph.setSelection(["a"])
        let document = GraphDocument<String, String, String, String>().attached(
            to: Binding(get: { graph }, set: { next in graph = next }), .constant(CanvasViewport()), limits: .unlimited, undoManager: undoManager)
        func nudge(_ phase: KeyPress.Phases) -> CGFloat? { document.nudge(by: CGVector(dx: 24, dy: 0), holding: .rightArrow, phase: phase) ? graph.node(for: "a")?.frame.minX : nil }
        let places = [nudge(.down), nudge(.repeat), nudge(.repeat)]
        expectNoDifference(places, [24, 48, 72])
        document.endNudge()
        let orphan = nudge(.repeat)
        expectNoDifference(orphan, nil)
        undoManager.undo()
        expectNoDifference(graph.node(for: "a")?.frame.minX, 0)
        undoManager.redo()
        expectNoDifference(graph.node(for: "a")?.frame.minX, 72)
    }

    @MainActor @Test func aRefusedMoveRegistersNeitherARepeatNorAnUndo() {
        let undo = UndoManager()
        var graph = Self.chain()
        graph.select("b")
        var proposals: [CGPoint?] = []
        let binding = Binding(get: { graph }, set: { next in proposals.append(next.node(for: "b")?.frame.origin) })
        let document = GraphDocument<String, String, String, String>().attached(to: binding, .constant(CanvasViewport()), limits: .unlimited, undoManager: undo)
        let accepted = [KeyPress.Phases.down, .repeat].map { phase in document.nudge(by: CGVector(dx: 12, dy: 0), holding: .rightArrow, phase: phase) }
        expectNoDifference(accepted, [false, false])
        expectNoDifference(proposals, [CGPoint(x: 212, y: 0)])
        #expect(!undo.canUndo)
    }

    @MainActor @Test func aRotorEntryRevealsItsNodeWhereItStandsNow() throws {
        let start = try #require(CanvasViewport(viewportSize: CGSize(width: 300, height: 200)))
        var (graph, viewport) = (Self.chain(groups: [Self.pair]), start)
        let document = GraphDocument<String, String, String, String>().attached(
            to: Binding(get: { graph }, set: { next in graph = next }), Binding(get: { viewport }, set: { next in viewport = next }), limits: .unlimited, undoManager: nil)
        graph.moveNodes(to: ["a": CGPoint(x: 900, y: 700)])
        document.reveal("a")
        #expect(viewport.visibleWorldBounds().contains(CGRect(x: 900, y: 700, width: 100, height: 50)))
        graph.setCollapsed(true, for: Self.pair.id)
        viewport = start
        ["a", "gone"].forEach { id in document.reveal(id) }
        expectNoDifference(viewport, start)
    }

    @Test func aNodeOutsideTheViewIsBroughtIntoIt() throws {
        let viewport = try #require(CanvasViewport(viewportSize: CGSize(width: 300, height: 200)))
        let node = CGRect(x: 900, y: 700, width: 100, height: 50)
        #expect(viewport.revealing(node, within: nil).visibleWorldBounds().contains(node))
        expectNoDifference(viewport.revealing(CGRect(x: 10, y: 10, width: 100, height: 50), within: nil), viewport)
    }

    // --- [LANES]

    @Test func aMergeOpensATrackThatEndsWhereBothBranchesMeet() {
        let history: [(id: String, parents: [String])] = [("merge", ["main", "topic"]), ("topic", ["root"]), ("main", ["root"]), ("root", [])]
        let rows = CommitGraphLayout(history, id: \.id, parents: \.parents).rows
        expectNoDifference(rows.map(\.track.column), [0, 1, 0, 0])
        expectNoDifference(rows.map { $0.passing.map(\.column) }, [[], [0], [1], []])
        expectNoDifference(rows.map { $0.parents.map(\.column) }, [[0, 1], [1], [0], []])
        expectNoDifference(rows.map { $0.ending.map(\.column) }, [[], [], [], [1]])
        expectNoDifference(rows.map(\.isContinued), [false, true, true, true])
    }

    @Test func aHistoryWithManyBranchesStaysInsideItsColumns() {
        let branches = (1...500).map { id in (id: id, parents: [Int]()) }
        let history = [(id: 0, parents: branches.map(\.id))] + branches
        let layout = CommitGraphLayout(history, id: \.id, parents: \.parents, maximumColumns: 8)
        expectNoDifference(layout.rows[0].hiddenParentCount, 492)
        expectNoDifference(layout.rows.count, 501)
        #expect(layout.columnCount <= 9)
    }
}
