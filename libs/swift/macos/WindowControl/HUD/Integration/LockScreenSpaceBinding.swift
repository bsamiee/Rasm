public import AppKit
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class LockScreenSpaceSession {
    private let requestedConnectionID: Int32?
    private var space: LockScreenSpace?

    public let level: Int32
    public private(set) var boundWindowIDs: Set<UInt32> = []

    public var connectionID: Int32 {
        space?.connectionID ?? requestedConnectionID ?? 0
    }

    public var spaceID: UInt64? {
        space?.spaceID
    }

    public init(
        connectionID: Int32? = nil,
        level: Int32 = LockScreenSpaceBinding.defaultSpaceLevel,
    ) {
        self.requestedConnectionID = connectionID
        self.level = level
    }

    isolated deinit {
        destroy()
    }

    @discardableResult
    public func ensureSpace() -> UInt64? {
        if let existing = space?.spaceID {
            return existing
        }
        guard let created = try? LockScreenSpace(connectionID: requestedConnectionID, level: level) else {
            return nil
        }
        let createdID = created.spaceID
        space = consume created
        return createdID
    }

    @discardableResult
    public func bind(window: NSWindow, options: UInt32 = LockScreenSpaceBinding.defaultBindOptions) -> Bool {
        guard window.windowNumber > 0, LockScreenSpace.isAvailable, ensureSpace() != nil else {
            return false
        }
        let added = space?.bind(window: window, options: options) ?? false
        if added {
            boundWindowIDs.insert(UInt32(window.windowNumber))
        }
        return added
    }

    @discardableResult
    public func destroy() -> Bool {
        boundWindowIDs.removeAll()
        guard let active = space.take() else { return false }
        active.close()
        return true
    }

    public var windowSpaceBinder: @MainActor @Sendable (NSWindow) -> Void {
        { [weak self] window in
            _ = self?.bind(window: window)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum LockScreenSpaceBinding: Sendable {
    public static let defaultSpaceLevel: Int32 = LockScreenSpace.defaultLevel
    public static let defaultBindOptions: UInt32 = LockScreenSpace.defaultBindOptions

    public static var isBridgeAvailable: Bool {
        LockScreenSpace.isAvailable
    }

    @MainActor
    public static func makeSession(
        connectionID: Int32? = nil,
        level: Int32 = defaultSpaceLevel,
    ) -> (session: LockScreenSpaceSession, binder: @MainActor @Sendable (NSWindow) -> Void) {
        let session = LockScreenSpaceSession(connectionID: connectionID, level: level)
        return (session, session.windowSpaceBinder)
    }
}
