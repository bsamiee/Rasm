public import AppKit
internal import PrivateSPI.SkyLightSession
internal import PrivateSPI.WindowOverlay
public import Windowing

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class LockScreenSpaceSession {
    public let connectionID: Int32
    public let level: Int32
    public private(set) var spaceID: UInt64?
    public private(set) var boundWindowIDs: Set<UInt32> = []

    public init(
        connectionID: Int32? = nil,
        level: Int32 = LockScreenSpaceBinding.defaultSpaceLevel,
    ) {
        self.connectionID = connectionID ?? rasm_sls_main_connection_get()
        self.level = level
    }

    isolated deinit {
        destroy()
    }

    @discardableResult
    public func ensureSpace() -> UInt64? {
        if let spaceID {
            return spaceID
        }
        guard connectionID != 0 else { return nil }
        let created = rasm_space_overlay_lock_space_create(connectionID, level)
        guard created != 0 else { return nil }
        spaceID = created
        return created
    }

    @discardableResult
    public func bind(window: NSWindow, options: UInt32 = LockScreenSpaceBinding.defaultBindOptions) -> Bool {
        guard window.windowNumber > 0,
            rasm_space_overlay_bridge_available_check(),
            let activeSpace = ensureSpace()
        else {
            return false
        }
        let wid = UInt32(window.windowNumber)
        let added = rasm_space_overlay_windows_add_and_remove(activeSpace, [wid].span, options)
        if added {
            boundWindowIDs.insert(wid)
        }
        return added
    }

    @discardableResult
    public func destroy() -> Bool {
        defer {
            spaceID = nil
            boundWindowIDs.removeAll()
        }
        guard let activeSpace = spaceID, connectionID != 0 else { return false }
        return rasm_space_overlay_lock_space_destroy(connectionID, activeSpace) == 0
    }

    public var windowSpaceBinder: WindowSpaceBinder {
        { [weak self] window in
            _ = self?.bind(window: window)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum LockScreenSpaceBinding: Sendable {
    public static let defaultSpaceLevel: Int32 = 400
    public static let defaultBindOptions: UInt32 = 7

    public static var isBridgeAvailable: Bool {
        rasm_space_overlay_bridge_available_check()
    }

    @MainActor
    public static func makeSession(
        connectionID: Int32? = nil,
        level: Int32 = defaultSpaceLevel,
    ) -> (session: LockScreenSpaceSession, binder: WindowSpaceBinder) {
        let session = LockScreenSpaceSession(connectionID: connectionID, level: level)
        return (session, session.windowSpaceBinder)
    }
}
