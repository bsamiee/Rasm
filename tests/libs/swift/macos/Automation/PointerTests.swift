internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing
@testable internal import WindowServer

@testable internal import Automation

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
    func statesADragOnlyWhileShowingVisibleWindowAtDraggingLevel(record: WindowRecord, draggingFrame: CGRect?) async {
        let location = CGPoint(x: 120, y: 210)
        let controller = CursorController(
            cursorLocation: { location },
            current: { frame in DesktopCursor(location: location, draggingFrame: frame) },
            warp: { _ in },
        )
        let desktopCursor = await controller.currentCursor(windows: [record])
        let tree = InterfaceTree(sequence: 0, containers: [], located: [:], cursor: desktopCursor?.shape, draggingFrame: desktopCursor?.draggingFrame)
        expectNoDifference(tree.draggingFrame, draggingFrame)
    }

    @Test
    func projectsSystemAndCustomCursorShapesIntoPointerWireFormat() throws {
        let systemTree = InterfaceTree(
            sequence: 0,
            containers: [],
            located: [:],
            cursor: .system(name: "pointingHand"),
        )
        expectNoDifference(systemTree.cursor, .system(name: "pointingHand"))

        let customTree = InterfaceTree(
            sequence: 0,
            containers: [],
            located: [:],
            cursor: .custom(digest: "abcd1234", hotSpot: CGPoint(x: 4, y: 6), size: CGSize(width: 24, height: 24)),
            draggingFrame: CGRect(x: 10, y: 20, width: 40, height: 40),
        )
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONLines.encoder(sortedKeys: true).encode(customTree))
        guard case .object(let fields) = encoded, case .object(let pointer)? = fields["pointer"], case .object(let cursor)? = pointer["cursor"] else {
            Issue.record("Expected encoded cursor object")
            return
        }
        expectNoDifference(cursor["_tag"], .string("custom"))
        expectNoDifference(cursor["digest"], .string("abcd1234"))
    }
}
