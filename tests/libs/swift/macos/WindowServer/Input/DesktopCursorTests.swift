internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct DesktopCursorTests {
    private static let icon = CGRect(x: 100, y: 200, width: 64, height: 48)

    @Test(arguments: [(DesktopCursor.draggingWindowLevel, 1, true), (DesktopCursor.draggingWindowLevel, 0, false), (CGWindowLevelForKey(.screenSaverWindow), 1, false)] as [(Int32, Float, Bool)])
    func aDragShowsOnlyWhileAVisibleWindowStandsAtItsLevel(level: Int32, alpha: Float, isDragging: Bool) {
        let window = WindowRecord(id: 41, ownerPID: 501, bounds: Self.icon, level: level, alpha: alpha)
        expectNoDifference(DesktopCursor.draggedFrame(in: [window]), isDragging ? Self.icon : nil)
    }
}
