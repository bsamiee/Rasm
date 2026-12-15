internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Tagged
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct DisplayTests {
    @Test func graphicsStatusAndDesktopErrorBridgeCoreGraphicsErrors() {
        let status = GraphicsStatus(.cannotComplete)
        expectNoDifference(GraphicsStatus.errorDomain, String(reflecting: CGError.self))
        expectNoDifference(status.errorCode, Int(CGError.cannotComplete.rawValue))
        expectNoDifference(status.name, "kCGErrorCannotComplete")

        let error = DesktopError(.graphics(.activeDisplays, status)) as NSError
        expectNoDifference(error.userInfo[NSUnderlyingErrorKey] as? GraphicsStatus, status)
    }

    @Test func clockwiseDisplayOrderCrossesAnExteriorGapBeforeEnteringTheCenter() throws {
        let size = CGSize(width: 1920, height: 1080)
        let displays = (0..<9).map { index in
            let column = index % 3
            let row = index / 3
            let x = column == 2 && row < 2 ? 4600 : column * 1920
            return DisplayFrame(id: DisplayFrame.ID(rawValue: CGDirectDisplayID(index + 1)), bounds: CGRect(origin: CGPoint(x: x, y: row * 1080), size: size), isMain: index == 0)
        }
        let first = try #require(displays.first { display in display.id == 1 })
        let ordered = sequence(first: first) { current in DisplaySelector.next.destination(from: current.id, in: displays.reversed()) }.prefix(displays.count).map(\.id)
        expectNoDifference(ordered, [1, 2, 3, 6, 9, 8, 7, 4, 5])
    }

    @Test func neighborAndContainingResolveSyntheticDisplayLayouts() {
        let left = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true)
        let right = DisplayFrame(id: 2, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080))
        let sleeping = DisplayFrame(id: 3, bounds: right.bounds, isAsleep: true)
        let overflowing = DisplayFrame(id: 4, bounds: CGRect(x: CGFloat.greatestFiniteMagnitude, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 1080))
        let displays = [sleeping, right, overflowing, left]
        let east = DisplaySelector.direction(direction: .right)

        expectNoDifference(east.destination(from: left.id, in: displays, wraps: false)?.id, 2)
        expectNoDifference(east.destination(from: right.id, in: displays, wraps: false), nil)
        expectNoDifference(east.destination(from: right.id, in: displays)?.id, 1)
        expectNoDifference(DisplaySelector.index(slot: 3).destination(from: left.id, in: displays), nil)
        expectNoDifference(DisplayFrame.greatestOverlap(for: CGRect(x: 1800, y: 100, width: 1200, height: 500), in: displays)?.id, 2)
    }

    @Test func edgeSnappingUsesPhysicalCornersAndExcludesTheMenuBarFromPreviews() throws {
        let withMenuBar = DisplayFrame(id: 3, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), usableBounds: CGRect(x: 0, y: 30, width: 1440, height: 870))
        let topRight = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 1439, y: 1), on: withMenuBar))
        expectNoDifference(topRight.action, .region(rect: WindowPlacement.gridRegion(columns: 2, rows: 2, column: 1, row: 0)))
        expectNoDifference(topRight.activeEdge, .up)

        let maximized = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 720, y: 10), on: withMenuBar))
        expectNoDifference(maximized.action, .region(rect: WindowPlacement.maximize))
        expectNoDifference(maximized.previewFrame, withMenuBar.usableBounds)

        let suppressedTop = EdgeSnapState.resolve(cursor: CGPoint(x: 720, y: 10), on: withMenuBar, policy: EdgeSnapPolicy(edges: [.left, .right, .down]))
        expectNoDifference(suppressedTop, nil)

        let compoundBottomLeft = try #require(EdgeSnapState.resolve(cursor: CGPoint(x: 20, y: 894), on: withMenuBar, mode: .compoundGrid(areas: CompoundSnapArea.halvesAndThirds)))
        expectNoDifference(compoundBottomLeft.action, .region(rect: WindowPlacement.leftHalf))
        expectNoDifference(compoundBottomLeft.activeEdge, .down)
    }

    @Test func displayFrameProjectionAndFallbackUUIDAreDeterministic() {
        let frame = DisplayFrame(id: 7, bounds: CGRect(x: 0, y: -1080, width: 1920, height: 1080), usableBounds: CGRect(x: 0, y: -1048, width: 1920, height: 1048), scale: 2)
        let area = Display.WorkArea(
            displayFrame: frame, frame: CGRect(x: 0, y: 900, width: 1920, height: 1080), safeAreaInsets: PaddingInsets(top: 32, bottom: 0, left: 0, right: 0),
            auxiliaryTopLeftArea: CGRect(x: 0, y: -1080, width: 860, height: 32), auxiliaryTopRightArea: CGRect(x: 1060, y: -1080, width: 860, height: 32))
        expectNoDifference(area.notchRect, CGRect(x: 860, y: -1080, width: 200, height: 32))
        expectNoDifference(area.frame.applying(area.toQuartz), frame.bounds)
        expectNoDifference(area.usableBounds.applying(area.toAppKit), CGRect(x: 0, y: 900, width: 1920, height: 1048))
        expectNoDifference(frame.paddedBounds(using: .standard, stageManager: (.left, 120)), CGRect(x: 120, y: -1048, width: 1800, height: 1048))
        expectNoDifference(Display(displayFrame: frame).pixelSize, CGSize(width: 3840, height: 2160))
        expectNoDifference(DisplayFrame(id: 7, bounds: area.frame).uuid, frame.uuid)
        #expect(DisplayFrame(id: 8, bounds: area.frame).uuid != frame.uuid)
    }

    @Test func stepSupportsBackwardDirectionNoWrapAndSmallLayouts() {
        let left = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true)
        let right = DisplayFrame(id: 2, bounds: CGRect(x: 1920, y: 0, width: 1920, height: 1080))
        let pair = [right, left]

        expectNoDifference(DisplaySelector.previous.destination(from: 1, in: pair, wraps: false), nil)
        expectNoDifference(DisplaySelector.previous.destination(from: 1, in: pair)?.id, 2)
        expectNoDifference(DisplaySelector.next.destination(from: 99, in: pair, order: .rows), nil)
        expectNoDifference(DisplayFrame.greatestOverlap(for: .zero, in: pair), nil)
        expectNoDifference(DisplayFrame.greatestOverlap(for: .infinite, in: pair), nil)
        expectNoDifference(DisplayFrame.greatestOverlap(for: CGRect(x: Double.nan, y: 0, width: 100, height: 100), in: pair), nil)
    }
}
