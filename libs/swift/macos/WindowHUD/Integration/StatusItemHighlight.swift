public import AppKit
internal import PrivateSPI.WindowOverlay
public import Windowing

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class StatusItemHighlight {
    private var activeSessions: [ObjectIdentifier: AnyObject] = [:]

    public init() {}

    isolated deinit {
        endAll()
    }

    public var activeCount: Int {
        activeSessions.count
    }

    public var highlightHook: StatusItemHighlightHook {
        { [weak self] statusItem, highlighted in
            self?.setHighlighted(highlighted, for: statusItem)
        }
    }

    @discardableResult
    public func setHighlighted(_ highlighted: Bool, for statusItem: NSStatusItem) -> Bool {
        let key = ObjectIdentifier(statusItem)
        switch highlighted {
            case true:
                if activeSessions[key] != nil { return true }
                guard let session = rasm_status_item_expanded_session_begin(statusItem) else { return false }
                activeSessions[key] = session
                return true
            case false:
                guard let existing = activeSessions.removeValue(forKey: key) else { return false }
                rasm_status_item_expanded_session_end(existing)
                return true
        }
    }

    public func endAll() {
        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        for session in sessions {
            rasm_status_item_expanded_session_end(session)
        }
    }
}
