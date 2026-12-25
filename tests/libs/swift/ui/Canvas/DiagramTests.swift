internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

struct DiagramTests {
    @Test(arguments: [CGFloat(1), 2, 6]) func theDashOfASelectedEdgeLeavesAGapBetweenItsRoundCaps(width: CGFloat) {
        let dash = GraphStyle.Edge().selectedDash(at: width)
        #expect(dash[1] - width >= width)
    }

    @Test func aRouteSearchThroughACrowdedGraphEndsAtItsLimit() {
        let boxes = (0..<12).flatMap { column in (0..<12).map { row in CGRect(x: 100 + 60 * column, y: 60 * row, width: 40, height: 40) } }
        func route(_ limits: GraphStyle.Edge) -> GraphRouteOutcome {
            GraphEdgeRouter.route(GraphRouteRequest(start: CGPoint(x: 0, y: 20), end: CGPoint(x: 900, y: 680), style: .obstacleAware(clearance: 8), obstacles: boxes, edgeStyle: limits))
        }
        expectNoDifference(route(GraphStyle.Edge(maximumRouteSteps: 10)).failure, .stepLimitReached)
        #expect(route(.standard).route != nil)
    }

    @Test func aRoundedCornerOfAnEdgeIsAnArcOfItsRadius() {
        var path = Path()
        path.move(to: .zero)
        GraphEdgeGeometry.appendOrthogonal([.zero, CGPoint(x: 40, y: 0), CGPoint(x: 40, y: 40)], cornerRadius: 10, to: &path)
        let middle = CGPoint(x: 30 + 10 * cos(CGFloat.pi / 4), y: 10 - 10 * sin(CGFloat.pi / 4))
        let stroke = path.strokedPath(StrokeStyle(lineWidth: 0.2))
        #expect(stroke.contains(middle))
    }
}
