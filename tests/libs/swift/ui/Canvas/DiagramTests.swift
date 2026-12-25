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
}
