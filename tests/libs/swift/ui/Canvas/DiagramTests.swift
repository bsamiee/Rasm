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
}
