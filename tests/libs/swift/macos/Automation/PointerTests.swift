import CoreGraphics
import CustomDump
import Encoding
import Foundation
import Testing
@testable import WindowServer

@testable import Automation

// --- [CONSTANTS] -----------------------------------------------------------------------

private let dragCases: [(record: WindowRecord, draggingFrame: CGRect?)] = [
    (
        record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), level: DesktopCursor.draggingWindowLevel, alpha: 1),
        draggingFrame: CGRect(x: 100, y: 200, width: 64, height: 48),
    ),
    (
        record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), level: CGWindowLevelForKey(.screenSaverWindow), alpha: 1),
        draggingFrame: nil,
    ),
    (
        record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 10, y: 30, width: 800, height: 600), level: CGWindowLevelForKey(.normalWindow), alpha: 1),
        draggingFrame: nil,
    ),
    (
        record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), level: DesktopCursor.draggingWindowLevel, alpha: 0),
        draggingFrame: nil,
    ),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct PointerTests {
    @Test(arguments: dragCases)
    func statesADragOnlyWhileShowingVisibleWindowAtDraggingLevel(record: WindowRecord, draggingFrame: CGRect?) async throws {
        let source = CursorSource(
            cursorLocation: { _ in CGPoint(x: 120, y: 210) },
            currentGlobalCursorDescriptor: { _ in nil },
        )
        let connection = try ServerConnection(transport: ServerTransport())
        let controller = CursorController(connection: connection, source: source)
        let desktopCursor = await controller.currentCursor(windows: [record])
        let pointer = InterfaceTree.Pointer(desktopCursor: desktopCursor)
        expectNoDifference(pointer?.draggingFrame, draggingFrame)
    }

    @Test
    func projectsSystemAndCustomCursorShapesIntoPointerWireFormat() throws {
        let systemPointer = InterfaceTree.Pointer(
            desktopCursor: DesktopCursor(location: CGPoint(x: 10, y: 20), shape: .system(name: "pointingHand"))
        )
        expectNoDifference(systemPointer?.cursor, .system(name: "pointingHand"))

        let customPointer = InterfaceTree.Pointer(
            desktopCursor: DesktopCursor(
                location: CGPoint(x: 10, y: 20),
                shape: .custom(width: 24, height: 24, hotSpot: CGPoint(x: 4, y: 6), hash: "abcd1234"),
                draggingFrame: CGRect(x: 10, y: 20, width: 40, height: 40),
            )
        )
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONLines.encoder(sortedKeys: true).encode(customPointer))
        guard case .object(let fields) = encoded, case .object(let cursor)? = fields["cursor"] else {
            Issue.record("Expected encoded cursor object")
            return
        }
        expectNoDifference(cursor["_tag"], .string("custom"))
        expectNoDifference(cursor["digest"], .string("abcd1234"))
    }
}
