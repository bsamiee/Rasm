import XCTest

@testable import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

final class PointerPerformanceTests: XCTestCase {
    func testCursorNamesDigestEveryAppKitAndWindowServerCursor() {
        benchmark([]) {
            XCTAssertFalse(Pointer.cursorNames().isEmpty)
        }
    }
}
