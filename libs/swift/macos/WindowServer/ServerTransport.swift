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
        @Sendable (Set<WindowServerNotification>, Int32, @escaping @Sendable () -> Void, @escaping @Sendable (WindowServerEvent) -> Void) throws(WindowServerError) ->
            @Sendable () -> WindowServerError? = { _, _, _, _ in { nil } }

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
    var windowSpaces: @Sendable (Int32, CGWindowID, SpaceScope) -> [SpaceRecord.ID]? = { _, _, _ in nil }
    var spaceIDs: @Sendable (Int32, SpaceScope) -> [SpaceRecord.ID]? = { _, _ in nil }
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
            var created: Int32 = 0
            try WindowServerError.check(unsafe SLSReleaseConnection == nil ? .notImplemented : SLSNewConnection?(0, &created) ?? .notImplemented)
            return try ServerTransport.connectionID(created)
        }, releaseConnection: { connection in SLSReleaseConnection?(connection) }, connectionIdentity: ServerTransport.queryConnectionIdentity(of:),
        applyTransaction: WindowTransaction.commit(_:on:synchronous:),
        requestWindowNotifications: { windows, connection throws(WindowServerError) in try WindowServerError.check(requestSkyLightWindowNotifications(connection: connection, windows: windows.span)) },
        subscribeNotifications: WindowServerNotification.subscribe(_:on:missionControl:event:), processDisplayName: { pid, _ in ServerConnection.processDisplayName(of: pid) },
        processInstance: { pid throws(WindowServerError) in try WindowServerError.catching(try ProcessInstance(of: pid), as: WindowServerError.init(inquiry:)) },
        isExposeShieldVisible: ServerTransport.exposeShieldVisible(on:), stageManagerWindows: ServerTransport.queryStageManagerWindows(on:),
        authenticateEvent: authenticateSkyLightEvent(_:pid:version:), postEvent: { event, pid in event.postToPid(pid) },
        hardwareButtonHeld: { button in CGEventSource.buttonState(.hidSystemState, button: button) }, setWindowCaptureIgnored: ServerTransport.ignoreCapture(_:of:on:),
        windows: { connection, selection, excludesDesktop, fields in ServerTransport.windows(selection, excludingDesktopElements: excludesDesktop, reading: fields, on: connection) },
        windowOwner: unsafe SLSGetWindowOwner == nil ? nil : WindowRecord.owner(of:on:), placements: ServerTransport.placements(of:on:), managedDisplays: ServerTransport.queryManagedDisplays(on:),
        windowAt: ServerTransport.window(at:on:), windowSpaces: { connection, window, scope in SpaceRecord.membership(of: window, in: scope, on: connection) },
        spaceIDs: { connection, scope in SpaceRecord.listed(in: scope, on: connection) }, spaceRecord: { connection, id, fields in SpaceRecord(confirmed: id, on: connection, reading: fields) },
        activeSpace: { connection throws(WindowServerError) in
            switch SLSGetActiveSpace?(connection) {
            case 0?: nil
            case let id?: SpaceRecord.ID(rawValue: id)
            case nil: throw .init(CGError.notImplemented)
            }
        },
        changeMembership: { connection, windows, spaces, membership, backend in
            changeSkyLightMembership(connection: connection, windows: windows.span, spaces: spaces.map(\.rawValue).span, membership: membership, backend: backend)
        }, spaceLayout: { NSScreen.screensHaveSeparateSpaces ? .separate : .shared(primary: Display.ID.main.uuid) },
        spaceChanges: { NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .activeSpaceDidChange) },
        setCurrentSpace: { connection, display, space in setSkyLightCurrentSpace(connection: connection, display: (display?.uuidString ?? mainDisplayIdentifier) as CFString, space: space.rawValue) },
        setSpacesVisible: { connection, spaces, visible in setSkyLightSpacesVisibility(connection: connection, spaces: spaces.map(\.rawValue).span, visible: visible) })

    static func integer<Value: FixedWidthInteger>(_ value: Any?) -> Value? {
        switch value {
        case let number as NSNumber where CFGetTypeID(number) == CFNumberGetTypeID() && !CFNumberIsFloatType(number): number as? Value
        default: nil
        }
    }

    // --- [CONNECTIONS]

    static func connectionID(_ given: Int32? = nil) throws(WindowServerError) -> Int32 {
        switch given ?? SLSMainConnectionID?() {
        case nil: throw WindowServerError.absent
        case 0: throw WindowServerError.notOpen
        case let resolved?: resolved
        }
    }

    static func queryConnectionIdentity(of connection: Int32) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        var (process, version): (pid_t, UInt32) = (0, 0)
        return switch unsafe SLSConnectionGetPIDAndVersion?(connection, &process, &version) ?? .notImplemented {
        case .success: (process, version)
        case .invalidContext: nil
        case let status: throw WindowServerError(status)
        }
    }

    // --- [CAPTURE]

    static func ignoreCapture(_ ignored: Bool, of window: CGWindowID, on connection: Int32) -> CGError {
        SLSSetWindowProperty?(connection, window, "IgnoreForScreencaptureWindowSelection" as CFString, NSNumber(value: ignored)) ?? .notImplemented
    }

    // --- [MISSION_CONTROL]

    private static var windowManagers: Set<pid_t> { processes(of: "com.apple.WindowManager") }

    private static func queryStageManagerWindows(on connection: Int32) -> [CGRect] {
        let managers = windowManagers
        let listed = managers.isEmpty ? nil : windows(.onscreen, excludingDesktopElements: false, reading: [], on: connection)
        return (listed ?? []).compactMap { window in managers.contains(window.ownerPID) && window.alpha > 0 ? window.bounds : nil }
    }

    private static func exposeShieldVisible(on connection: Int32) -> Bool {
        let (dock, windowManager) = (processes(of: Dock.bundleIdentifier), windowManagers)
        let displays = windowManager.isEmpty ? [] : (try? Display.ids(.online).map(\.bounds)) ?? []
        let (utility, dockLevel) = (CGWindowLevelForKey(.utilityWindow), CGWindowLevelForKey(.dockWindow))
        return !(dock.isEmpty && windowManager.isEmpty)
            && windows(.all, excludingDesktopElements: false, reading: dock.isEmpty ? [] : [.title], on: connection)?.contains { record in
                (record.level == utility && windowManager.contains(record.ownerPID) && !record.tags.contains(.hidden) && displays.contains(where: record.bounds.contains))
                    || (record.level == dockLevel && dock.contains(record.ownerPID) && record.alpha > 0 && (record.title == "ExposeShieldWindow" || record.title == "Mission Control"))
            } == true
    }

    private static func processes(of bundleIdentifier: String) -> Set<pid_t> { Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).lazy.map(\.processIdentifier)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    func requireLiving() throws(WindowServerError) {
        let presence = try WindowServerError.catching(try presence(), as: WindowServerError.init(inquiry:))
        try WindowServerError.require(presence == .living, .noSuchProcess)
    }
}
