public import AppKit
public import CoreGraphics
public import Errors
internal import PrivateSPI.SkyLightConnection
internal import PrivateSPI.SkyLightSpaces
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public struct LockScreenSpace: ~Copyable, Sendable {
    // --- [CONSTANTS]

    public static let defaultLevel: Int32 = 400
    public static let defaultBindOptions: UInt32 = 7

    public static var isAvailable: Bool {
        rasm_sls_spaces_available_check()
    }

    // --- [PROPERTIES]

    private let space: Mutex<SLSUnmanagedSpace>
    public let level: Int32
    public let spaceID: UInt64
    public let connectionID: Int32

    // --- [INITIALIZATION]

    public init(
        connectionID: Int32? = nil,
        level: Int32 = Self.defaultLevel,
        options: UInt32 = 1,
    ) throws(DomainError<WindowServerReason>) {
        let resolvedConnectionID = connectionID ?? rasm_sls_main_connection_get()
        guard resolvedConnectionID != 0 else {
            throw DomainError<WindowServerReason>(CGError.invalidConnection, subject: "LockScreenSpace")
        }
        var created = SLSUnmanagedSpace()
        let status = unsafe CGError(rawValue: rasm_sls_unmanaged_space_create(resolvedConnectionID, options, level, &created)) ?? .failure
        guard status == .success, created.space_id != 0 else {
            throw DomainError<WindowServerReason>(status, subject: "SLSSpaceCreate")
        }
        self.spaceID = created.space_id
        self.connectionID = created.connection
        self.level = level
        self.space = Mutex(consume created)
    }

    // --- [OPERATIONS]

    @discardableResult
    public func bind(windowID: CGWindowID, options: UInt32 = Self.defaultBindOptions) -> Bool {
        guard windowID != kCGNullWindowID, spaceID != 0 else { return false }
        let ids: [UInt32] = [windowID]
        return rasm_sls_space_windows_add_and_remove(connectionID, spaceID, ids.span, options)
    }

    @discardableResult
    public func bind(windowIDs: [CGWindowID], options: UInt32 = Self.defaultBindOptions) -> Bool {
        guard !windowIDs.isEmpty, spaceID != 0 else { return false }
        return rasm_sls_space_windows_add_and_remove(connectionID, spaceID, windowIDs.span, options)
    }

    @MainActor
    @discardableResult
    public func bind(window: NSWindow, options: UInt32 = Self.defaultBindOptions) -> Bool {
        guard window.windowNumber > 0 else { return false }
        return bind(windowID: CGWindowID(window.windowNumber), options: options)
    }

    public consuming func close() {}
}
