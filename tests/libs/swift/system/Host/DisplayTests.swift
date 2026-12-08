import CoreGraphics
import CustomDump
import Testing

@testable import Host

// --- [CONSTANTS] -----------------------------------------------------------------------

private let acceptedRightThirdCases: [(CGSize, CGPoint)] = [
    (CGSize(width: 800, height: 1080), CGPoint(x: 1120, y: 0)),
    (CGSize(width: 640, height: 500), CGPoint(x: 1280, y: 0)),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Test
func clockwiseDisplayOrderCrossesAnExteriorGapBeforeEnteringTheCenter() {
    let size = CGSize(width: 1920, height: 1080)
    let displays = (0..<9).map { index in
        let column = index % 3
        let row = index / 3
        let x = column == 2 && row < 2 ? 4600 : column * 1920
        return Display(
            id: CGDirectDisplayID(index + 1),
            bounds: CGRect(origin: CGPoint(x: x, y: row * 1080), size: size),
            pixelSize: size,
            scaleFactor: 1,
            refreshRate: nil,
            isMain: index == 0,
            isBuiltIn: false,
            isAsleep: false,
            isOnline: true,
            rotation: 0,
        )
    }
    let ids = DesktopGeometry.clockwise(displays.reversed()).map(\.id)
    let expected: [CGDirectDisplayID] = [1, 2, 3, 6, 9, 8, 7, 4, 5]
    expectNoDifference(ids, expected)
}

@Test(arguments: acceptedRightThirdCases)
func acceptedSnapSizePreservesTheTargetOriginExceptOnGrowingAxes(size: CGSize, origin: CGPoint) throws {
    let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let target = CGRect(x: 1280, y: 0, width: 640, height: 1080)
    let region = CGRect(x: 2.0 / 3, y: 0, width: 1.0 / 3, height: 1)
    let arrangement = try #require(WindowArrangement.resolve(.snapRegion(region), in: screen))
    let startsInRightThird = arrangement.frame == target
    try #require(startsInRightThird)
    let accepted = try #require(arrangement.frame(accepting: size))
    expectNoDifference(accepted, CGRect(origin: origin, size: size))
}
