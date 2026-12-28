internal import Algorithms
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Interface
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

struct DiagramTests {
    private static let pair = GraphGroup(title: "Pair", memberNodeIDs: ["a", "b"], padding: 0, collapsedSize: CGSize(width: 120, height: 40))

    private static func chain(groups: [GraphGroup<String>] = []) -> GraphModel<String, String, String, String> {
        let nodes = ["a", "b", "c"].enumerated().map { index, id in
            GraphNodeSpec(
                id: id, frame: CGRect(x: 200 * index, y: 0, width: 100, height: 50),
                ports: [GraphPort(id: "\(id).in", edge: .leading, kind: "value", direction: .input), GraphPort(id: "\(id).out", edge: .trailing, kind: "value", direction: .output)])
        }
        return GraphModel(
            nodes: nodes,
            edges: [
                GraphEdgeSpec(id: "a-b", sourceNodeID: "a", sourcePortID: "a.out", targetNodeID: "b", targetPortID: "b.in"),
                GraphEdgeSpec(id: "b-c", sourceNodeID: "b", sourcePortID: "b.out", targetNodeID: "c", targetPortID: "c.in")
            ], groups: groups)
    }

    @Test(arguments: [CGFloat(1), 2, 6]) func theDashOfASelectedEdgeLeavesAGapBetweenItsRoundCaps(width: CGFloat) {
        let dash = GraphStyle.Edge().selectedDash(at: width)
        #expect(dash[1] - width >= width)
    }

    @Test(arguments: [[0, 0], [CGFloat.nan], [1e-9, 1e-9], [-3]] as [[CGFloat]]) func aDashTooShortToSeeIsASolidLine(_ pattern: [CGFloat]) {
        expectNoDifference(GraphStyle.Edge(selectedDashPattern: pattern).selectedDash(at: 2), [])
    }

    @Test(arguments: [CGFloat.nan, .infinity]) func anEdgeIsDrawnWithAClearanceThatIsNoLength(_ clearance: CGFloat) throws {
        let request = GraphRouteRequest(start: .zero, end: CGPoint(x: 200, y: 90), relays: [CGPoint(x: 80, y: 40)], style: .orthogonal(), edgeStyle: GraphStyle.Edge(obstacleClearance: clearance))
        let route = try GraphEdgeRouter.route(request).get()
        #expect(route.waypoints.allSatisfy { point in point.x.isFinite && point.y.isFinite } && route.cost.isFinite)
        expectNoDifference([route.start, route.end], [.zero, CGPoint(x: 200, y: 90)])
    }

    @Test func aRouteSearchThroughACrowdedGraphEndsAtItsLimit() {
        let boxes = product(0..<12, 0..<12).map { column, row in CGRect(x: 100 + 60 * column, y: 60 * row, width: 40, height: 40) }
        func route(_ limits: GraphStyle.Edge) -> Result<GraphEdgeRoute, GraphRouteFailure> {
            GraphEdgeRouter.route(GraphRouteRequest(start: CGPoint(x: 0, y: 20), end: CGPoint(x: 900, y: 680), style: .obstacleAware(clearance: 8), obstacles: boxes, edgeStyle: limits))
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
    }

    @Test func aDragAsksForNewRoutesOfTheEdgesItTouchesAlone() {
        let ids = (0..<40).map { "n\($0)" }
        let nodes = ids.enumerated().map { index, id in
            GraphNodeSpec(
                id: id, frame: CGRect(x: 0, y: 1000 * index, width: 100, height: 50),
                ports: [GraphPort(id: "\(id).in", edge: .leading, kind: "value", direction: .input), GraphPort(id: "\(id).out", edge: .trailing, kind: "value", direction: .output)])
        }
        let edges = ids.map { GraphEdgeSpec(id: $0, sourceNodeID: $0, sourcePortID: "\($0).out", targetNodeID: $0, targetPortID: "\($0).in") }
        let graph = GraphModel(nodes: nodes, edges: edges)
        let settled = graph.routeRequests(edgeStyle: .standard)
        let moving = graph.routeRequests(settled, moving: ["n5": CGPoint(x: 10, y: 5000)], edgeStyle: .standard)
        expectNoDifference(Set(moving.moved.keys), ["n5"])
        expectNoDifference(moving["n5"]?.start, CGPoint(x: 110, y: 5025))
        expectNoDifference(moving["n6"], settled["n6"])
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

    @Test func aNodeOutsideTheViewIsBroughtIntoIt() throws {
        let viewport = try #require(CanvasViewport(viewportSize: CGSize(width: 300, height: 200)))
        let node = CGRect(x: 900, y: 700, width: 100, height: 50)
        #expect(viewport.revealing(node, within: nil).visibleWorldBounds().contains(node))
        expectNoDifference(viewport.revealing(CGRect(x: 10, y: 10, width: 100, height: 50), within: nil), viewport)
    }

    @Test func aCollapsedGroupHidesAndDeselectsItsNodesUntilItOpens() throws {
        var graph = Self.chain(groups: [Self.pair])
        graph.setSelection(["a", "c"])
        let viewport = try #require(CanvasViewport(viewportSize: CGSize(width: 800, height: 400)))
        let shown = [true, false].map { isCollapsed in
            graph.setCollapsed(isCollapsed, for: Self.pair.id)
            return graph.visibleNodeIDs(in: viewport.region)
        }
        expectNoDifference(shown, [["c"], ["a", "b", "c"]])
        expectNoDifference(graph.selection, ["c"])
    }

    @Test func aConnectionOfACollapsedGroupStartsAtItsCardAndOneInsideItIsNotDrawn() {
        var graph = Self.chain(groups: [Self.pair])
        graph.setCollapsed(true, for: Self.pair.id)
        expectNoDifference(graph.edges.map { edge in graph.routeRequest(for: edge)?.start }, [nil, CGPoint(x: 120, y: 20)])
    }

    @Test func aCancelledRoutingPassKeepsWhatItFoundAndNoFalseFailure() async throws {
        func request(to x: CGFloat) -> GraphRouteRequest { GraphRouteRequest(start: .zero, end: CGPoint(x: x, y: 90), style: .obstacleAware()) }
        let original = request(to: 200)
        let moved = request(to: 300)
        let requests = [0: original, 1: moved]
        let live = GraphRouteRequests(requests)
        let cancelled = Task {
            do { try await Task.waitForCancellation() } catch {
                var cache = GraphRouteCache<Int>()
                _ = cache.resolve(edgeID: 0, request: original)
                let found = await cache.resolving(live)
                return [cache.count, found.count]
            }
        }
        cancelled.cancel()
        #expect(await cancelled.value == [0, 0])

        let start = GraphRouteCache<Int>()
        let early = await start.resolving(GraphRouteRequests([0: original, 1: original]))
        let late = await start.resolving(GraphRouteRequests([1: moved]))
        try #require(early.cachedRoute(for: 1)?.end == original.end)
        try [(early, late), (late, early)].forEach { first, second in
            var cache = start
            cache.add(first, for: live)
            #expect(cache.cachedOutcome(for: 1, request: original) == nil)
            cache.add(second, for: live)
            try requests.forEach { id, request in
                let route = try #require(cache.cachedOutcome(for: id, request: request)).get()
                #expect(route.start == request.start)
                #expect(route.end == request.end)
            }
        }
    }

    @Test(arguments: Edge.allCases, Edge.allCases) func anOrthogonalEdgeLeavesAndMeetsItsPortsOutward(startEdge: Edge, endEdge: Edge) {
        let ends = [CGPoint(x: 120, y: 80), CGPoint(x: -120, y: 80), CGPoint(x: 0, y: 80), CGPoint(x: 120, y: 0), CGPoint(x: -60, y: -200)]
        ends.forEach { end in
            let vertices = GraphRouteRequest(start: .zero, end: end, startEdge: startEdge, endEdge: endEdge, style: .orthogonal(), clearance: 10).orthogonalVertices()
            let legs = vertices.adjacentPairs().map { from, to in CGVector(dx: to.x - from.x, dy: to.y - from.y) }
            func outward(_ leg: CGVector, _ edge: Edge) -> CGFloat { leg.dx * edge.outwardNormal.dx + leg.dy * edge.outwardNormal.dy }
            #expect(legs.allSatisfy { $0.dx == 0 || $0.dy == 0 }, "to \(end)")
            #expect(outward(legs[0], startEdge) > 0 && outward(legs[1], startEdge) >= 0, "to \(end)")
            #expect(outward(legs[legs.count - 1], endEdge) < 0 && outward(legs[legs.count - 2], endEdge) <= 0, "to \(end)")
        }
    }

    @Test func aMergeOpensALaneThatEndsWhereBothBranchesMeet() {
        let history: [(id: String, parents: [String])] = [("merge", ["main", "topic"]), ("topic", ["root"]), ("main", ["root"]), ("root", [])]
        let rows = LaneLayout(history, id: \.id, parents: \.parents).rows
        expectNoDifference(rows.map(\.lane.column), [0, 1, 0, 0])
        expectNoDifference(rows.map { $0.passing.map(\.column) }, [[], [0], [1], []])
        expectNoDifference(rows.map { $0.parents.map(\.column) }, [[0, 1], [1], [0], []])
        expectNoDifference(rows.map { $0.ending.map(\.column) }, [[], [], [], [1]])
        expectNoDifference(rows.map(\.isContinued), [false, true, true, true])
    }

    @Test func aHistoryWithManyBranchesStaysInsideItsColumns() {
        let branches = (1...500).map { id in (id: id, parents: [Int]()) }
        let history = [(id: 0, parents: branches.map(\.id))] + branches
        let layout = LaneLayout(history, id: \.id, parents: \.parents, maximumColumns: 8)
        expectNoDifference(layout.rows[0].hiddenParentCount, 492)
        expectNoDifference(layout.rows.count, 501)
        #expect(layout.columnCount <= 9)
    }
}
