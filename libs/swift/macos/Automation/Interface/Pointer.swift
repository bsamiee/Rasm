import AppKit
import CAutomation
import CoreGraphics
import Encoding
import Synchronization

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
    private static let catalog: Mutex<CursorCatalog> = Mutex(CursorCatalog())

    init?(of application: NSRunningApplication, windows: [InstanceState.Window]) throws(ApplicationFailure) {
        let cursor: Cursor? = application.isActive ? try Self.cursor(over: windows) : nil
        let draggingFrame: CGRect? = windows.first { row in row.layer == CGWindowLevelForKey(.draggingWindow) && row.onScreen }?.frame
        guard cursor != nil || draggingFrame != nil else { return nil }
        self.init(cursor: cursor, draggingFrame: draggingFrame)
    }

    private static func cursor(over windows: [InstanceState.Window]) throws(ApplicationFailure) -> Cursor? {
        guard let screen = CGEvent(source: nil)?.location else { return nil }
        guard let hit = try WindowServerConnection.window(at: screen), windows.contains(where: { row in row.number == hit.number }) else { return nil }
        return catalog.withLock { held -> Cursor? in
            var identified: Cursor?
            held.identify(
                system: { name in identified = .system(name: name) },
                custom: { digest, hotSpot, size in identified = .custom(digest: digest.base64EncodedString(), hotSpot: hotSpot, size: size) },
            )
            return identified
        }
    }
}
