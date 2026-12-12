internal import AppKit
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
package import CoreGraphics
internal import Desktop
package import Encoding
package import Foundation
internal import PrivateSPI
internal import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package enum WindowOrderPlacement: Int32, Hashable, Sendable {
    case above = 1
    case below = -1
    case out = 0
}

package enum WindowTransactionOperation: Sendable {
    case alpha(CGWindowID, Float)
    case transform(CGWindowID, CGAffineTransform, flags: Int32 = 0)
    case order(CGWindowID, relativeTo: CGWindowID = kCGNullWindowID, placement: WindowOrderPlacement)
    case shape(CGWindowID, CGRect)
    case cornerRadius(CGWindowID, Double)
    case level(CGWindowID, Int32)
}

package enum WindowServerNotification: UInt32, Hashable, CaseIterable, Sendable {
    case applicationUnresponsive = 750
    case applicationResponsive = 751
    case secureInputEnabled = 752
    case secureInputDisabled = 753
    case windowDestroyed = 804
    case windowMoved = 806
    case windowResized = 807
    case windowReordered = 808
    case windowCreated = 811
    case windowShown = 815
    case windowHidden = 816
    case windowTitleChanged = 1322
    case windowAddedToSpace = 1325
    case windowRemovedFromSpace = 1326
    case missionControlStateChanged = 1327
    case activeSpaceChanged = 1401
    case frontmostApplicationChanged = 1508
}

package enum WindowServerEvent: Hashable, Sendable {
    case windowDestroyed(CGWindowID)
    case windowMoved(CGWindowID)
    case windowResized(CGWindowID)
    case windowReordered(CGWindowID)
    case windowCreated(CGWindowID)
    case windowShown(CGWindowID)
    case windowHidden(CGWindowID)
    case windowTitleChanged(CGWindowID)
    case windowAddedToSpace(spaceID: UInt64, windowID: CGWindowID)
    case windowRemovedFromSpace(spaceID: UInt64, windowID: CGWindowID)
    case missionControlChanged(active: Bool)
    case activeSpaceChanged
    case frontmostApplicationChanged(pid: pid_t, connection: Int32)
    case applicationUnresponsive(pid: pid_t, connection: Int32)
    case applicationResponsive(pid: pid_t, connection: Int32)
    case secureInputChanged(enabled: Bool)
}

enum SpaceLayout: Sendable {
    case separate
    case shared(primary: UUID?)
}

extension WindowServerEvent {
    fileprivate static func decoded(_ notification: WindowServerNotification, _ payload: RawSpan) -> Self? {
        let window = payload.load(at: 0, as: CGWindowID.self)
        let placed = payload.load(at: 0, as: (space: UInt64, window: CGWindowID).self)
        let owner = payload.load(at: 8, as: (connection: Int32, pid: pid_t).self)
        return switch notification {
        case .windowDestroyed: window.map(Self.windowDestroyed)
        case .windowMoved: window.map(Self.windowMoved)
        case .windowResized: window.map(Self.windowResized)
        case .windowReordered: window.map(Self.windowReordered)
        case .windowCreated: window.map(Self.windowCreated)
        case .windowShown: window.map(Self.windowShown)
        case .windowHidden: window.map(Self.windowHidden)
        case .windowTitleChanged: window.map(Self.windowTitleChanged)
        case .windowAddedToSpace: placed.map { placed in .windowAddedToSpace(spaceID: placed.space, windowID: placed.window) }
        case .windowRemovedFromSpace: placed.map { placed in .windowRemovedFromSpace(spaceID: placed.space, windowID: placed.window) }
        case .missionControlStateChanged: nil
        case .activeSpaceChanged: .activeSpaceChanged
        case .frontmostApplicationChanged: owner.map { owner in .frontmostApplicationChanged(pid: owner.pid, connection: owner.connection) }
        case .applicationUnresponsive: owner.map { owner in .applicationUnresponsive(pid: owner.pid, connection: owner.connection) }
        case .applicationResponsive: owner.map { owner in .applicationResponsive(pid: owner.pid, connection: owner.connection) }
        case .secureInputEnabled: .secureInputChanged(enabled: true)
        case .secureInputDisabled: .secureInputChanged(enabled: false)
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

extension CGEventField {
    package static let windowNumber = Self(rawValue: 51)
    package static let compoundSubtype = Self(rawValue: 83)
}

extension CGEventType {
    package static let appKitDefined = Self(rawValue: 10)
    package static let dockControl = Self(rawValue: 30)
}

// --- [MODELS] --------------------------------------------------------------------------

package struct ProcessSerial: Hashable, Sendable {
    // --- [IDENTITY]

    package let number: UInt64

    package init(number: UInt64) { self.number = number }

    private init(_ psn: ProcessSerialNumber) { number = UInt64(psn.highLongOfPSN) << 32 | UInt64(psn.lowLongOfPSN) }

    private var psn: ProcessSerialNumber { ProcessSerialNumber(highLongOfPSN: UInt32(number >> 32), lowLongOfPSN: UInt32(truncatingIfNeeded: number)) }

    package static func of(_ process: pid_t) -> Self? {
        var psn = ProcessSerialNumber()
        return unsafe SLPSFindProcessByPID?(process, &psn) == true ? Self(psn) : nil
    }

    package static func fromLaunchNotification(_ userInfo: [AnyHashable: Any]?) -> Self? {
        switch (userInfo?["NSApplicationProcessSerialNumberHigh"] as? UInt32, userInfo?["NSApplicationProcessSerialNumberLow"] as? UInt32) {
        case let (high?, low?): Self(ProcessSerialNumber(highLongOfPSN: high, lowLongOfPSN: low))
        case (nil, _), (_, nil): nil
        }
    }

    // --- [QUERIES]

    package static func front() throws(DomainError<WindowServerReason>) -> Self? { try read("front process") { psn in unsafe SLPSGetFrontProcess?(&psn) } }

    package static func keyFocus() throws(DomainError<WindowServerReason>) -> Self? {
        var flag: UInt8 = 0
        return try read("key-focus process") { psn in unsafe SLPSGetKeyFocusProcess?(&psn, &flag) }
    }

    package static func frontProcess() throws(DomainError<WindowServerReason>) -> pid_t? { try front()?.owner()?.process }

    package static func keyFocusProcess() throws(DomainError<WindowServerReason>) -> pid_t? { try keyFocus()?.owner()?.process }

    package static func permittedFrontCount() throws(DomainError<WindowServerReason>) -> Int {
        switch unsafe _LSCopyMetaApplicationInformationItem {
        case nil: throw DomainError<WindowServerReason>(subject: "permitted front list", reason: .absent)
        case let read?:
            switch unsafe read(kLSDefaultSessionID, "LSPermittedFrontASNs" as CFString)?.takeRetainedValue() {
            case nil: throw DomainError<WindowServerReason>(subject: "permitted front list", reason: .unanswered)
            case let listed as [AnyObject]: listed.count
            case let other?: throw DomainError<WindowServerReason>(subject: "permitted front list (\(CFCopyTypeIDDescription(CFGetTypeID(other)) as String))", reason: .refused)
            }
        }
    }

    package func owner(connectionID: Int32? = nil) throws(DomainError<WindowServerReason>) -> (process: pid_t, version: UInt32)? {
        let resolved = try SkyLightRegistry.connectionID(connectionID)
        var connection: Int32 = 0
        let status = unsafe call { psn in unsafe SLSGetConnectionIDForPSN?(resolved, psn, &connection) }
        return try Self.present(status, connection, subject: "connection of serial \(number)").flatMap(SkyLightRegistry.connectionIdentity(of:))
    }

    package func pendingEventAge(connectionID: Int32? = nil) throws(DomainError<WindowServerReason>) -> Duration? {
        let resolved = try SkyLightRegistry.connectionID(connectionID)
        var (seconds, flags): (Double, SLSApplicationResponsiveness) = (0, [])
        try DomainError<WindowServerReason>.check(unsafe call { psn in unsafe SLSEventAppUnresponsiveStatus?(resolved, psn, &seconds, &flags) }, subject: "unresponsive status of serial \(number)")
        return flags.contains(.unresponsive) && seconds.isFinite ? .seconds(seconds) : nil
    }

    // --- [MUTATIONS]

    package func addToPermittedFront() throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(unsafe call { psn in unsafe SLPSAddToPermittedFrontPSNList?(psn) }, subject: "permitted front add of serial \(number)")
    }

    package func removeFromPermittedFront() throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(unsafe call { psn in unsafe SLPSRemoveFromPermittedFrontPSNList?(psn) }, subject: "permitted front remove of serial \(number)")
    }

    package func setFront(windowID: CGWindowID = kCGNullWindowID, options: UInt32 = 0x2) throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(unsafe call { psn in unsafe _SLPSSetFrontProcessWithOptions?(psn, windowID, options) }, subject: "SLSSetFrontProcessWithOptions of serial \(number)")
    }

    // --- [EVENTS]

    func postFocusHandoff() throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(unsafe post(Self.eventRecord(kind: 0x0D, [(0x8A, [0x01])])), subject: "focus handoff of serial \(number)")
    }

    func focusKeyWindow(_ windowID: CGWindowID, options: UInt32) throws(DomainError<WindowServerReason>) {
        let fields: [(offset: Int, bytes: [UInt8])] = [
            (0x20, unsafe withUnsafeBytes(of: CGPoint(x: 300_000, y: 300_000), Array.init)), (0x3A, [0x10]), (0x3C, unsafe withUnsafeBytes(of: windowID, Array.init))
        ]
        try setFront(windowID: windowID, options: options)
        try DomainError<WindowServerReason>.check(unsafe post(Self.eventRecord(kind: 0x01, fields)), subject: "key window \(windowID) press of serial \(number)")
        try DomainError<WindowServerReason>.check(unsafe post(Self.eventRecord(kind: 0x02, fields)), subject: "key window \(windowID) release of serial \(number)")
    }

    package func postWindowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(DomainError<WindowServerReason>) {
        let record =
            switch (CGEventField.windowNumber, CGEventField.compoundSubtype, active ? CGEventType.appKitDefined : CGEventType.dockControl, CGEvent(source: nil)) {
            case let (window?, subtype?, type?, event?): (window: window, subtype: subtype, type: type, event: event)
            case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): throw DomainError<WindowServerReason>(subject: "window server event fields", reason: .absent)
            }
        let values: [(field: CGEventField, value: Int64)] = [(record.subtype, active ? 1 : 0), (.eventSourceUnixProcessID, Int64(receiver)), (record.window, Int64(windowID))]
        record.event.type = record.type
        values.forEach { entry in record.event.setIntegerValueField(entry.field, value: entry.value) }
        try DomainError<WindowServerReason>.check(postEventRecord(record.event), subject: "window focus \(number)")
    }

    package func postEventRecord(_ event: CGEvent) -> CGError {
        withExtendedLifetime(event) {
            switch unsafe SLEventRecordPointer {
            case nil: .notImplemented
            case let record?: unsafe record(event).map { pointer in unsafe post(pointer) } ?? .illegalArgument
            }
        }
    }

    private func post(_ record: UnsafeRawPointer) -> CGError { unsafe call { psn in unsafe SLPSPostEventRecordTo?(psn, record) } }

    private func call(_ body: (UnsafePointer<ProcessSerialNumber>) -> CGError?) -> CGError { withUnsafePointer(to: psn) { psn in unsafe body(psn) } ?? .notImplemented }

    private static func eventRecord(kind: UInt8, _ fields: [(offset: Int, bytes: [UInt8])]) -> [UInt8] {
        ([(0x04, [0xF8]), (0x08, [kind])] + fields).reduce(into: [UInt8](repeating: 0, count: 0x100)) { record, field in
            record.replaceSubrange(field.offset..<field.offset + field.bytes.count, with: field.bytes)
        }
    }

    // --- [DECODING]

    private static func read(_ subject: String, _ query: (inout ProcessSerialNumber) -> CGError?) throws(DomainError<WindowServerReason>) -> Self? {
        var psn = ProcessSerialNumber()
        return try present(query(&psn) ?? .notImplemented, Self(psn), subject: subject)
    }

    private static func present<Value>(_ status: CGError, _ value: Value, subject: String) throws(DomainError<WindowServerReason>) -> Value? {
        switch status {
        case .success: value
        case .invalidContext: nil
        case let failed: throw DomainError<WindowServerReason>(failed, subject: subject)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct ServerTransport: Sendable {
    package var mainConnectionID: @Sendable () throws(DomainError<WindowServerReason>) -> Int32 = { 1 }
    package var openConnection: @Sendable () throws(DomainError<WindowServerReason>) -> Int32 = { 1 }
    package var releaseConnection: @Sendable (Int32) -> Void = { _ in }
    package var connectionIdentity: @Sendable (Int32) throws(DomainError<WindowServerReason>) -> (process: pid_t, version: UInt32)? = { _ in nil }
    package var applyTransaction: @Sendable ([WindowTransactionOperation], Int32, Bool) throws(DomainError<WindowServerReason>) -> Void = { _, _, _ in }
    package var requestWindowNotifications: @Sendable ([CGWindowID], Int32) throws(DomainError<WindowServerReason>) -> Void = { _, _ in }
    package var subscribeNotifications:
        @Sendable (Set<WindowServerNotification>, Int32, @escaping @Sendable () -> Void, @escaping @Sendable (WindowServerEvent) -> Void) throws(DomainError<WindowServerReason>) ->
            @Sendable () -> Void = { _, _, _, _ in {} }
    package var processDisplayName: @Sendable (pid_t, Int32) -> String? = { pid, _ in ServerConnection.processDisplayName(of: pid) }
    package var isExposeShieldVisible: @Sendable (Int32) -> Bool = { _ in false }
    package var authenticateEvent: @Sendable (CGEvent, pid_t, UInt32) -> Bool = { _, _, _ in false }
    package var setWindowCaptureIgnored: @Sendable (Bool, CGWindowID, Int32) -> CGError = { _, _, _ in .success }
    package var windows: @Sendable (Int32, [CGWindowID], WindowRecord.Fields) -> [WindowRecord]? = { _, _, _ in nil }
    package var managedDisplays: @Sendable (Int32) -> [ManagedDisplayRecord] = { _ in [] }
    package var windowAt: @Sendable (CGPoint, Int32) -> WindowHit? = { _, _ in nil }
    package var windowSpaces: @Sendable (Int32, CGWindowID, UInt32) -> [UInt64]? = { _, _, _ in nil }
    var spaceLayout: @MainActor @Sendable () -> SpaceLayout = { .separate }
    var spaceChanges: @Sendable () -> AsyncStream<Void> = { AsyncStream(unfolding: { nil }) }
    package var setCurrentSpace: @Sendable (Int32, UUID, UInt64) -> Bool = { _, _, _ in true }
    package var setSpacesVisible: @Sendable (Int32, [UInt64], Bool) -> Bool = { _, _, _ in true }
}

enum SkyLightRegistry {
    // --- [CONNECTIONS]

    static func connectionID(_ given: Int32? = nil) throws(DomainError<WindowServerReason>) -> Int32 {
        switch given ?? SLSMainConnectionID?() {
        case nil: throw DomainError<WindowServerReason>(subject: "SLSMainConnectionID", reason: .absent)
        case 0: throw DomainError<WindowServerReason>(subject: "SLSMainConnectionID", reason: .notOpen)
        case let resolved?: resolved
        }
    }

    static func ignoreCapture(_ ignored: Bool, of window: CGWindowID, on connection: Int32) -> CGError {
        SLSSetWindowProperty?(connection, window, "IgnoreForScreencaptureWindowSelection" as CFString, ignored ? kCFBooleanTrue : kCFBooleanFalse) ?? .notImplemented
    }

    static func connectionIdentity(of connection: Int32) throws(DomainError<WindowServerReason>) -> (process: pid_t, version: UInt32)? {
        var (process, version): (pid_t, UInt32) = (0, 0)
        return switch unsafe SLSConnectionGetPIDAndVersion?(connection, &process, &version) ?? .notImplemented {
        case .success: (process, version)
        case .invalidContext: nil
        case let status: throw DomainError<WindowServerReason>(status, subject: "owner of connection \(connection)")
        }
    }

    // --- [TRANSACTIONS]

    static func region(_ bounds: CGRect) throws(DomainError<WindowServerReason>) -> CGSRegion {
        var region: Unmanaged<CGSRegion>?
        let status = withUnsafePointer(to: bounds) { rect in unsafe CGSNewRegionWithRect?(rect, &region) } ?? .notImplemented
        return switch (status, unsafe region?.takeRetainedValue()) {
        case (.success, let created?): created
        case (.success, nil): throw DomainError<WindowServerReason>(CGError.failure, subject: "CGSNewRegionWithRect")
        case (let failed, _): throw DomainError<WindowServerReason>(failed, subject: "CGSNewRegionWithRect")
        }
    }

    static func commit(_ operations: [WindowTransactionOperation], on connection: Int32, synchronous: Bool) throws(DomainError<WindowServerReason>) {
        let transaction: SLSTransaction =
            switch unsafe SLSTransactionCreate?(connection)?.takeRetainedValue() {
            case let created?: created
            case nil: throw DomainError<WindowServerReason>(CGError.notImplemented, subject: "SLSTransactionCreate")
            }
        let staged = try operations.map { operation throws(DomainError<WindowServerReason>) -> Void? in
            switch operation {
            case .alpha(let window, let alpha): SLSTransactionSetWindowAlpha?(transaction, window, alpha)
            case .transform(let window, let transform, let flags): withUnsafePointer(to: transform) { matrix in unsafe SLSTransactionSetWindowTransform?(transaction, window, 0, flags, matrix) }
            case .order(let window, let other, let placement): SLSTransactionOrderWindow?(transaction, window, placement.rawValue, other)
            case .shape(let window, let bounds): try SLSTransactionSetWindowShape?(transaction, window, region(bounds))
            case .cornerRadius(let window, let radius): SLSTransactionSetWindowCornerRadius?(transaction, window, radius)
            case .level(let window, let level): SLSTransactionSetWindowLevel?(transaction, window, level)
            }
        }
        let status = staged.contains { applied in applied == nil } ? CGError.notImplemented : SLSTransactionCommit?(transaction, synchronous ? 1 : 0) ?? .notImplemented
        try DomainError<WindowServerReason>.check(status, subject: "SLSTransactionCommit")
    }

    // --- [NOTIFICATIONS]

    private static let handlers = CallbackRegistry<(missionControl: @Sendable () -> Void, event: @Sendable (WindowServerEvent) -> Void)>()

    private static let notify: @Sendable @convention(c) (UInt32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void = { raw, data, length, context, _ in
        let delivery: (@Sendable () -> Void)? =
            switch (unsafe handlers[context], WindowServerNotification(rawValue: raw)) {
            case let (handler?, .missionControlStateChanged?): handler.missionControl
            case let (handler?, notification?):
                unsafe WindowServerEvent.decoded(notification, RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: data, count: data == nil ? 0 : max(0, length)))).map {
                    (event: WindowServerEvent) -> @Sendable () -> Void in { handler.event(event) }
                }
            case (nil, _), (_, nil): nil
            }
        delivery?()
    }

    static func subscribe(
        _ kinds: Set<WindowServerNotification>, on connection: Int32, _ handler: (missionControl: @Sendable () -> Void, event: @Sendable (WindowServerEvent) -> Void)
    ) throws(DomainError<WindowServerReason>) -> @Sendable () -> Void {
        let operations: (register: SLSConnectionNotifyProcRegistration, remove: SLSConnectionNotifyProcRegistration) =
            switch unsafe (SLSRegisterConnectionNotifyProc, SLSRemoveConnectionNotifyProc) {
            case let (register?, remove?): unsafe (register, remove)
            case (nil, _), (_, nil): throw .init(subject: "SkyLight notification registration", reason: .absent)
            }
        let registration = handlers.register(handler)
        let ordered = kinds.map(\.rawValue).sorted()
        let refusal = ordered.enumerated().lazy.map { index, kind in (index, kind, unsafe operations.register(connection, notify, kind, registration.context)) }.first { _, _, status in
            status != .success
        }
        let installed = ordered.prefix(refusal?.0 ?? ordered.count)
        let stop: @Sendable () -> Void = {
            registration.cancel()
            installed.forEach { kind in _ = unsafe operations.remove(connection, notify, kind, registration.context) }
        }
        return try refusal.map { _, kind, status throws(DomainError<WindowServerReason>) -> @Sendable () -> Void in
            stop()
            throw .init(status, subject: "SLSRegisterConnectionNotifyProc(\(kind))")
        } ?? stop
    }

    // --- [MISSION_CONTROL]

    static func exposeShieldVisible(on connection: Int32) -> Bool {
        let dock = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").map(\.processIdentifier))
        let windowManager = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager").map(\.processIdentifier))
        let displays = (try? Display.ids(.online).map(CGDisplayBounds)) ?? []
        return !(dock.isEmpty && windowManager.isEmpty)
            && windows([], reading: [.title], on: connection)?.contains { record in
                (windowManager.contains(record.ownerPID) && record.level == CGWindowLevelForKey(.utilityWindow) && !record.tags.contains(.hidden)
                    && displays.contains { display in record.bounds.contains(display) })
                    || (dock.contains(record.ownerPID) && record.level == CGWindowLevelForKey(.dockWindow) && record.alpha > 0
                        && record.title.map(["ExposeShieldWindow", "Mission Control"].contains) == true)
            } == true
    }
}

extension ServerTransport {
    static let live = Self(
        mainConnectionID: { () throws(DomainError<WindowServerReason>) -> Int32 in try SkyLightRegistry.connectionID() },
        openConnection: { () throws(DomainError<WindowServerReason>) -> Int32 in
            var created: Int32 = 0
            let status = SLSReleaseConnection == nil ? CGError.notImplemented : unsafe SLSNewConnection?(0, &created) ?? .notImplemented
            return switch (status, created) {
            case (.success, 0): throw DomainError<WindowServerReason>(subject: "SLSNewConnection", reason: .notOpen)
            case (.success, _): created
            case (let failed, _): throw DomainError<WindowServerReason>(failed, subject: "SLSNewConnection")
            }
        }, releaseConnection: { connection in _ = SLSReleaseConnection?(connection) }, connectionIdentity: SkyLightRegistry.connectionIdentity(of:),
        applyTransaction: { operations, connection, synchronous throws(DomainError<WindowServerReason>) in try SkyLightRegistry.commit(operations, on: connection, synchronous: synchronous) },
        requestWindowNotifications: { windows, connection throws(DomainError<WindowServerReason>) in
            try DomainError<WindowServerReason>.check(
                unsafe SLSRequestNotificationsForWindows?(connection, windows, Int32(windows.count)) ?? .notImplemented, subject: "SLSRequestNotificationsForWindows")
        },
        subscribeNotifications: { kinds, connection, missionControl, event throws(DomainError<WindowServerReason>) in try SkyLightRegistry.subscribe(kinds, on: connection, (missionControl, event)) },
        isExposeShieldVisible: SkyLightRegistry.exposeShieldVisible(on:), authenticateEvent: authenticateSkyLightEvent(_:pid:version:),
        setWindowCaptureIgnored: SkyLightRegistry.ignoreCapture(_:of:on:), windows: { connection, ids, fields in SkyLightRegistry.windows(ids, reading: fields, on: connection) },
        managedDisplays: SkyLightRegistry.managedDisplays(on:), windowAt: SkyLightRegistry.window(at:on:),
        windowSpaces: { connection, window, options in
            (copySkyLightWindowSpaces(connection: connection, windows: [window].span, options: options, backend: .preferred) as? [NSNumber])?.map(\.uint64Value)
        }, spaceLayout: { NSScreen.screensHaveSeparateSpaces ? .separate : .shared(primary: Display.main.uuid) },
        spaceChanges: {
            let workspace = NSWorkspace.shared
            let center = workspace.notificationCenter
            let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let token = center.addObserver(of: workspace, for: NSWorkspace.ActiveSpaceDidChangeMessage.self) { _ in continuation.yield() }
            continuation.onTermination = { _ in center.removeObserver(token) }
            return stream
        }, setCurrentSpace: { connection, display, space in setSkyLightCurrentSpace(connection: connection, display: display.uuidString as CFString, space: space) },
        setSpacesVisible: { connection, spaces, visible in setSkyLightSpacesVisibility(connection: connection, spaces: spaces.span, visible: visible) })
}

private struct OwnedConnection: ~Copyable {
    let id: Int32
    let release: @Sendable (Int32) -> Void

    deinit { release(id) }
}

private final class ServerTransaction {
    static let key = "Rasm.WindowServer.Transaction"

    var operations: [WindowTransactionOperation] = []
    var synchronous: Bool

    init(synchronous: Bool) { self.synchronous = synchronous }

    func stage(_ operations: [WindowTransactionOperation], synchronous: Bool) {
        self.operations.append(contentsOf: operations)
        self.synchronous = self.synchronous || synchronous
    }
}

package final class ServerConnection: Sendable {
    // --- [STATE]

    private struct State {
        var observed: Set<CGWindowID> = []
        var submitted: Result<Set<CGWindowID>, DomainError<WindowServerReason>> = .success([])
        var missionControl: Bool?
        var subscribers: [UUID: (stop: @Sendable () -> Void, continuation: AsyncThrowingStream<WindowServerEvent, any Error>.Continuation)] = [:]
    }

    let transport: ServerTransport
    private let eventThread = DedicatedRunLoopThread(name: "WindowServer.notifications")
    private let state = Mutex(State())
    private let queryConnection: Mutex<OwnedConnection>
    private let eventConnection: OwnedConnection

    package let sharedConnectionID: Int32

    package var queryConnectionID: Int32 { queryConnection.withLock { connection in connection.id } }

    package var eventConnectionID: Int32 { eventConnection.id }

    // --- [LIFECYCLE]

    package convenience init() throws(DomainError<WindowServerReason>) { try self.init(transport: .live) }

    package init(transport: ServerTransport) throws(DomainError<WindowServerReason>) {
        self.transport = transport
        sharedConnectionID = try transport.mainConnectionID()
        queryConnection = Mutex(OwnedConnection(id: try transport.openConnection(), release: transport.releaseConnection))
        eventConnection = OwnedConnection(
            id: try eventThread.runLoop.run(transport.openConnection), release: { [eventThread] connection in eventThread.runLoop.run { transport.releaseConnection(connection) } })
    }

    deinit {
        let subscribers = state.withLock { held in exchange(&held.subscribers, with: [:]) }
        eventThread.runLoop.run {
            subscribers.values.forEach { subscriber in
                subscriber.stop()
                subscriber.continuation.finish()
            }
        }
    }

    // --- [CONNECTIONS]

    package func withQueryConnection<Value, Failure: Error>(_ body: (Int32) throws(Failure) -> Value) throws(Failure) -> Value {
        try queryConnection.withLock { connection throws(Failure) in try body(connection.id) }
    }

    package func connectionIdentity(of connectionID: Int32? = nil) throws(DomainError<WindowServerReason>) -> (process: pid_t, version: UInt32)? {
        try transport.connectionIdentity(connectionID ?? sharedConnectionID)
    }

    // --- [TRANSACTIONS]

    package func withTransaction<Value>(synchronous: Bool = false, _ body: () throws(DomainError<WindowServerReason>) -> Value) throws(DomainError<WindowServerReason>) -> Value {
        let thread = Thread.current.threadDictionary
        let held = thread[ServerTransaction.key] as? [ObjectIdentifier: ServerTransaction] ?? [:]
        let id = ObjectIdentifier(self)
        let scope = ServerTransaction(synchronous: synchronous)
        let result = try { () throws(DomainError<WindowServerReason>) in
            thread[ServerTransaction.key] = held.merging([id: scope]) { _, current in current }
            defer { thread[ServerTransaction.key] = held.isEmpty ? nil : held }
            return try body()
        }()
        switch (held[id], scope.operations.isEmpty) {
        case let (parent?, _): parent.stage(scope.operations, synchronous: scope.synchronous)
        case (nil, false): try transport.applyTransaction(scope.operations, sharedConnectionID, scope.synchronous)
        case (nil, true): ()
        }
        return result
    }

    package func performTransaction(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(DomainError<WindowServerReason>) {
        let scopes = Thread.current.threadDictionary[ServerTransaction.key] as? [ObjectIdentifier: ServerTransaction]
        switch (operations.isEmpty, scopes?[ObjectIdentifier(self)]) {
        case (true, _): ()
        case (false, let scope?): scope.stage(operations, synchronous: synchronous)
        case (false, nil): try transport.applyTransaction(operations, sharedConnectionID, synchronous)
        }
    }

    package func setWindowCaptureIgnored(_ ignored: Bool, for windowID: CGWindowID) throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(transport.setWindowCaptureIgnored(ignored, windowID, sharedConnectionID), subject: "SLSSetWindowCaptureIgnore(\(windowID))")
    }

    // --- [NOTIFICATIONS]

    package var observedWindowIDs: Set<CGWindowID> { state.withLock(\.observed) }

    package func setObservedWindows(_ windowIDs: some Sequence<CGWindowID>) { observe { _ in Set(windowIDs) } }

    package func addObservedWindows(_ windowIDs: some Sequence<CGWindowID>) { observe { observed in observed.union(windowIDs) } }

    package func removeObservedWindows(_ windowIDs: some Sequence<CGWindowID>) { observe { observed in observed.subtracting(windowIDs) } }

    package func flushScheduledWindowNotifications() throws(DomainError<WindowServerReason>) {
        _ = try eventThread.runLoop.run { [self] () throws(DomainError<WindowServerReason>) -> Set<CGWindowID> in try submit().get() }
    }

    package func notifications(for kinds: Set<WindowServerNotification>) throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<WindowServerEvent, any Error> {
        try eventThread.runLoop.run { [self] () throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<WindowServerEvent, any Error> in
            _ = try submit().get()
            let (stream, continuation) = AsyncThrowingStream<WindowServerEvent, any Error>.makeStream()
            let id = UUID()
            let stop = try transport.subscribeNotifications(
                kinds, eventConnection.id, { [weak self] in self?.deliver(to: continuation) { server in .missionControlChanged(active: server.exposeShieldVisible) } },
                { [weak self] event in self?.deliver(to: continuation) { _ in event } })
            state.withLock { held in held.subscribers[id] = (stop, continuation) }
            continuation.onTermination = { [weak self] _ in self?.eventThread.runLoop.perform { [weak self] in self?.state.withLock { held in held.subscribers.removeValue(forKey: id) }?.stop() } }
            return stream
        }
    }

    private func observe(_ change: (Set<CGWindowID>) -> Set<CGWindowID>) {
        state.withLock { held in held.observed = change(held.observed) }
        eventThread.runLoop.perform { [weak self] in _ = self?.submit() }
    }

    private func submit() -> Result<Set<CGWindowID>, DomainError<WindowServerReason>> {
        let (prior, wanted) = state.withLock { held in (held.submitted, held.observed) }
        let outcome: Result<Set<CGWindowID>, DomainError<WindowServerReason>> =
            switch prior {
            case .success(wanted): prior
            case .success, .failure:
                Result { () throws(DomainError<WindowServerReason>) -> Set<CGWindowID> in
                    try transport.requestWindowNotifications(wanted.sorted(), eventConnection.id)
                    return wanted
                }
            }
        let failure = outcome[case: \.failure]
        let stranded = state.withLock { held in
            held.submitted = outcome
            return failure.map { _ in held.subscribers.values.map(\.continuation) } ?? []
        }
        stranded.forEach { continuation in continuation.finish(throwing: failure) }
        return outcome
    }

    private func deliver(to continuation: AsyncThrowingStream<WindowServerEvent, any Error>.Continuation, _ event: @escaping @Sendable (ServerConnection) -> WindowServerEvent) {
        eventThread.runLoop.perform { [weak owner = self] in
            _ = owner.map { server in
                let decoded = event(server)
                server.recordNotificationState(decoded)
                return continuation.yield(decoded)
            }
        }
    }

    // --- [MISSION_CONTROL]

    package var isMissionControlActive: Bool { state.withLock(\.missionControl) ?? exposeShieldVisible }

    private var exposeShieldVisible: Bool { withQueryConnection(transport.isExposeShieldVisible) }

    func recordNotificationState(_ event: WindowServerEvent) {
        let known = state.withLock(\.missionControl)
        let next: Bool? =
            switch event {
            case .missionControlChanged(let active): active
            case .frontmostApplicationChanged where known == true, .windowCreated, .windowDestroyed, .windowShown, .windowHidden, .activeSpaceChanged: exposeShieldVisible
            case .frontmostApplicationChanged, .windowMoved, .windowResized, .windowReordered, .windowTitleChanged, .windowAddedToSpace, .windowRemovedFromSpace, .applicationUnresponsive,
                .applicationResponsive, .secureInputChanged:
                nil
            }
        state.withLock { held in held.missionControl = next ?? held.missionControl }
    }

    // --- [EVENTS]

    package static func processDisplayName(of pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.localizedName ?? ProcessInstance.name(of: pid) }

    package func processDisplayName(of pid: pid_t) -> String? { withQueryConnection { queryID in transport.processDisplayName(pid, queryID) } }

    package func authenticateEvent(_ event: CGEvent, pid: pid_t, version: UInt32) -> Bool { transport.authenticateEvent(event, pid, version) }

    package static func setEventWindowLocation(_ event: CGEvent, _ location: CGPoint) { _ = SLEventSetWindowLocation?(event, location) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RawSpan {
    fileprivate func load<Value: BitwiseCopyable>(at offset: Int, as type: Value.Type) -> Value? {
        unsafe byteCount >= offset + MemoryLayout<Value>.size ? unsafeLoadUnaligned(fromByteOffset: offset, as: type) : nil
    }
}
