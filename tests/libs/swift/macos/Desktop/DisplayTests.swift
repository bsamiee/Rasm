internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Tagged
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct DisplayTests {
    @Test func clockwiseDisplayOrderCrossesAnExteriorGapBeforeEnteringTheCenter() throws {
        let size = CGSize(width: 1920, height: 1080)
        let displays = (0..<9).map { index in
            let column = index % 3
            let row = index / 3
            let x = column == 2 && row < 2 ? 4600 : column * 1920
            return Display(unobstructed: .init(id: Display.ID(rawValue: CGDirectDisplayID(index + 1)), bounds: CGRect(origin: CGPoint(x: x, y: row * 1080), size: size), isMain: index == 0))
        }
        let first = try #require(displays.first { display in display.id == 1 })
        let ordered = sequence(first: first) { current in displays.reversed().display(.next, from: current.id) }.prefix(displays.count).map(\.id)
        expectNoDifference(ordered, [1, 2, 3, 6, 9, 8, 7, 4, 5])
    }

    @Test func neighborAndContainingResolveSyntheticDisplayLayouts() {
        let left = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true))
        let right = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080)))
        let sleeping = Display(unobstructed: .init(id: 3, bounds: right.bounds, isAsleep: true))
        let overflowing = Display(unobstructed: .init(id: 4, bounds: CGRect(x: CGFloat.greatestFiniteMagnitude, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 1080)))
        let displays = [sleeping, right, overflowing, left]
        let east = DisplaySelector.direction(direction: .right)

        expectNoDifference(displays.display(east, from: left.id, wraps: false)?.id, 2)
        expectNoDifference(displays.display(east, from: right.id, wraps: false), nil)
        expectNoDifference(displays.display(east, from: right.id)?.id, 1)
        expectNoDifference(displays.display(.index(slot: 3), from: left.id), nil)
        expectNoDifference(displays.display(holding: CGRect(x: 1800, y: 100, width: 1200, height: 500))?.id, 2)
    }

    @Test func stepSupportsBackwardDirectionNoWrapAndSmallLayouts() {
        let left = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true))
        let right = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080)))
        let pair = [right, left]

        expectNoDifference(pair.display(.previous, from: 1, wraps: false), nil)
        expectNoDifference(pair.display(.previous, from: 1)?.id, 2)
        expectNoDifference(pair.display(.next, from: 99, order: .rows), nil)
        expectNoDifference(pair.display(holding: .zero), nil)
        expectNoDifference(pair.display(holding: .infinite), nil)
        expectNoDifference(pair.display(holding: CGRect(x: Double.nan, y: 0, width: 100, height: 100)), nil)
    }

    @Test func edgeSnappingUsesPhysicalCornersAndExcludesTheMenuBarFromPreviews() throws {
        let withMenuBar = Display(configuration: .init(id: 3, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)), usableBounds: CGRect(x: 0, y: 30, width: 1440, height: 870))
        let topRight = try #require(EdgeSnap(at: CGPoint(x: 1439, y: 1), on: withMenuBar))
        expectNoDifference(topRight.region, WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 0))
        expectNoDifference(topRight.edge, .up)

        let maximized = try #require(EdgeSnap(at: CGPoint(x: 720, y: 10), on: withMenuBar))
        expectNoDifference(maximized.region, WindowPlacement.gridRegion())
        expectNoDifference(maximized.frame, withMenuBar.usableBounds)

        let suppressedTop = EdgeSnap(at: CGPoint(x: 720, y: 10), on: withMenuBar, policy: EdgeSnap.Policy(edges: [.left, .right, .down]))
        expectNoDifference(suppressedTop, nil)

        let compoundBottomLeft = try #require(EdgeSnap(at: CGPoint(x: 20, y: 894), on: withMenuBar, mode: .areas(EdgeSnap.Area.halvesAndThirds)))
        expectNoDifference(compoundBottomLeft.region, WindowPlacement.gridRegion(columns: 2))
        expectNoDifference(compoundBottomLeft.edge, .down)
    }

    @Test(arguments: [
        (CGRect(x: 1512, y: -458, width: 2560, height: 1440), CGRect(x: 1512, y: -458, width: 2560, height: 1409)),
        (CGRect(x: 0, y: 0, width: 2560, height: 1440), CGRect(x: 0, y: 0, width: 2560, height: 1409)), (CGRect(x: 0, y: 0, width: 1920, height: 1080), CGRect(x: 0, y: 0, width: 1920, height: 1049))
    ]) func theFreeAreaKeepsItsMarginsWhileAppKitStillReportsTheOldPlaceOrSize(frame: CGRect, visibleFrame: CGRect) {
        let main = Display.Configuration(id: 2, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440), isMain: true)
        expectNoDifference(main.display(frame: frame, visibleFrame: visibleFrame)?.usableBounds, CGRect(x: 0, y: 31, width: 2560, height: 1409))
    }

    @Test func theNotchLiesBetweenItsTwoFreeAreasAndSplitsTheMenuBar() throws {
        let configuration = Display.Configuration(id: 1, bounds: CGRect(x: 100, y: 50, width: 1512, height: 982))
        let frame = CGRect(x: -1512, y: 200, width: 1512, height: 982)
        let areas = (left: CGRect(x: -1512, y: 1150, width: 663, height: 32), right: CGRect(x: -663, y: 1150, width: 663, height: 32))
        let display = try #require(configuration.display(frame: frame, visibleFrame: CGRect(x: -1512, y: 270, width: 1512, height: 880), safeAreaInsets: PaddingInsets(top: 32), besideNotch: areas))
        expectNoDifference(display.usableBounds, CGRect(x: 100, y: 82, width: 1512, height: 880))
        expectNoDifference(display.notch, CGRect(x: 763, y: 50, width: 186, height: 32))
        let clearance = MenuBarClearance(displayID: 1, menuBarHeight: 32, leftOccupiedMaxX: 500, rightOccupiedMinX: 1300, notch: 763..<949)
        expectNoDifference(clearance.clearSpans, [500..<763, 949..<1300])
        expectNoDifference(clearance.clearSpan, 949..<1300)
        expectNoDifference(MenuBarClearance(displayID: 1, menuBarHeight: 32, leftOccupiedMaxX: 900, rightOccupiedMinX: 1300, notch: 763..<949).clearSpans, [949..<1300])
        expectNoDifference(MenuBarClearance(displayID: 1, menuBarHeight: 32, leftOccupiedMaxX: 1400, rightOccupiedMinX: 1300).clearSpans, [])
    }
}
