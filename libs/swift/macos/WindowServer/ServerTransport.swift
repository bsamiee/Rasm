internal import AppKit
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Desktop
internal import Encoding
package import Foundation
internal import Host
internal import MacOSSPI
internal import Processes
internal import System
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

package struct ServerTransport: Sendable {
    package var mainConnectionID: @Sendable () throws(WindowServerError) -> Int32 = { 1 }
    package var openConnection: @Sendable () throws(WindowServerError) -> Int32 = { 1 }
    package var releaseConnection: @Sendable (Int32) -> Void = { _ in }
    package var connectionIdentity: @Sendable (Int32) throws(WindowServerError) -> (process: pid_t, version: UInt32)? = { _ in nil }
    package var applyTransaction: @Sendable ([WindowTransactionOperation], Int32, Bool) throws(WindowServerError) -> Void = { _, _, _ in }
    package var requestWindowNotifications: @Sendable ([CGWindowID], Int32) throws(WindowServerError) -> Void = { _, _ in }

    package var subscribeNotifications:
        @Sendable (Set<WindowServerNotification>, Int32, @escaping @Sendable () -> Void, @escaping @Sendable (WindowServerEvent) -> Void) throws(WindowServerError) ->
            @Sendable () -> WindowServerError? = { _, _, _, _ in { nil } }

    package var processDisplayName: @Sendable (pid_t, Int32) -> String? = { _, _ in nil }
    var processInstance: @Sendable (pid_t) throws(WindowServerError) -> ProcessInstance = { _ throws(WindowServerError) in throw .unanswered }
    package var isExposeShieldVisible: @Sendable (Int32) -> Bool = { _ in false }
    package var stageManagerWindows: @Sendable (Int32) -> [CGRect] = { _ in [] }
    package var authenticateEvent: @Sendable (CGEvent, pid_t, UInt32) -> Bool = { _, _, _ in false }
    package var postEvent: @Sendable (CGEvent, pid_t) -> Void = { _, _ in }
    package var hardwareButtonHeld: @Sendable (CGMouseButton) -> Bool = { _ in false }
    package var setWindowCaptureIgnored: @Sendable (Bool, CGWindowID, Int32) -> CGError = { _, _, _ in .success }
    package var windows: @Sendable (Int32, WindowSelection, Bool, WindowRecord.Fields) -> [WindowRecord]? = { _, _, _, _ in nil }
    var windowOwner: (@Sendable (CGWindowID, Int32) -> Int32)?
    package var placements: @Sendable ([CGWindowID], Int32) -> [CGWindowID: CGRect]? = { _, _ in nil }
    package var managedDisplays: @Sendable (Int32) -> [ManagedDisplayRecord] = { _ in [] }
    package var windowAt: @Sendable (CGPoint, Int32) throws(WindowServerError) -> WindowHit? = { _, _ throws(WindowServerError) in nil }
    package var windowSpaces: @Sendable (Int32, CGWindowID, SpaceScope) -> [SpaceRecord.ID]? = { _, _, _ in nil }
    package var spaceIDs: @Sendable (Int32, SpaceScope) -> [SpaceRecord.ID]? = { _, _ in nil }
    package var spaceRecord: @Sendable (Int32, SpaceRecord.ID, SpaceRecord.Fields) -> SpaceRecord = { _, id, _ in SpaceRecord(id: id, type: nil) }
    package var activeSpace: @Sendable (Int32) throws(WindowServerError) -> SpaceRecord.ID? = { _ in nil }
    var changeMembership: @Sendable (Int32, [CGWindowID], [SpaceRecord.ID], skylight_space_membership, skylight_space_backend) -> CGError = { _, _, _, _, _ in .notImplemented }
    var spaceLayout: @MainActor @Sendable () -> SpaceLayout = { .separate }
    var spaceChanges: @Sendable () -> AsyncStream<Void> = { AsyncStream(unfolding: { nil }) }
    package var setCurrentSpace: @Sendable (Int32, UUID?, SpaceRecord.ID) -> CGError = { _, _, _ in .success }
    package var setSpacesVisible: @Sendable (Int32, [SpaceRecord.ID], Bool) -> CGError = { _, _, _ in .success }
}

extension ServerTransport {
    static let live = Self(
        mainConnectionID: { () throws(WindowServerError) -> Int32 in try ServerTransport.connectionID() },
        openConnection: { () throws(WindowServerError) -> Int32 in
            var created: Int32 = 0
            try WindowServerError.check(unsafe SLSReleaseConnection == nil ? .notImplemented : SLSNewConnection?(0, &created) ?? .notImplemented)
            return try ServerTransport.connectionID(created)
        }, releaseConnection: { connection in SLSReleaseConnection?(connection) }, connectionIdentity: ServerTransport.queryConnectionIdentity(of:),
        applyTransaction: WindowTransaction.commit(_:on:synchronous:),
        requestWindowNotifications: { windows, connection throws(WindowServerError) in
            let count = try WindowServerError.require(Int32(exactly: windows.count), or: .init(CGError.illegalArgument))
            try WindowServerError.check(unsafe SLSRequestNotificationsForWindows?(connection, windows, count) ?? .notImplemented)
        }, subscribeNotifications: WindowServerNotification.subscribe(_:on:missionControl:event:), processDisplayName: { pid, _ in ServerConnection.processDisplayName(of: pid) },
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
            let spaces = spaces.map(\.rawValue)
            return changeSkyLightMembership(connection: connection, windows: windows.span, spaces: spaces.span, membership: membership, backend: backend)
        }, spaceLayout: { NSScreen.screensHaveSeparateSpaces ? .separate : .shared(primary: Display.ID.main.uuid) },
        spaceChanges: { NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .activeSpaceDidChange) },
        setCurrentSpace: { connection, display, space in setSkyLightCurrentSpace(connection: connection, display: (display?.uuidString ?? mainDisplayIdentifier) as CFString, space: space.rawValue) },
        setSpacesVisible: { connection, spaces, visible in setSkyLightSpacesVisibility(connection: connection, spaces: spaces.map(\.rawValue).span, visible: visible) })

    static func integer<Value: FixedWidthInteger>(_ value: Any?) -> Value? { (value as? NSNumber).flatMap { JSONValue($0).integer }.flatMap { Value(exactly: $0) } }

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

    static func queryStageManagerWindows(on connection: Int32) -> [CGRect] {
        let managers = windowManagers
        let listed = managers.isEmpty ? nil : windows(.onscreen, excludingDesktopElements: false, reading: [], on: connection)
        return (listed ?? []).compactMap { window in managers.contains(window.ownerPID) && window.alpha > 0 ? window.bounds : nil }
    }

    static func exposeShieldVisible(on connection: Int32) -> Bool {
        let (dock, windowManager) = (processes(of: Dock.bundleIdentifier), windowManagers)
        let displays = (try? Display.ids(.online).map(\.bounds)) ?? []
        return !(dock.isEmpty && windowManager.isEmpty)
            && windows(.all, excludingDesktopElements: false, reading: [.title], on: connection)?.contains { record in
                (windowManager.contains(record.ownerPID) && record.level == CGWindowLevelForKey(.utilityWindow) && !record.tags.contains(.hidden)
                    && displays.contains { display in record.bounds.contains(display) })
                    || (dock.contains(record.ownerPID) && record.level == CGWindowLevelForKey(.dockWindow) && record.alpha > 0
                        && record.title.map(["ExposeShieldWindow", "Mission Control"].contains) == true)
            } == true
    }

    private static func processes(of bundleIdentifier: String) -> Set<pid_t> { Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).map(\.processIdentifier)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    func requireLiving() throws(WindowServerError) {
        let presence = try WindowServerError.catching(try presence(), as: WindowServerError.init(inquiry:))
        try WindowServerError.require(presence == .living, .noSuchProcess)
    }
}
