internal import AppKit
@unsafe @preconcurrency internal import CoreFoundation
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import Host
internal import MacOSSPI
internal import Processes
internal import System
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct ServerTransport: Sendable {
    var mainConnectionID: @Sendable () throws(WindowServerError) -> Int32 = { 1 }
    var openConnection: @Sendable () throws(WindowServerError) -> Int32 = { 1 }
    var releaseConnection: @Sendable (Int32) -> Void = { _ in }
    var connectionIdentity: @Sendable (Int32) throws(WindowServerError) -> (process: pid_t, version: UInt32)? = { _ in nil }
    var applyTransaction: @Sendable ([WindowTransactionOperation], Int32, Bool) throws(WindowServerError) -> Void = { _, _, _ in }
    var requestWindowNotifications: @Sendable ([CGWindowID], Int32) throws(WindowServerError) -> Void = { _, _ in }

    var subscribeNotifications:
        @Sendable (Set<WindowServerNotification>, Int32, @escaping @Sendable (WindowServerNotification, WindowServerEvent?) -> Void) throws(WindowServerError) -> @Sendable () -> WindowServerError? = {
            _, _, _ in { nil }
        }

    var processDisplayName: @Sendable (pid_t, Int32) -> String? = { _, _ in nil }
    var processInstance: @Sendable (pid_t) throws(WindowServerError) -> ProcessInstance = { _ throws(WindowServerError) in throw .unanswered }
    var isExposeShieldVisible: @Sendable (Int32) -> Bool = { _ in false }
    var stageManagerWindows: @Sendable (Int32) -> [CGRect] = { _ in [] }
    var authenticateEvent: @Sendable (CGEvent, pid_t, UInt32) -> Bool = { _, _, _ in false }
    var postEvent: @Sendable (CGEvent, pid_t) -> Void = { _, _ in }
    var hardwareButtonHeld: @Sendable (CGMouseButton) -> Bool = { _ in false }
    var setWindowCaptureIgnored: @Sendable (Bool, CGWindowID, Int32) -> CGError = { _, _, _ in .success }
    var windows: @Sendable (Int32, WindowSelection, Bool, WindowRecord.Fields) -> [WindowRecord]? = { _, _, _, _ in nil }
    var windowOwner: (@Sendable (CGWindowID, Int32) -> Int32)?
    var placements: @Sendable ([CGWindowID], Int32) -> [CGWindowID: CGRect]? = { _, _ in nil }
    var managedDisplays: @Sendable (Int32) -> [ManagedDisplayRecord] = { _ in [] }
    var windowAt: @Sendable (CGPoint, Int32) throws(WindowServerError) -> WindowHit? = { _, _ throws(WindowServerError) in nil }
    var windowSpaces: @Sendable (Int32, CGWindowID, CGSSpaceMask) -> [SpaceRecord.ID]? = { _, _, _ in nil }
    var spaceIDs: @Sendable (Int32, CGSSpaceMask) -> [SpaceRecord.ID]? = { _, _ in nil }
    var spaceRecord: @Sendable (Int32, SpaceRecord.ID, SpaceRecord.Fields) -> SpaceRecord = { _, id, _ in SpaceRecord(id: id, type: nil) }
    var activeSpace: @Sendable (Int32) throws(WindowServerError) -> SpaceRecord.ID? = { _ in nil }
    var changeMembership: @Sendable (Int32, [CGWindowID], [SpaceRecord.ID], skylight_space_membership, skylight_space_backend) -> CGError = { _, _, _, _, _ in .notImplemented }
    var spaceLayout: @MainActor @Sendable () -> SpaceLayout = { .separate }
    var spaceChanges: @Sendable () -> AsyncStream<Void> = { AsyncStream(unfolding: { nil }) }
    var setCurrentSpace: @Sendable (Int32, UUID?, SpaceRecord.ID) -> CGError = { _, _, _ in .success }
    var setSpacesVisible: @Sendable (Int32, [SpaceRecord.ID], Bool) -> CGError = { _, _, _ in .success }

    // --- [LIVE]

    static let live = Self(
        mainConnectionID: { () throws(WindowServerError) -> Int32 in try ServerTransport.connectionID() },
        openConnection: { () throws(WindowServerError) -> Int32 in
            var created = SLSConnectionID(0)
            try WindowServerError.check(created.newConnection(options: 0))
            return try ServerTransport.connectionID(created.rawValue)
        }, releaseConnection: { connection in SLSConnectionID(connection).release() }, connectionIdentity: ServerTransport.queryConnectionIdentity(of:),
        applyTransaction: WindowTransaction.commit(_:on:synchronous:),
        requestWindowNotifications: { windows, connection throws(WindowServerError) in try WindowServerError.check(SLSConnectionID(connection).requestNotificationsForWindows(windows.span)) },
        subscribeNotifications: WindowServerNotification.subscribe(_:on:deliver:), processDisplayName: { pid, _ in try? ServerConnection.processDisplayName(of: pid) },
        processInstance: { pid throws(WindowServerError) in try WindowServerError.catching(try ProcessInstance(of: pid), as: WindowServerError.init(inquiry:)) },
        isExposeShieldVisible: ServerTransport.exposeShieldVisible(on:), stageManagerWindows: ServerTransport.queryStageManagerWindows(on:),
        authenticateEvent: { event, pid, version in event.setAuthenticationMessage(pid: pid, version: version) }, postEvent: { event, pid in event.postToPid(pid) },
        hardwareButtonHeld: { button in CGEventSource.buttonState(.hidSystemState, button: button) }, setWindowCaptureIgnored: ServerTransport.ignoreCapture(_:of:on:),
        windows: { connection, selection, excludesDesktop, fields in ServerTransport.windows(selection, excludingDesktopElements: excludesDesktop, reading: fields, on: connection) },
        windowOwner: WindowRecord.owner(of:on:), placements: ServerTransport.placements(of:on:), managedDisplays: ServerTransport.queryManagedDisplays(on:), windowAt: ServerTransport.window(at:on:),
        windowSpaces: { connection, window, scope in SpaceRecord.membership(of: window, in: scope, on: connection) }, spaceIDs: { connection, scope in SpaceRecord.listed(in: scope, on: connection) },
        spaceRecord: { connection, id, fields in SpaceRecord(confirmed: id, on: connection, reading: fields) },
        activeSpace: { connection throws(WindowServerError) in
            var id: UInt64 = 0
            try WindowServerError.check(unsafe SLSConnectionID(connection).getActiveSpace(&id))
            return SpaceRecord.identifier(id)
        },
        changeMembership: { connection, windows, spaces, membership, backend in
            SLSConnectionID(connection).changeMembership(windows: windows.span, spaces: spaces.map(\.rawValue).span, membership: membership, backend: backend)
        }, spaceLayout: { NSScreen.screensHaveSeparateSpaces ? .separate : .shared(primary: Display.ID.main.uuid) },
        spaceChanges: { NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .activeSpaceDidChange) },
        setCurrentSpace: { connection, display, space in SLSConnectionID(connection).managedDisplaySetCurrentSpace((display?.uuidString ?? mainDisplayIdentifier) as CFString, space.rawValue) },
        setSpacesVisible: { connection, spaces, visible in SLSConnectionID(connection).setSpacesVisible(spaces.map(\.rawValue).span, visible) })

    static func integer<Value: FixedWidthInteger>(_ value: Any?) -> Value? { value.flatMap { decodedProperty($0, as: Value.self, allowingFloatingPointIntegers: false) } }

    // --- [CONNECTIONS]

    static func connectionID(_ given: Int32? = nil) throws(WindowServerError) -> Int32 {
        let resolved = given ?? SLSConnectionID.main().rawValue
        try WindowServerError.require(resolved != 0, .notOpen)
        return resolved
    }

    static func queryConnectionIdentity(of connection: Int32) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        var (process, version): (pid_t, UInt32) = (0, 0)
        return switch unsafe SLSConnectionID(connection).getPIDAndVersion(&process, &version) {
        case .success: (process, version)
        case .invalidContext: nil
        case let status: throw WindowServerError(status)
        }
    }

    // --- [CAPTURE]

    static func ignoreCapture(_ ignored: Bool, of window: CGWindowID, on connection: Int32) -> CGError {
        SLSConnectionID(connection).setWindowProperty(window, kCGSIgnoreForScreencaptureWindowSelection as CFString, NSNumber(value: ignored))
    }

    // --- [MISSION_CONTROL]

    private static var windowManagers: Set<pid_t> { processes(of: WINDOW_MANAGER_BUNDLE_IDENTIFIER) }

    private static func queryStageManagerWindows(on connection: Int32) -> [CGRect] {
        let managers = windowManagers
        let listed = managers.isEmpty ? nil : windows(.onscreen, excludingDesktopElements: false, reading: [], on: connection)
        return (listed ?? []).compactMap { window in managers.contains(window.ownerPID) && window.alpha > 0 ? window.bounds : nil }
    }

    private static func exposeShieldVisible(on connection: Int32) -> Bool {
        let (dock, windowManager) = (processes(of: DOCK_BUNDLE_IDENTIFIER), windowManagers)
        let displays = windowManager.isEmpty ? [] : (try? Display.ids(.online).map(\.bounds)) ?? []
        let (utility, dockLevel) = (CGWindowLevelForKey(.utilityWindow), CGWindowLevelForKey(.dockWindow))
        return !(dock.isEmpty && windowManager.isEmpty)
            && windows(.all, excludingDesktopElements: false, reading: dock.isEmpty ? [] : [.title], on: connection)?.contains { record in
                (record.level == utility && windowManager.contains(record.ownerPID) && !record.tags.contains(.hidden) && displays.contains(where: record.bounds.contains))
                    || (record.level == dockLevel && dock.contains(record.ownerPID) && record.alpha > 0 && (record.title == EXPOSE_SHIELD_WINDOW_TITLE || record.title == MISSION_CONTROL_WINDOW_TITLE))
            } == true
    }

    private static func processes(of bundleIdentifier: String) -> Set<pid_t> { Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).lazy.map(\.processIdentifier)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    func requireLiving() throws(WindowServerError) {
        let presence = try WindowServerError.catching(try presence(), as: WindowServerError.init(inquiry:))
        try WindowServerError.require(!presence.hasExited, .noSuchProcess)
    }
}
