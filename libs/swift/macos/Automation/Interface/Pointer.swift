import AppKit
import CAutomation
import CoreGraphics
import Encoding

// --- [MODELS] --------------------------------------------------------------------------

struct Pointer: Encodable, Equatable, Sendable {
    enum Cursor: CaseTagged, Equatable, Sendable {
        case system(name: String)
        case custom(digest: String, hotSpot: CGPoint, size: CGSize)
    }

    let cursor: Cursor?
    let draggingFrame: CGRect?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pointer {
    init?(of application: NSRunningApplication, windows: [InstanceState.Window]) {
        var cursor: Cursor?
        if application.isActive {
            _ = resolveCursor(
                windows: windows.map { row in NSNumber(value: row.number) },
                onSystem: { name in cursor = .system(name: name) },
                onCustom: { digest, hotSpot, size in cursor = .custom(digest: digest, hotSpot: hotSpot, size: size) },
            )
        }
        let draggingFrame: CGRect? = windows.first { row in row.layer == CGWindowLevelForKey(.draggingWindow) && row.onScreen }?.frame
        guard cursor != nil || draggingFrame != nil else { return nil }
        self.init(cursor: cursor, draggingFrame: draggingFrame)
    }
}
