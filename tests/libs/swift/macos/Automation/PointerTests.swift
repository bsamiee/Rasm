internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing

@testable internal import Automation
@testable internal import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let dragCases: [(record: WindowRecord, draggingFrame: CGRect?)] = [
    (
        record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), level: DesktopCursor.draggingWindowLevel, alpha: 1),
        draggingFrame: CGRect(x: 100, y: 200, width: 64, height: 48)
    ), (record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), level: CGWindowLevelForKey(.screenSaverWindow), alpha: 1), draggingFrame: nil),
    (record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 10, y: 30, width: 800, height: 600), level: CGWindowLevelForKey(.normalWindow), alpha: 1), draggingFrame: nil),
    (record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), level: DesktopCursor.draggingWindowLevel, alpha: 0), draggingFrame: nil)
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct PointerTests {
    @Test(arguments: dragCases) func statesADragOnlyWhileShowingVisibleWindowAtDraggingLevel(record: WindowRecord, draggingFrame: CGRect?) async {
        let location = CGPoint(x: 120, y: 210)
        let controller = CursorController(cursorLocation: { location }, current: { frame in DesktopCursor(location: location, draggingFrame: frame) }, warp: { _ in })
        let desktopCursor = await controller.currentCursor(windows: [record])
        let tree = InterfaceTree(sequence: 0, containers: [], located: [:], pointer: .init(cursor: desktopCursor?.shape, draggingFrame: desktopCursor?.draggingFrame))
        expectNoDifference(tree.pointer?.draggingFrame, draggingFrame)
    }

    @Test func projectsSystemAndCustomCursorShapesIntoPointerWireFormat() throws {
        let systemTree = InterfaceTree(sequence: 0, containers: [], located: [:], pointer: .init(cursor: .system(name: "pointingHand"), draggingFrame: nil))
        expectNoDifference(systemTree.pointer?.cursor, .system(name: "pointingHand"))

        let customTree = InterfaceTree(
            sequence: 0, containers: [], located: [:],
            pointer: .init(cursor: .custom(digest: "abcd1234", hotSpot: CGPoint(x: 4, y: 6), size: CGSize(width: 24, height: 24)), draggingFrame: CGRect(x: 10, y: 20, width: 40, height: 40)))
        let fields = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(customTree))
        switch fields["pointer"] {
        case .object(let pointer):
            switch pointer["cursor"] {
            case .object(let cursor):
                expectNoDifference(cursor["_tag"], .string("custom"))
                expectNoDifference(cursor["digest"], .string("abcd1234"))
            default: Issue.record("Expected encoded cursor object")
            }
        default: Issue.record("Expected encoded pointer object")
        }
    }
}
