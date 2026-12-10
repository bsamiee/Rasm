internal import AppKit
@unsafe @preconcurrency public import CoreFoundation
public import CoreGraphics
internal import Foundation
internal import PrivateSPI.LaunchServices
internal import PrivateSPI.LayerSurface
internal import PrivateSPI.SkyLightConnection
internal import PrivateSPI.SkyLightProcesses
internal import PrivateSPI.SkyLightQuery
internal import Processes
internal import Synchronization
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowOrderPlacement: Int32, Hashable, Sendable {
    case above = 1
    case below = -1
    case out = 0
}

public enum WindowTransactionOperation: Sendable {
    case alpha(CGWindowID, Float)
    case transform(CGWindowID, CGAffineTransform, flags: Int32 = 0)
    case order(CGWindowID, relativeTo: CGWindowID = kCGNullWindowID, placement: WindowOrderPlacement)
    case shape(CGWindowID, CGRect)
    case cornerRadius(CGWindowID, Double)
    case level(CGWindowID, Int32)
}

public enum WindowServerNotification: UInt32, Hashable, CaseIterable, Sendable {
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

public enum WindowServerEvent: Hashable, Sendable {
    case windowDestroyed(CGWindowID)
    case windowMoved(CGWindowID)
    case windowResized(CGWindowID)
    case windowReordered(CGWindowID)
    case windowCreated(CGWindowID)
    case windowShown(CGWindowID)
    case windowHidden(CGWindowID)
    case windowTitleChanged(CGWindowID)
    case windowAddedToSpace(spaceID: SpaceID, windowID: CGWindowID)
    case windowRemovedFromSpace(spaceID: SpaceID, windowID: CGWindowID)
    case missionControlChanged(active: Bool)
    case activeSpaceChanged
    case frontmostApplicationChanged(pid: pid_t, connection: Int32)
    case applicationUnresponsive(pid: pid_t, connection: Int32)
    case applicationResponsive(pid: pid_t, connection: Int32)
    case secureInputChanged(enabled: Bool)
}

public enum WindowServerEventConstants: Sendable {
    public static var windowNumberField: CGEventField? {
        CGEventField(rawValue: rasm_sls_event_window_number_field)
    }

    public static var compoundSubtypeField: CGEventField? {
        CGEventField(rawValue: rasm_sls_event_compound_subtype_field)
    }

    public static var appKitDefinedEventType: CGEventType? {
        CGEventType(rawValue: rasm_sls_event_app_kit_defined_type)
    }

    public static var dockControlEventType: CGEventType? {
        CGEventType(rawValue: rasm_sls_event_dock_control_type)
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let missionControlShieldTitles: Set<String> = ["ExposeShieldWindow", "Mission Control"]

// --- [MODELS] --------------------------------------------------------------------------

public struct ProcessSerial: Hashable, Sendable {
    // --- [PROPERTIES]

    public let number: UInt64

    public var high: UInt32 {
        UInt32(number >> 32)
    }

    public var low: UInt32 {
        UInt32(truncatingIfNeeded: number)
    }

    public static var launchNotificationHighKey: String {
        rasm_sls_app_psn_high_key_get() as String
    }

    public static var launchNotificationLowKey: String {
        rasm_sls_app_psn_low_key_get() as String
    }

    // --- [INITIALIZATION]

    public init(number: UInt64) {
        self.number = number
    }

    public init(high: UInt32, low: UInt32) {
        number = UInt64(high) << 32 | UInt64(low)
    }

    public init?(process: pid_t) {
        var value: UInt64 = 0
        guard unsafe rasm_sls_pid_psn_get(process, &value) else { return nil }
        number = value
    }

    public static func fromLaunchNotification(_ userInfo: [AnyHashable: Any]?) -> Self? {
        guard
            let high = userInfo?[launchNotificationHighKey] as? UInt32,
            let low = userInfo?[launchNotificationLowKey] as? UInt32
        else { return nil }
        return Self(high: high, low: low)
    }

    // --- [QUERIES]

    public func owner(connectionID: Int32? = nil) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        let resolvedConnectionID = connectionID ?? rasm_sls_main_connection_get()
        var connection: Int32 = 0
        let status = unsafe rasm_sls_connection_id_for_psn_get(resolvedConnectionID, number, &connection)
        guard let matched = try Self.present(status, connection, subject: "connection of serial \(number)") else { return nil }
        var (pid, version): (Int32, UInt32) = (0, 0)
        let answer = unsafe rasm_sls_connection_pid_version_get(matched, &pid, &version)
        return try Self.present(answer, (pid, version), subject: "owner of connection \(matched)")
    }

    public func pendingEventAge(connectionID: Int32? = nil) throws(WindowServerError) -> Duration? {
        let resolvedConnectionID = connectionID ?? rasm_sls_main_connection_get()
        var (seconds, rawFlags): (Double, UInt32) = (0, 0)
        let status = unsafe rasm_sls_app_unresponsive_status_get(resolvedConnectionID, number, &seconds, &rawFlags)
        let answer = CGError(rawValue: status) ?? .failure
        guard answer == .success else { throw WindowServerError(answer, subject: "unresponsive status of serial \(number)") }
        return SLSApplicationResponsiveness(rawValue: rawFlags).contains(.unresponsive) ? .seconds(seconds) : nil
    }

    public static func front() throws(WindowServerError) -> Self? {
        try querySerial(subject: "front process") { serial in unsafe rasm_sls_front_psn_get(&serial) }
    }

    public static func keyFocus() throws(WindowServerError) -> Self? {
        var flag: UInt8 = 0
        return try querySerial(subject: "key-focus process") { serial in unsafe rasm_sls_key_focus_psn_get(&serial, &flag) }
    }

    public static func frontProcess() throws(WindowServerError) -> pid_t? {
        try front()?.owner()?.process
    }

    public static func keyFocusProcess() throws(WindowServerError) -> pid_t? {
        try keyFocus()?.owner()?.process
    }

    public static func permittedFrontCount() throws(WindowServerError) -> Int {
        switch rasm_ls_permitted_front_asns_copy() {
            case nil: 0
            case let listed as [AnyObject]: listed.count
            case let other?:
                throw WindowServerError(
                    subject: "permitted front list (\(CFCopyTypeIDDescription(CFGetTypeID(other)) as String))",
                    reason: .refused,
                )
        }
    }

    // --- [MUTATIONS]

    public func addToPermittedFront() throws(WindowServerError) {
        let status = CGError(rawValue: rasm_sls_front_psn_add(number)) ?? .failure
        guard status == .success else {
            throw WindowServerError(status, subject: "permitted front add of serial \(number)")
        }
    }

    public func removeFromPermittedFront() throws(WindowServerError) {
        let status = CGError(rawValue: rasm_sls_front_psn_remove(number)) ?? .failure
        guard status == .success else {
            throw WindowServerError(status, subject: "permitted front remove of serial \(number)")
        }
    }

    public func postEventRecord(_ event: CGEvent) -> CGError {
        CGError(rawValue: rasm_sls_cg_event_record_post(number, event)) ?? .failure
    }

    public func postWindowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(WindowServerError) {
        guard
            let windowNumberField = WindowServerEventConstants.windowNumberField,
            let compoundSubtypeField = WindowServerEventConstants.compoundSubtypeField,
            let eventType = active ? WindowServerEventConstants.appKitDefinedEventType : WindowServerEventConstants.dockControlEventType,
            let record = CGEvent(source: nil)
        else {
            throw WindowServerError(subject: "window server event fields", reason: .absent)
        }
        record.type = eventType
        record.setIntegerValueField(compoundSubtypeField, value: active ? 1 : 0)
        record.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(receiver))
        record.setIntegerValueField(windowNumberField, value: Int64(windowID))
        let status = postEventRecord(record)
        guard status == .success else {
            throw WindowServerError(status, subject: "window focus \(number)")
        }
    }

    // --- [HELPERS]

    private static func querySerial(subject: String, _ read: (inout UInt64) -> Int32) throws(WindowServerError) -> Self? {
        var serial: UInt64 = 0
        return try present(read(&serial), Self(number: serial), subject: subject)
    }

    private static func present<Value>(_ rawStatus: Int32, _ value: Value, subject: String) throws(WindowServerError) -> Value? {
        let answer = CGError(rawValue: rawStatus) ?? .failure
        return switch answer {
            case .success: value
            case .invalidContext: nil
            default: throw WindowServerError(answer, subject: subject)
        }
    }
}

// --- [TRANSPORT] -----------------------------------------------------------------------

package struct ServerTransport: Sendable {
    package var mainConnectionID: @Sendable () -> Int32
    package var openConnection: @Sendable () throws(WindowServerError) -> Int32
    package var releaseConnection: @Sendable (Int32) -> Void
    package var connectionVersion: @Sendable (Int32) throws(WindowServerError) -> (pid: pid_t, version: UInt32)
    package var applyTransaction: @Sendable ([WindowTransactionOperation], Int32, Bool) throws(WindowServerError) -> Void
    package var requestWindowNotifications: @Sendable ([CGWindowID], Int32) throws(WindowServerError) -> Void
    package var subscribeNotifications:
        @Sendable (
            Set<WindowServerNotification>,
            Int32,
            @escaping @Sendable (WindowServerEvent) -> Void,
        ) throws(WindowServerError) -> UInt
    package var unsubscribeNotifications: @Sendable (Set<WindowServerNotification>, Int32, UInt) -> Void
    package var frontmostProcess: @Sendable () throws(WindowServerError) -> UInt64?
    package var focusFrontProcess: @Sendable (UInt64, CGWindowID?, UInt32) throws(WindowServerError) -> Void
    package var processSerialNumber: @Sendable (pid_t) -> UInt64?
    package var processDisplayName: @Sendable (pid_t, Int32) -> String?
    package var isExposeShieldVisible: @Sendable (Int32) -> Bool
    package var authenticateEvent: @Sendable (CGEvent, pid_t, UInt32) -> Bool
    package var setWindowCaptureIgnored: @Sendable (Bool, CGWindowID, Int32) -> CGError

    package init(
        mainConnectionID: @escaping @Sendable () -> Int32 = { 1 },
        openConnection: @escaping @Sendable () throws(WindowServerError) -> Int32 = { 1 },
        releaseConnection: @escaping @Sendable (Int32) -> Void = { _ in },
        connectionVersion: @escaping @Sendable (Int32) throws(WindowServerError) -> (pid: pid_t, version: UInt32) = { _ in (0, 0) },
        applyTransaction: @escaping @Sendable ([WindowTransactionOperation], Int32, Bool) throws(WindowServerError) -> Void = { _, _, _ in },
        requestWindowNotifications: @escaping @Sendable ([CGWindowID], Int32) throws(WindowServerError) -> Void = { _, _ in },
        subscribeNotifications:
            @escaping @Sendable (
                Set<WindowServerNotification>,
                Int32,
                @escaping @Sendable (WindowServerEvent) -> Void,
            ) throws(WindowServerError) -> UInt = { _, _, _ in 0 },
        unsubscribeNotifications: @escaping @Sendable (Set<WindowServerNotification>, Int32, UInt) -> Void = { _, _, _ in },
        frontmostProcess: @escaping @Sendable () throws(WindowServerError) -> UInt64? = { nil },
        focusFrontProcess: @escaping @Sendable (UInt64, CGWindowID?, UInt32) throws(WindowServerError) -> Void = { _, _, _ in },
        processSerialNumber: @escaping @Sendable (pid_t) -> UInt64? = { _ in nil },
        processDisplayName: @escaping @Sendable (pid_t, Int32) -> String? = { pid, _ in ServerConnection.processDisplayName(of: pid) },
        isExposeShieldVisible: @escaping @Sendable (Int32) -> Bool = { _ in false },
        authenticateEvent: @escaping @Sendable (CGEvent, pid_t, UInt32) -> Bool = { _, _, _ in false },
        setWindowCaptureIgnored: @escaping @Sendable (Bool, CGWindowID, Int32) -> CGError = { _, _, _ in .success },
    ) {
        self.mainConnectionID = mainConnectionID
        self.openConnection = openConnection
        self.releaseConnection = releaseConnection
        self.connectionVersion = connectionVersion
        self.applyTransaction = applyTransaction
        self.requestWindowNotifications = requestWindowNotifications
        self.subscribeNotifications = subscribeNotifications
        self.unsubscribeNotifications = unsubscribeNotifications
        self.frontmostProcess = frontmostProcess
        self.focusFrontProcess = focusFrontProcess
        self.processSerialNumber = processSerialNumber
        self.processDisplayName = processDisplayName
        self.isExposeShieldVisible = isExposeShieldVisible
        self.authenticateEvent = authenticateEvent
        self.setWindowCaptureIgnored = setWindowCaptureIgnored
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct InjectedConnection: ~Copyable {
    let id: Int32
    let release: @Sendable (Int32) -> Void

    deinit {
        release(id)
    }
}

private enum OwnedConnection: ~Copyable {
    case live(SLSConnection)
    case injected(InjectedConnection)

    var id: Int32 {
        switch self {
            case .live(let connection): connection.connection_id
            case .injected(let connection): connection.id
        }
    }
}

private enum SkyLightRegistry {
    struct Registration: Sendable {
        let notifications: Set<WindowServerNotification>
        let connectionID: Int32
        let handler: @Sendable (WindowServerEvent) -> Void
    }

    struct State: Sendable {
        var nextToken: UInt = 1
        var registrations: [UInt: Registration] = [:]
    }

    static let state = Mutex(State())

    @unsafe
    static func dispatch(
        rawEvent: UInt32,
        data: UnsafeRawPointer?,
        dataLength: Int,
        context: UnsafeMutableRawPointer?,
    ) {
        guard let context = unsafe context, let notification = SLSWindowNotification(rawValue: rawEvent) else { return }
        guard let event = unsafe decodeEvent(notification, data: data, dataLength: dataLength) else { return }
        let token = UInt(bitPattern: context)
        let handler = state.withLock { current in current.registrations[token]?.handler }
        handler?(event)
    }
}

extension ServerTransport {
    package static let skyLight = Self(
        mainConnectionID: { rasm_sls_main_connection_get() },
        openConnection: { () throws(WindowServerError) -> Int32 in
            throw WindowServerError(CGError.notImplemented, subject: "ServerTransport.skyLight uses RAII SLSConnection")
        },
        releaseConnection: { _ in },
        connectionVersion: { connectionID throws(WindowServerError) -> (pid: pid_t, version: UInt32) in
            var pid: pid_t = 0
            var version: UInt32 = 0
            let code = unsafe CGError(rawValue: rasm_sls_connection_pid_version_get(connectionID, &pid, &version)) ?? .failure
            guard code == .success else { throw WindowServerError(code, subject: "SLSConnectionGetPIDAndVersion") }
            return (pid, version)
        },
        applyTransaction: { operations, connectionID, synchronous throws(WindowServerError) in
            guard !operations.isEmpty else { return }
            guard let transaction = rasm_sls_transaction_create(connectionID) else {
                throw WindowServerError(CGError.cannotComplete, subject: "SLSTransactionCreate")
            }
            for operation in operations {
                let (rawStatus, subject): (Int32, String) =
                    switch operation {
                        case .alpha(let windowID, let alpha):
                            (transaction.setAlpha(alpha, for: windowID), "SLSTransactionSetWindowAlpha")
                        case .transform(let windowID, let transform, let flags):
                            (transaction.setTransform(transform, for: windowID, flags: flags), "SLSTransactionSetWindowTransform")
                        case .order(let windowID, let otherWindowID, let placement):
                            (transaction.order(windowID, mode: placement.rawValue, relativeTo: otherWindowID), "SLSTransactionOrderWindow")
                        case .shape(let windowID, let bounds):
                            (transaction.setShape(bounds, for: windowID), "SLSTransactionSetWindowShape")
                        case .cornerRadius(let windowID, let radius):
                            (transaction.setCornerRadius(radius, for: windowID), "SLSTransactionSetWindowCornerRadius")
                        case .level(let windowID, let level):
                            (transaction.setLevel(level, for: windowID), "SLSTransactionSetWindowLevel")
                    }
                let setStatus = CGError(rawValue: rawStatus) ?? .failure
                guard setStatus == .success else { throw WindowServerError(setStatus, subject: subject) }
            }
            let commitStatus = CGError(rawValue: transaction.commit(synchronous: synchronous)) ?? .failure
            guard commitStatus == .success else { throw WindowServerError(commitStatus, subject: "SLSTransactionCommit") }
        },
        requestWindowNotifications: { windowIDs, connectionID throws(WindowServerError) in
            let rawCode = rasm_sls_window_notifications_request(connectionID, windowIDs.span)
            let status = CGError(rawValue: rawCode) ?? .failure
            guard status == .success else { throw WindowServerError(status, subject: "SLSRequestNotificationsForWindows") }
        },
        subscribeNotifications: { notifications, connectionID, handler throws(WindowServerError) -> UInt in
            let token = SkyLightRegistry.state.withLock { current in
                let assigned = current.nextToken
                current.nextToken &+= 1
                current.registrations[assigned] = SkyLightRegistry.Registration(
                    notifications: notifications,
                    connectionID: connectionID,
                    handler: handler,
                )
                return assigned
            }
            let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
            let ordered = Array(notifications)
            for (index, notification) in ordered.enumerated() {
                let rawNotification = notification.rawValue
                let status =
                    unsafe CGError(
                        rawValue: rasm_sls_connection_notify_register(connectionID, skyLightNotificationTrampoline, rawNotification, context)
                    ) ?? .failure
                guard status == .success else {
                    for prior in ordered.prefix(index) {
                        _ = unsafe rasm_sls_connection_notify_remove(connectionID, skyLightNotificationTrampoline, prior.rawValue, context)
                    }
                    _ = SkyLightRegistry.state.withLock { current in current.registrations.removeValue(forKey: token) }
                    throw WindowServerError(status, subject: "SLSRegisterConnectionNotifyProc(\(rawNotification))")
                }
            }
            return token
        },
        unsubscribeNotifications: { notifications, connectionID, token in
            let removed = SkyLightRegistry.state.withLock { current in current.registrations.removeValue(forKey: token) }
            guard removed != nil else { return }
            let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
            for notification in notifications {
                _ = unsafe rasm_sls_connection_notify_remove(connectionID, skyLightNotificationTrampoline, notification.rawValue, context)
            }
        },
        frontmostProcess: { () throws(WindowServerError) -> UInt64? in
            var psn: UInt64 = 0
            let status = unsafe CGError(rawValue: rasm_sls_front_psn_get(&psn)) ?? .failure
            guard status == .success else { throw WindowServerError(status, subject: "SLSGetFrontProcess") }
            return psn == 0 ? nil : psn
        },
        focusFrontProcess: { psn, windowID, options throws(WindowServerError) in
            let status = CGError(rawValue: rasm_sls_front_process_set(psn, windowID ?? kCGNullWindowID, options)) ?? .failure
            guard status == .success else { throw WindowServerError(status, subject: "SLSSetFrontProcessWithOptions") }
        },
        processSerialNumber: { pid in
            var psn: UInt64 = 0
            return unsafe rasm_sls_pid_psn_get(pid, &psn) ? psn : nil
        },
        processDisplayName: { pid, _ in
            ServerConnection.processDisplayName(of: pid)
        },
        isExposeShieldVisible: { connectionID in
            guard
                let query = rasm_sls_window_query_windows_create(connectionID, [] as CFArray, []),
                let iterator = query.windows()
            else { return false }
            var snapshot = SLSWindowSnapshot()
            while unsafe iterator.next(flags: [], into: &snapshot) {
                if let title = iterator.copyTitle() as String?, missionControlShieldTitles.contains(title) {
                    return true
                }
            }
            return false
        },
        authenticateEvent: { event, pid, version in
            rasm_sls_event_authenticate(event, pid, version)
        },
        setWindowCaptureIgnored: { ignored, windowID, connectionID in
            CGError(rawValue: rasm_sls_window_capture_ignore_set(connectionID, windowID, ignored)) ?? .failure
        },
    )
}

public final class ServerConnection: Sendable {
    // --- [STATE]

    private struct NotificationScheduleState: Sendable {
        var activeWindowIDs: Set<CGWindowID> = []
        var scheduledFlush = false
        var activeMissionControl = false
        var missionControlSignals = false
        var lastError: WindowServerError?
    }

    private final class TransactionScopeBox: Sendable {
        struct Batch: Sendable {
            var operations: [WindowTransactionOperation] = []
            var synchronous: Bool
        }

        let ownerID: ObjectIdentifier
        let batch: Mutex<Batch>

        init(ownerID: ObjectIdentifier, synchronous: Bool) {
            self.ownerID = ownerID
            self.batch = Mutex(Batch(synchronous: synchronous))
        }
    }

    @TaskLocal private static var activeTransactionScope: TransactionScopeBox?

    private let transport: ServerTransport
    private let runLoop: CFRunLoop
    private let state = Mutex(NotificationScheduleState())
    private let queryConnection: Mutex<OwnedConnection>
    private let eventConnection: Mutex<OwnedConnection>

    public let sharedConnectionID: Int32

    public var transactionConnectionID: Int32 {
        sharedConnectionID
    }

    public var queryConnectionID: Int32 {
        queryConnection.withLock { connection in connection.id }
    }

    public var eventConnectionID: Int32 {
        eventConnection.withLock { connection in connection.id }
    }

    public var observedWindowIDs: Set<CGWindowID> {
        state.withLock(\.activeWindowIDs)
    }

    // --- [INITIALIZATION]

    public init(runLoop: CFRunLoop = CFRunLoopGetMain()) throws(WindowServerError) {
        self.transport = .skyLight
        self.runLoop = runLoop
        self.sharedConnectionID = rasm_sls_main_connection_get()
        let openedQuery = try openLiveConnection()
        let openedEvent = try openLiveConnection()
        self.queryConnection = Mutex(OwnedConnection.live(consume openedQuery))
        self.eventConnection = Mutex(OwnedConnection.live(consume openedEvent))
    }

    package init(transport: ServerTransport, runLoop: CFRunLoop = CFRunLoopGetMain()) throws(WindowServerError) {
        self.transport = transport
        self.runLoop = runLoop
        self.sharedConnectionID = transport.mainConnectionID()
        let openedQueryID = try transport.openConnection()
        let ownedQuery = OwnedConnection.injected(InjectedConnection(id: openedQueryID, release: transport.releaseConnection))
        let openedEventID = try transport.openConnection()
        let ownedEvent = OwnedConnection.injected(InjectedConnection(id: openedEventID, release: transport.releaseConnection))
        self.queryConnection = Mutex(consume ownedQuery)
        self.eventConnection = Mutex(consume ownedEvent)
    }

    // --- [CONNECTIONS]

    public func withQueryConnection<Value, Failure: Error>(
        _ body: (Int32) throws(Failure) -> Value
    ) throws(Failure) -> Value {
        try queryConnection.withLock { connection throws(Failure) in
            try body(connection.id)
        }
    }

    // --- [TRANSACTIONS]

    public func withTransactionScope<Value>(
        synchronous: Bool = false,
        _ body: () throws(WindowServerError) -> Value,
    ) throws(WindowServerError) -> Value {
        let ownerID = ObjectIdentifier(self)
        if let active = Self.activeTransactionScope, active.ownerID == ownerID {
            if synchronous {
                active.batch.withLock { current in current.synchronous = true }
            }
            return try body()
        }
        let scope = TransactionScopeBox(ownerID: ownerID, synchronous: synchronous)
        let outcome: Result<Value, WindowServerError> = Self.$activeTransactionScope.withValue(scope) {
            Result { () throws(WindowServerError) in
                try body()
            }
        }
        let result = try outcome.get()
        let committed = scope.batch.withLock { current in current }
        if !committed.operations.isEmpty {
            try transport.applyTransaction(committed.operations, transactionConnectionID, committed.synchronous)
        }
        return result
    }

    public func performTransaction(
        _ operations: [WindowTransactionOperation],
        synchronous: Bool = false,
    ) throws(WindowServerError) {
        guard !operations.isEmpty else { return }
        if let scope = Self.activeTransactionScope, scope.ownerID == ObjectIdentifier(self) {
            scope.batch.withLock { current in
                current.operations.append(contentsOf: operations)
                if synchronous {
                    current.synchronous = true
                }
            }
            return
        }
        try transport.applyTransaction(operations, transactionConnectionID, synchronous)
    }

    public func setWindowAlpha(_ windowID: CGWindowID, alpha: Float) throws(WindowServerError) {
        try performTransaction([.alpha(windowID, alpha)])
    }

    public func setWindowTransform(_ windowID: CGWindowID, transform: CGAffineTransform, flags: Int32 = 0) throws(WindowServerError) {
        try performTransaction([.transform(windowID, transform, flags: flags)])
    }

    public func orderWindow(
        _ windowID: CGWindowID,
        placement: WindowOrderPlacement,
        relativeTo otherWindowID: CGWindowID = kCGNullWindowID,
    ) throws(WindowServerError) {
        try performTransaction([.order(windowID, relativeTo: otherWindowID, placement: placement)])
    }

    public func setWindowShape(_ windowID: CGWindowID, bounds: CGRect) throws(WindowServerError) {
        try performTransaction([.shape(windowID, bounds)])
    }

    public func setWindowCornerRadius(_ windowID: CGWindowID, radius: Double) throws(WindowServerError) {
        try performTransaction([.cornerRadius(windowID, radius)])
    }

    public func setWindowLevel(_ windowID: CGWindowID, level: Int32) throws(WindowServerError) {
        try performTransaction([.level(windowID, level)])
    }

    public func setWindowCaptureIgnored(_ ignored: Bool, for windowID: CGWindowID) throws(WindowServerError) {
        let status = transport.setWindowCaptureIgnored(ignored, windowID, sharedConnectionID)
        guard status == .success else {
            throw WindowServerError(status, subject: "SLSSetWindowCaptureIgnore(\(windowID))")
        }
    }

    // --- [NOTIFICATIONS]

    public func setObservedWindows(_ windowIDs: some Sequence<CGWindowID>) {
        let next = Set(windowIDs)
        scheduleNotificationUpdate { current in
            guard current.activeWindowIDs != next else { return false }
            current.activeWindowIDs = next
            return true
        }
    }

    public func addObservedWindows(_ windowIDs: some Sequence<CGWindowID>) {
        let incoming = Set(windowIDs)
        guard !incoming.isEmpty else { return }
        scheduleNotificationUpdate { current in
            let priorCount = current.activeWindowIDs.count
            current.activeWindowIDs.formUnion(incoming)
            return current.activeWindowIDs.count != priorCount
        }
    }

    public func removeObservedWindows(_ windowIDs: some Sequence<CGWindowID>) {
        let removed = Set(windowIDs)
        guard !removed.isEmpty else { return }
        scheduleNotificationUpdate { current in
            let priorCount = current.activeWindowIDs.count
            current.activeWindowIDs.subtract(removed)
            return current.activeWindowIDs.count != priorCount
        }
    }

    public func scheduleWindowNotifications(for windowIDs: [CGWindowID]) {
        addObservedWindows(windowIDs)
    }

    public func flushScheduledWindowNotifications() {
        let snapshot: [CGWindowID]? = state.withLock { current in
            guard current.scheduledFlush else { return nil }
            current.scheduledFlush = false
            return Array(current.activeWindowIDs)
        }
        guard let activeWindowIDs = snapshot else { return }
        do throws(WindowServerError) {
            try transport.requestWindowNotifications(activeWindowIDs, eventConnectionID)
        } catch {
            state.withLock { current in current.lastError = error }
        }
    }

    public func notifications(for kinds: Set<WindowServerNotification>) -> AsyncStream<WindowServerEvent> {
        let transport = transport
        let connectionID = eventConnectionID
        return AsyncStream { continuation in
            do throws(WindowServerError) {
                let token = try transport.subscribeNotifications(kinds, connectionID) { [weak self] event in
                    self?.recordNotificationState(event)
                    continuation.yield(event)
                }
                continuation.onTermination = { @Sendable _ in
                    transport.unsubscribeNotifications(kinds, connectionID, token)
                }
            } catch {
                continuation.finish()
            }
        }
    }

    // --- [STATE_PROJECTION]

    public var isMissionControlActive: Bool {
        let snapshot = state.withLock { current in (current.missionControlSignals, current.activeMissionControl) }
        return snapshot.0 ? snapshot.1 : withQueryConnection { queryID in transport.isExposeShieldVisible(queryID) }
    }

    public static func processDisplayName(of pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.localizedName ?? ProcessInstance.name(of: pid)
    }

    public func processDisplayName(of pid: pid_t) -> String? {
        transport.processDisplayName(pid, sharedConnectionID) ?? Self.processDisplayName(of: pid)
    }

    public func connectionVersion() throws(WindowServerError) -> (pid: pid_t, version: UInt32) {
        try transport.connectionVersion(sharedConnectionID)
    }

    public func authenticateEvent(_ event: CGEvent, pid: pid_t, version: UInt32) -> Bool {
        transport.authenticateEvent(event, pid, version)
    }

    public static func setEventWindowLocation(_ event: CGEvent, _ location: CGPoint) {
        rasm_sls_event_window_location_set(event, location)
    }

    public static func isSymbolicHotKeyEnabled(_ hotKeyID: UInt32) -> Bool {
        rasm_sls_symbolic_hotkey_get(hotKeyID)
    }

    public static func setSymbolicHotKey(_ hotKeyID: UInt32, enabled: Bool) throws(WindowServerError) {
        let status = CGError(rawValue: rasm_sls_symbolic_hotkey_set(hotKeyID, enabled)) ?? .failure
        guard status == .success else {
            throw WindowServerError(status, subject: "SLSSetSymbolicHotKeyEnabled(\(hotKeyID))")
        }
    }

    public func focusProcess(pid: pid_t, windowID: CGWindowID? = nil, options: UInt32 = 0x2) throws(WindowServerError) {
        guard let psn = transport.processSerialNumber(pid) else {
            throw WindowServerError(subject: "pid \(pid)", reason: .noSuchProcess)
        }
        try transport.focusFrontProcess(psn, windowID, options)
    }

    public func recordNotificationState(_ event: WindowServerEvent) {
        let needsShieldProbe = state.withLock { current -> Bool in
            switch (event, current.missionControlSignals, current.activeMissionControl) {
                case (.missionControlChanged(let active), _, _):
                    current.missionControlSignals = true
                    current.activeMissionControl = active
                    return false
                case (.frontmostApplicationChanged, true, true):
                    return true
                default:
                    return false
            }
        }
        guard needsShieldProbe else { return }
        let shieldVisible = withQueryConnection { queryID in transport.isExposeShieldVisible(queryID) }
        state.withLock { current in
            current.activeMissionControl = shieldVisible
        }
    }

    // --- [HELPERS]

    private func scheduleNotificationUpdate(_ mutate: (inout NotificationScheduleState) -> Bool) {
        let shouldSchedule = state.withLock { current -> Bool in
            guard mutate(&current) else { return false }
            guard !current.scheduledFlush else { return false }
            current.scheduledFlush = true
            return true
        }
        guard shouldSchedule else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            self?.flushScheduledWindowNotifications()
        }
        CFRunLoopWakeUp(runLoop)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func openLiveConnection() throws(WindowServerError) -> SLSConnection {
    var created = SLSConnection()
    let status = unsafe CGError(rawValue: rasm_sls_connection_open(&created)) ?? .failure
    guard status == .success, created.connection_id != 0 else {
        throw WindowServerError(status, subject: "SLSNewConnection")
    }
    return created
}

private let skyLightNotificationTrampoline: @Sendable @convention(c) (UInt32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void = {
    rawEvent,
    data,
    dataLength,
    context,
    _ in
    unsafe SkyLightRegistry.dispatch(rawEvent: rawEvent, data: data, dataLength: dataLength, context: context)
}

@unsafe
private func decodeEvent(_ notification: SLSWindowNotification, data: UnsafeRawPointer?, dataLength: Int) -> WindowServerEvent? {
    if let pointer = unsafe data {
        return decodeEvent(notification, payload: unsafe RawSpan(_unsafeStart: pointer, byteCount: dataLength))
    }
    return decodeEvent(notification, payload: nil)
}

private func decodeEvent(_ notification: SLSWindowNotification, payload payloadSpan: RawSpan?) -> WindowServerEvent? {
    switch notification {
        case .windowDestroyed:
            decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowDestroyed)
        case .windowMoved:
            decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowMoved)
        case .windowResized:
            decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowResized)
        case .windowReordered:
            decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowReordered)
        case .windowCreated:
            decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowCreated)
        case .windowShown:
            decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowShown)
        case .windowHidden:
            decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowHidden)
        case .windowTitleChanged:
            decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowTitleChanged)
        case .windowAddedToSpace, .windowRemovedFromSpace:
            decodeSpacePayload(payloadSpan).map { payload in
                let spaceID = SpaceID(payload.space_id)
                return notification == .windowAddedToSpace
                    ? .windowAddedToSpace(spaceID: spaceID, windowID: payload.window_id)
                    : .windowRemovedFromSpace(spaceID: spaceID, windowID: payload.window_id)
            }
        case .missionControlStateChanged:
            .missionControlChanged(active: (decodeUInt32Payload(payloadSpan) ?? 1) != 0)
        case .activeSpaceChanged:
            .activeSpaceChanged
        case .frontmostApplicationChanged, .applicationUnresponsive, .applicationResponsive:
            decodeProcessPayload(payloadSpan).map { payload in
                switch notification {
                    case .frontmostApplicationChanged: .frontmostApplicationChanged(pid: payload.pid, connection: payload.connection)
                    case .applicationUnresponsive: .applicationUnresponsive(pid: payload.pid, connection: payload.connection)
                    default: .applicationResponsive(pid: payload.pid, connection: payload.connection)
                }
            }
        case .secureInputEnabled:
            .secureInputChanged(enabled: true)
        case .secureInputDisabled:
            .secureInputChanged(enabled: false)
    }
}

private func decodeUInt32Payload(_ payload: RawSpan?) -> UInt32? {
    var value: UInt32 = 0
    return unsafe rasm_sls_uint32_notification_payload_decode(payload, &value) ? value : nil
}

private func decodeSpacePayload(_ payload: RawSpan?) -> SLSSpaceNotificationPayload? {
    var value = SLSSpaceNotificationPayload(space_id: 0, window_id: 0, reserved: 0)
    return unsafe rasm_sls_space_notification_payload_decode(payload, &value) ? value : nil
}

private func decodeProcessPayload(_ payload: RawSpan?) -> SLSProcessNotificationPayload? {
    var value = SLSProcessNotificationPayload(minor: 0, major: 0, length: 0, connection: 0, pid: 0)
    return unsafe rasm_sls_process_notification_payload_decode(payload, &value) ? value : nil
}
