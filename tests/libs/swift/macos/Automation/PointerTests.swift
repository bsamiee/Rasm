import AppKit
import CustomDump
import Testing

@testable import Automation

// --- [CONSTANTS] -----------------------------------------------------------------------

private let drags: [(label: String, row: String, draggingFrame: CGRect?)] = [
    (
        label: "a row at the dragging window level",
        row: #"{"kCGWindowOwnerPID":501,"kCGWindowNumber":41,"kCGWindowLayer":500,"kCGWindowBounds":{"X":100,"Y":200,"Width":64,"Height":48},"kCGWindowIsOnscreen":true}"#,
        draggingFrame: CGRect(x: 100, y: 200, width: 64, height: 48),
    ),
    (
        label: "a row above the dragging window level",
        row: #"{"kCGWindowOwnerPID":501,"kCGWindowNumber":41,"kCGWindowLayer":2147483630,"kCGWindowBounds":{"X":0,"Y":0,"Width":1512,"Height":982},"kCGWindowIsOnscreen":true}"#,
        draggingFrame: nil,
    ),
    (
        label: "a document window",
        row: #"{"kCGWindowOwnerPID":501,"kCGWindowNumber":41,"kCGWindowLayer":0,"kCGWindowBounds":{"X":10,"Y":30,"Width":800,"Height":600},"kCGWindowIsOnscreen":true}"#,
        draggingFrame: nil,
    ),
    (
        label: "a row at the dragging window level no longer on screen",
        row: #"{"kCGWindowOwnerPID":501,"kCGWindowNumber":41,"kCGWindowLayer":500,"kCGWindowBounds":{"X":100,"Y":200,"Width":64,"Height":48}}"#,
        draggingFrame: nil,
    ),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct PointerTests {
    @Test(arguments: drags)
    func statesADragOnlyWhileTheApplicationShowsAWindowAtTheDraggingLevel(label: String, row: String, draggingFrame: CGRect?) throws {
        let unlisted: Comment = "\(label) is no window-list row"
        let undecoded: Comment = "\(label) decodes as no window"
        let listed: [String: Any] = try #require(try JSONSerialization.jsonObject(with: Data(row.utf8)) as? [String: Any], unlisted)
        let window: InstanceState.Window = try #require(InstanceState.Window(row: listed), undecoded)
        let stated: CGRect? = Pointer(of: .current, windows: [window])?.draggingFrame
        expectNoDifference(stated, draggingFrame, label)
    }
}
