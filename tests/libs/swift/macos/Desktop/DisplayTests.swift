import CoreGraphics
import CustomDump
import Foundation
import Testing
import WindowLayout

@testable import Desktop

// --- [FIXTURES] ------------------------------------------------------------------------

private func makeDisplay(id: CGDirectDisplayID, bounds: CGRect, isMain: Bool = false) -> Display {
    Display(
        id: id,
        bounds: bounds,
        pixelSize: bounds.size,
        scaleFactor: 1,
        refreshRate: nil,
        isMain: isMain,
        isBuiltIn: false,
        isAsleep: false,
        isOnline: true,
        rotation: 0,
    )
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct DisplayTests {
    @Test
    func graphicsStatusAndDesktopErrorBridgeCoreGraphicsErrors() {
        let status = GraphicsStatus(.cannotComplete)
        expectNoDifference(GraphicsStatus.errorDomain, String(reflecting: CGError.self))
        expectNoDifference(status.errorCode, Int(CGError.cannotComplete.rawValue))
        expectNoDifference(status.name, "kCGErrorCannotComplete")

        let error = DesktopError(subject: "display", reason: .graphics(status)) as NSError
        expectNoDifference(error.userInfo[NSUnderlyingErrorKey] as? GraphicsStatus, status)
    }

    @Test
    func clockwiseDisplayOrderCrossesAnExteriorGapBeforeEnteringTheCenter() throws {
        let size = CGSize(width: 1920, height: 1080)
        let displays = (0..<9).map { index in
            let column = index % 3
            let row = index / 3
            let x = column == 2 && row < 2 ? 4600 : column * 1920
            return makeDisplay(
                id: CGDirectDisplayID(index + 1),
                bounds: CGRect(origin: CGPoint(x: x, y: row * 1080), size: size),
                isMain: index == 0,
            )
        }
        let first = try #require(displays.first { display in display.id == 1 })
        let ordered: [CGDirectDisplayID] = Array(
            sequence(first: first) { current in
                Display.step(.forward, from: current.id, in: displays.reversed(), order: .clockwise)
            }
            .prefix(9)
            .map(\.id)
        )
        expectNoDifference(ordered, [1, 2, 3, 6, 9, 8, 7, 4, 5])
    }

    @Test
    func neighborAndContainingResolveSyntheticDisplayLayouts() {
        let left = makeDisplay(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true)
        let right = makeDisplay(id: 2, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080))
        let displays = [right, left]

        expectNoDifference(left.neighbor(toward: .right, in: displays, wraps: false)?.id, 2)
        expectNoDifference(right.neighbor(toward: .right, in: displays, wraps: false)?.id, nil)
        expectNoDifference(right.neighbor(toward: .right, in: displays, wraps: true)?.id, 1)

        expectNoDifference(Display.containing(CGRect(x: 100, y: 100, width: 400, height: 300), in: displays)?.id, 1)
        expectNoDifference(Display.containing(CGRect(x: 1800, y: 100, width: 1200, height: 500), in: displays)?.id, 2)
        expectNoDifference(Display.containing(.zero, in: displays), nil)
    }

    @Test
    func edgeSnapWorkAreaOverloadResolvesThirdsAndSuppressesSeamCrossings() throws {
        let square = Display.WorkArea(
            id: 1,
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            usableBounds: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            frame: CGRect(x: 0, y: 0, width: 1000, height: 1000),
        )
        let snapped = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 1, y: 500), on: square))
        expectNoDifference(snapped.action, .snapRegion(rect: WindowPlacement.leftThird))

        let neighbor = Display.WorkArea(
            id: 2,
            bounds: CGRect(x: 1000, y: 0, width: 1000, height: 1000),
            usableBounds: CGRect(x: 1000, y: 0, width: 1000, height: 1000),
            frame: CGRect(x: 1000, y: 0, width: 1000, height: 1000),
        )
        let suppressed = EdgeSnapState.resolve(
            cursor: CGPoint(x: 999, y: 500),
            on: square,
            velocity: CGVector(dx: 700, dy: 0),
            otherDisplays: [neighbor],
        )
        expectNoDifference(suppressed, nil)

        let topRight = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 999, y: 1), on: square))
        expectNoDifference(topRight.action, .snapRegion(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 0)))
        expectNoDifference(topRight.activeEdge, .minYEdge)

        let withMenuBar = Display.WorkArea(
            id: 3,
            bounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            usableBounds: CGRect(x: 0, y: 30, width: 1440, height: 870),
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        )
        let maximized = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 720, y: 10), on: withMenuBar))
        expectNoDifference(maximized.action, .snapRegion(rect: WindowPlacement.maximize))
        expectNoDifference(maximized.previewFrame, withMenuBar.usableBounds)

        let suppressedTop = EdgeSnapState.resolve(
            cursor: CGPoint(x: 720, y: 10),
            on: withMenuBar,
            policy: EdgeSnapPolicy(suppressTopEdgeForMissionControl: true),
        )
        expectNoDifference(suppressedTop, nil)

        let compoundBottomLeft = try #require(
            EdgeSnapState.resolve(
                cursor: CGPoint(x: 20, y: 894),
                on: withMenuBar,
                compoundAreas: CompoundSnapArea.halvesAndThirds,
            )
        )
        expectNoDifference(compoundBottomLeft.action, .snapRegion(rect: WindowPlacement.leftHalf))
        expectNoDifference(compoundBottomLeft.activeEdge, .maxYEdge)
    }

    @Test
    func displayFrameProjectionAndFallbackUUIDAreDeterministic() {
        let firstArea = Display.WorkArea(
            id: 7,
            bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            usableBounds: CGRect(x: 0, y: 25, width: 1920, height: 1055),
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            diagonalInches: 27,
            scale: 2,
        )
        let secondArea = Display.WorkArea(
            id: 8,
            bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
            usableBounds: CGRect(x: 1920, y: 25, width: 1920, height: 1055),
            frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
        )
        expectNoDifference(firstArea.displayFrame, firstArea.displayFrame)
        expectNoDifference(firstArea.displayFrame.diagonalInches, 27)
        expectNoDifference(firstArea.displayFrame.scale, 2)
        expectNoDifference(firstArea.displayFrame.usableBounds, firstArea.usableBounds)
        #expect(firstArea.displayFrame.uuid != secondArea.displayFrame.uuid)

        let display = makeDisplay(id: 7, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true)
        expectNoDifference(display.displayFrame, display.displayFrame)
        #expect(display.displayFrame.isMain)
    }

    @Test
    func stepSupportsBackwardDirectionNoWrapAndSmallLayouts() {
        let left = makeDisplay(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true)
        let right = makeDisplay(id: 2, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080))
        let pair = [right, left]

        expectNoDifference(Display.step(.backward, from: 1, in: pair, order: .clockwise, wraps: false), nil)
        expectNoDifference(Display.step(.backward, from: 1, in: pair, order: .clockwise, wraps: true)?.id, 2)
        expectNoDifference(Display.step(.forward, from: 99, in: pair, order: .rows), nil)
        #expect(!Display.isUsable(.zero))
        #expect(!Display.isUsable(.infinite))
        #expect(!Display.isUsable(CGRect(x: Double.nan, y: 0, width: 100, height: 100)))
    }
}
