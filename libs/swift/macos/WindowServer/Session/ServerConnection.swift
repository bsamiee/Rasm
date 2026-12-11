public import Errors
internal import AppKit
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Foundation
internal import PrivateSPI.LaunchServices
internal import PrivateSPI.LayerSurface
internal import PrivateSPI.SkyLightConnection
internal import PrivateSPI.SkyLightProcesses
internal import PrivateSPI.SkyLightQuery
internal import Processes
internal import Synchronization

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
    case windowAddedToSpace(spaceID: UInt64, windowID: CGWindowID)
    case windowRemovedFromSpace(spaceID: UInt64, windowID: CGWindowID)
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

    public func owner(connectionID: Int32? = nil) throws(DomainError<WindowServerReason>) -> (process: pid_t, version: UInt32)? {
        let resolvedConnectionID = connectionID ?? rasm_sls_main_connection_get()
        var connection: Int32 = 0
        let status = unsafe rasm_sls_connection_id_for_psn_get(resolvedConnectionID, number, &connection)
        guard let matched = try Self.present(status, connection, subject: "connection of serial \(number)") else { return nil }
        var (pid, version): (Int32, UInt32) = (0, 0)
        let answer = unsafe rasm_sls_connection_pid_version_get(matched, &pid, &version)
        return try Self.present(answer, (pid, version), subject: "owner of connection \(matched)")
    }

    public func pendingEventAge(connectionID: Int32? = nil) throws(DomainError<WindowServerReason>) -> Duration? {
        let resolvedConnectionID = connectionID ?? rasm_sls_main_connection_get()
        var (seconds, rawFlags): (Double, UInt32) = (0, 0)
        let status = unsafe rasm_sls_app_unresponsive_status_get(resolvedConnectionID, number, &seconds, &rawFlags)
        let answer = CGError(rawValue: status) ?? .failure
        guard answer == .success else { throw DomainError<WindowServerReason>(answer, subject: "unresponsive status of serial \(number)") }
        return SLSApplicationResponsiveness(rawValue: rawFlags).contains(.unresponsive) ? .seconds(seconds) : nil
    }

    public static func front() throws(DomainError<WindowServerReason>) -> Self? {
        try querySerial(subject: "front process") { serial in unsafe rasm_sls_front_psn_get(&serial) }
    }

    public static func keyFocus() throws(DomainError<WindowServerReason>) -> Self? {
        var flag: UInt8 = 0
        return try querySerial(subject: "key-focus process") { serial in unsafe rasm_sls_key_focus_psn_get(&serial, &flag) }
    }

    public static func frontProcess() throws(DomainError<WindowServerReason>) -> pid_t? {
        try front()?.owner()?.process
    }

    public static func keyFocusProcess() throws(DomainError<WindowServerReason>) -> pid_t? {
        try keyFocus()?.owner()?.process
    }

    public static func permittedFrontCount() throws(DomainError<WindowServerReason>) -> Int {
        switch rasm_ls_permitted_front_asns_copy() {
            case nil: 0
            case let listed as [AnyObject]: listed.count
            case let other?:
                throw DomainError<WindowServerReason>(
                    subject: "permitted front list (\(CFCopyTypeIDDescription(CFGetTypeID(other)) as String))",
                    reason: .refused,
                )
        }
    }

    // --- [MUTATIONS]

    public func addToPermittedFront() throws(DomainError<WindowServerReason>) {
        let status = CGError(rawValue: rasm_sls_front_psn_add(number)) ?? .failure
        guard status == .success else {
            throw DomainError<WindowServerReason>(status, subject: "permitted front add of serial \(number)")
        }
    }

    public func removeFromPermittedFront() throws(DomainError<WindowServerReason>) {
        let status = CGError(rawValue: rasm_sls_front_psn_remove(number)) ?? .failure
        guard status == .success else {
            throw DomainError<WindowServerReason>(status, subject: "permitted front remove of serial \(number)")
        }
    }

    public func postEventRecord(_ event: CGEvent) -> CGError {
        CGError(rawValue: rasm_sls_cg_event_record_post(number, event)) ?? .failure
    }

    public func postWindowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(DomainError<WindowServerReason>) {
        guard
            let windowNumberField = WindowServerEventConstants.windowNumberField,
            let compoundSubtypeField = WindowServerEventConstants.compoundSubtypeField,
            let eventType = active ? WindowServerEventConstants.appKitDefinedEventType : WindowServerEventConstants.dockControlEventType,
            let record = CGEvent(source: nil)
        else {
            throw DomainError<WindowServerReason>(subject: "window server event fields", reason: .absent)
        }
        record.type = eventType
        record.setIntegerValueField(compoundSubtypeField, value: active ? 1 : 0)
        record.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(receiver))
        record.setIntegerValueField(windowNumberField, value: Int64(windowID))
        let status = postEventRecord(record)
        guard status == .success else {
            throw DomainError<WindowServerReason>(status, subject: "window focus \(number)")
        }
    }

    // --- [DECODING]

    private static func querySerial(subject: String, _ read: (inout UInt64) -> Int32) throws(DomainError<WindowServerReason>) -> Self? {
        var serial: UInt64 = 0
        return try present(read(&serial), Self(number: serial), subject: subject)
    }

    private static func present<Value>(_ rawStatus: Int32, _ value: Value, subject: String) throws(DomainError<WindowServerReason>) -> Value? {
        let answer = CGError(rawValue: rawStatus) ?? .failure
        return switch answer {
            case .success: value
            case .invalidContext: nil
            default: throw DomainError<WindowServerReason>(answer, subject: subject)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct ServerTransport: Sendable {
    package var mainConnectionID: @Sendable () -> Int32
    package var openConnection: @Sendable () throws(DomainError<WindowServerReason>) -> Int32
    package var releaseConnection: @Sendable (Int32) -> Void
    package var connectionVersion: @Sendable (Int32) throws(DomainError<WindowServerReason>) -> (pid: pid_t, version: UInt32)
    package var applyTransaction: @Sendable ([WindowTransactionOperation], Int32, Bool) throws(DomainError<WindowServerReason>) -> Void
    package var requestWindowNotifications: @Sendable ([CGWindowID], Int32) throws(DomainError<WindowServerReason>) -> Void
    package var subscribeNotifications:
        @Sendable (
            Set<WindowServerNotification>,
            Int32,
            @escaping @Sendable () -> Void,
            @escaping @Sendable (WindowServerEvent) -> Void,
        ) throws(DomainError<WindowServerReason>) -> UInt
    package var unsubscribeNotifications: @Sendable (Set<WindowServerNotification>, Int32, UInt) -> Void
    package var focusFrontProcess: @Sendable (UInt64, CGWindowID?, UInt32) throws(DomainError<WindowServerReason>) -> Void
    package var processSerialNumber: @Sendable (pid_t) -> UInt64?
    package var processDisplayName: @Sendable (pid_t, Int32) -> String?
    package var isExposeShieldVisible: @Sendable (Int32) -> Bool
    package var authenticateEvent: @Sendable (CGEvent, pid_t, UInt32) -> Bool
    package var setWindowCaptureIgnored: @Sendable (Bool, CGWindowID, Int32) -> CGError

    package init(
        mainConnectionID: @escaping @Sendable () -> Int32 = { 1 },
        openConnection: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Int32 = { 1 },
        releaseConnection: @escaping @Sendable (Int32) -> Void = { _ in },
        connectionVersion: @escaping @Sendable (Int32) throws(DomainError<WindowServerReason>) -> (pid: pid_t, version: UInt32) = { _ in (0, 0) },
        applyTransaction: @escaping @Sendable ([WindowTransactionOperation], Int32, Bool) throws(DomainError<WindowServerReason>) -> Void = { _, _, _ in },
        requestWindowNotifications: @escaping @Sendable ([CGWindowID], Int32) throws(DomainError<WindowServerReason>) -> Void = { _, _ in },
        subscribeNotifications:
            @escaping @Sendable (
                Set<WindowServerNotification>,
                Int32,
                @escaping @Sendable () -> Void,
                @escaping @Sendable (WindowServerEvent) -> Void,
            ) throws(DomainError<WindowServerReason>) -> UInt = { _, _, _, _ in 0 },
        unsubscribeNotifications: @escaping @Sendable (Set<WindowServerNotification>, Int32, UInt) -> Void = { _, _, _ in },
        focusFrontProcess: @escaping @Sendable (UInt64, CGWindowID?, UInt32) throws(DomainError<WindowServerReason>) -> Void = { _, _, _ in },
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
        self.focusFrontProcess = focusFrontProcess
        self.processSerialNumber = processSerialNumber
        self.processDisplayName = processDisplayName
        self.isExposeShieldVisible = isExposeShieldVisible
        self.authenticateEvent = authenticateEvent
        self.setWindowCaptureIgnored = setWindowCaptureIgnored
    }
}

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
        let missionControlChanged: @Sendable () -> Void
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
        let token = UInt(bitPattern: context)
        guard let registration = state.withLock({ current in current.registrations[token] }) else { return }
        if notification == .missionControlStateChanged {
            registration.missionControlChanged()
        } else if let event = unsafe decodeEvent(notification, data: data, dataLength: dataLength) {
            registration.handler(event)
        }
    }

    static func applySkyLightTransaction(
        _ operations: [WindowTransactionOperation],
        connectionID: Int32,
        synchronous: Bool,
    ) throws(DomainError<WindowServerReason>) {
        guard !operations.isEmpty else { return }
        guard let transaction = rasm_sls_transaction_create(connectionID) else {
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "SLSTransactionCreate")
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
            guard setStatus == .success else { throw DomainError<WindowServerReason>(setStatus, subject: subject) }
        }
        let commitStatus = CGError(rawValue: transaction.commit(synchronous: synchronous)) ?? .failure
        guard commitStatus == .success else { throw DomainError<WindowServerReason>(commitStatus, subject: "SLSTransactionCommit") }
    }

    static func subscribeSkyLightNotifications(
        _ notifications: Set<WindowServerNotification>,
        connectionID: Int32,
        missionControlChanged: @escaping @Sendable () -> Void,
        handler: @escaping @Sendable (WindowServerEvent) -> Void,
    ) throws(DomainError<WindowServerReason>) -> UInt {
        let token = state.withLock { current in
            let assigned = current.nextToken
            current.nextToken &+= 1
            current.registrations[assigned] = Registration(
                missionControlChanged: missionControlChanged,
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
                _ = state.withLock { current in current.registrations.removeValue(forKey: token) }
                throw DomainError<WindowServerReason>(status, subject: "SLSRegisterConnectionNotifyProc(\(rawNotification))")
            }
        }
        return token
    }

    static func unsubscribeSkyLightNotifications(_ notifications: Set<WindowServerNotification>, connectionID: Int32, token: UInt) {
        let removed = state.withLock { current in current.registrations.removeValue(forKey: token) }
        guard removed != nil else { return }
        let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
        for notification in notifications {
            _ = unsafe rasm_sls_connection_notify_remove(connectionID, skyLightNotificationTrampoline, notification.rawValue, context)
        }
    }

    static func isSkyLightExposeShieldVisible(connectionID: Int32) -> Bool {
        let dockPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").map(\.processIdentifier))
        let windowManagerPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager").map(\.processIdentifier))
        guard
            !dockPIDs.isEmpty || !windowManagerPIDs.isEmpty,
            let query = rasm_sls_window_query_windows_create(connectionID, [] as CFArray, []),
            let iterator = query.windows()
        else { return false }
        var snapshot = SLSWindowSnapshot()
        while unsafe iterator.next(flags: [], into: &snapshot) {
            if windowManagerPIDs.contains(snapshot.owner_pid),
                snapshot.level == CGWindowLevelForKey(.utilityWindow),
                !WindowTags(rawValue: snapshot.tags).contains(.hidden),
                coversDisplay(snapshot.bounds)
            {
                return true
            }
            if dockPIDs.contains(snapshot.owner_pid),
                snapshot.level == CGWindowLevelForKey(.dockWindow),
                snapshot.alpha > 0,
                let title = iterator.copyTitle() as String?,
                missionControlShieldTitles.contains(title)
            {
                return true
            }
        }
        return false
    }
}

public final class ServerConnection: Sendable {
    // --- [STATE]

    private struct Subscription: Sendable {
        let kinds: Set<WindowServerNotification>
        let token: UInt
        let continuation: AsyncThrowingStream<WindowServerEvent, any Error>.Continuation
    }

    private struct NotificationScheduleState: Sendable {
        enum Submission: Sendable {
            case confirmed(Set<CGWindowID>)
            case failed(DomainError<WindowServerReason>)

            func needsUpdate(for windowIDs: Set<CGWindowID>) -> Bool {
                switch self {
                    case .confirmed(let submitted): submitted != windowIDs
                    case .failed: true
                }
            }

            var failure: DomainError<WindowServerReason>? {
                switch self {
                    case .confirmed: nil
                    case .failed(let error): error
                }
            }
        }

        var subscribedWindowIDs: Set<CGWindowID> = []
        var lastSubmission: Submission = .confirmed([])
        var scheduledFlush = false
        var activeMissionControl: Bool?
        var subscribers: [UUID: Subscription] = [:]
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

    private final class EventLoopRequest<Value: Sendable>: Sendable {
        private let condition = NSCondition()
        private let outcome = Mutex<Result<Value, DomainError<WindowServerReason>>?>(nil)

        func complete(with result: Result<Value, DomainError<WindowServerReason>>) {
            condition.lock()
            outcome.withLock { $0 = result }
            condition.signal()
            condition.unlock()
        }

        func value() throws(DomainError<WindowServerReason>) -> Value {
            condition.lock()
            defer { condition.unlock() }
            while true {
                if let result = outcome.withLock({ $0 }) { return try result.get() }
                condition.wait()
            }
        }
    }

    private final class EventConnectionStartup: Sendable {
        let connection = Mutex<OwnedConnection?>(nil)
        let completion = EventLoopRequest<Void>()
    }

    @TaskLocal private static var activeTransactionScope: TransactionScopeBox?

    private let transport: ServerTransport?
    private let runLoop: CFRunLoop
    private let eventThread: DedicatedRunLoopThread?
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
        state.withLock(\.subscribedWindowIDs)
    }

    // --- [INITIALIZATION]

    public init() throws(DomainError<WindowServerReason>) {
        let connectionID = rasm_sls_main_connection_get()
        guard connectionID != 0 else {
            throw DomainError<WindowServerReason>(subject: "SLSMainConnectionID", reason: .notOpen)
        }
        guard let thread = DedicatedRunLoopThread(name: "rasm.windowserver.notifications") else {
            throw DomainError<WindowServerReason>(subject: "WindowServer event run loop", reason: .refused)
        }
        self.transport = nil
        self.runLoop = thread.runLoop
        self.eventThread = thread
        self.sharedConnectionID = connectionID
        let openedQuery = try openLiveConnection()
        let startup = EventConnectionStartup()
        thread.perform {
            let result = Result { () throws(DomainError<WindowServerReason>) in
                try startup.connection.withLock { current throws(DomainError<WindowServerReason>) in
                    current = .live(try openLiveConnection())
                }
            }
            startup.completion.complete(with: result)
        }
        try startup.completion.value()
        guard let openedEvent = startup.connection.withLock({ current in current.take() }) else {
            throw DomainError<WindowServerReason>(subject: "WindowServer event connection", reason: .notOpen)
        }
        self.queryConnection = Mutex(OwnedConnection.live(consume openedQuery))
        self.eventConnection = Mutex(consume openedEvent)
    }

    package init(transport: ServerTransport, runLoop: CFRunLoop = CFRunLoopGetMain()) throws(DomainError<WindowServerReason>) {
        self.transport = transport
        self.runLoop = runLoop
        self.eventThread = nil
        self.sharedConnectionID = transport.mainConnectionID()
        let openedQueryID = try transport.openConnection()
        let ownedQuery = OwnedConnection.injected(InjectedConnection(id: openedQueryID, release: transport.releaseConnection))
        let openedEventID = try transport.openConnection()
        let ownedEvent = OwnedConnection.injected(InjectedConnection(id: openedEventID, release: transport.releaseConnection))
        self.queryConnection = Mutex(consume ownedQuery)
        self.eventConnection = Mutex(consume ownedEvent)
    }

    deinit {
        let active = state.withLock { current in Array(exchange(&current.subscribers, with: [:]).values) }
        defer { eventThread?.stop() }
        guard !active.isEmpty else { return }
        let transport = transport
        let connectionID = eventConnectionID
        let remove: @Sendable () -> Void = {
            for subscription in active {
                if let transport {
                    transport.unsubscribeNotifications(subscription.kinds, connectionID, subscription.token)
                } else {
                    SkyLightRegistry.unsubscribeSkyLightNotifications(subscription.kinds, connectionID: connectionID, token: subscription.token)
                }
                subscription.continuation.finish()
            }
        }
        if let thread = eventThread, CFRunLoopGetCurrent() !== runLoop {
            let completion = EventLoopRequest<Void>()
            thread.perform {
                remove()
                completion.complete(with: .success(()))
            }
            _ = try? completion.value()
        } else {
            remove()
        }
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
        _ body: () throws(DomainError<WindowServerReason>) -> Value,
    ) throws(DomainError<WindowServerReason>) -> Value {
        let ownerID = ObjectIdentifier(self)
        if let active = Self.activeTransactionScope, active.ownerID == ownerID {
            if synchronous {
                active.batch.withLock { current in current.synchronous = true }
            }
            return try body()
        }
        let scope = TransactionScopeBox(ownerID: ownerID, synchronous: synchronous)
        let outcome: Result<Value, DomainError<WindowServerReason>> = Self.$activeTransactionScope.withValue(scope) {
            Result { () throws(DomainError<WindowServerReason>) in
                try body()
            }
        }
        let result = try outcome.get()
        let committed = scope.batch.withLock { current in current }
        if !committed.operations.isEmpty {
            try applyTransaction(committed.operations, synchronous: committed.synchronous)
        }
        return result
    }

    public func performTransaction(
        _ operations: [WindowTransactionOperation],
        synchronous: Bool = false,
    ) throws(DomainError<WindowServerReason>) {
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
        try applyTransaction(operations, synchronous: synchronous)
    }

    private func applyTransaction(_ operations: [WindowTransactionOperation], synchronous: Bool) throws(DomainError<WindowServerReason>) {
        if let transport {
            try transport.applyTransaction(operations, transactionConnectionID, synchronous)
        } else {
            try SkyLightRegistry.applySkyLightTransaction(operations, connectionID: transactionConnectionID, synchronous: synchronous)
        }
    }

    public func setWindowAlpha(_ windowID: CGWindowID, alpha: Float) throws(DomainError<WindowServerReason>) {
        try performTransaction([.alpha(windowID, alpha)])
    }

    public func setWindowTransform(_ windowID: CGWindowID, transform: CGAffineTransform, flags: Int32 = 0) throws(DomainError<WindowServerReason>) {
        try performTransaction([.transform(windowID, transform, flags: flags)])
    }

    public func orderWindow(
        _ windowID: CGWindowID,
        placement: WindowOrderPlacement,
        relativeTo otherWindowID: CGWindowID = kCGNullWindowID,
    ) throws(DomainError<WindowServerReason>) {
        try performTransaction([.order(windowID, relativeTo: otherWindowID, placement: placement)])
    }

    public func setWindowShape(_ windowID: CGWindowID, bounds: CGRect) throws(DomainError<WindowServerReason>) {
        try performTransaction([.shape(windowID, bounds)])
    }

    public func setWindowCornerRadius(_ windowID: CGWindowID, radius: Double) throws(DomainError<WindowServerReason>) {
        try performTransaction([.cornerRadius(windowID, radius)])
    }

    public func setWindowLevel(_ windowID: CGWindowID, level: Int32) throws(DomainError<WindowServerReason>) {
        try performTransaction([.level(windowID, level)])
    }

    public func setWindowCaptureIgnored(_ ignored: Bool, for windowID: CGWindowID) throws(DomainError<WindowServerReason>) {
        let status =
            transport?.setWindowCaptureIgnored(ignored, windowID, sharedConnectionID)
            ?? (CGError(rawValue: rasm_sls_window_capture_ignore_set(sharedConnectionID, windowID, ignored)) ?? .failure)
        guard status == .success else {
            throw DomainError<WindowServerReason>(status, subject: "SLSSetWindowCaptureIgnore(\(windowID))")
        }
    }

    // --- [NOTIFICATIONS]

    public func setObservedWindows(_ windowIDs: some Sequence<CGWindowID>) {
        let next = Set(windowIDs)
        scheduleNotificationUpdate { _ in next }
    }

    public func addObservedWindows(_ windowIDs: some Sequence<CGWindowID>) {
        let incoming = Set(windowIDs)
        scheduleNotificationUpdate { current in current.union(incoming) }
    }

    public func removeObservedWindows(_ windowIDs: some Sequence<CGWindowID>) {
        let removed = Set(windowIDs)
        scheduleNotificationUpdate { current in current.subtracting(removed) }
    }

    public func scheduleWindowNotifications(for windowIDs: [CGWindowID]) {
        addObservedWindows(windowIDs)
    }

    public func flushScheduledWindowNotifications() throws(DomainError<WindowServerReason>) {
        try onEventLoop { [self] () throws(DomainError<WindowServerReason>) in
            try submitScheduledWindowNotifications().get()
        }
    }

    @discardableResult
    private func submitScheduledWindowNotifications() -> Result<Void, DomainError<WindowServerReason>> {
        let (result, subscribers) = eventConnection.withLock { connection -> (Result<Void, DomainError<WindowServerReason>>, [AsyncThrowingStream<WindowServerEvent, any Error>.Continuation]) in
            let snapshot = state.withLock { current -> Set<CGWindowID>? in
                current.scheduledFlush = false
                guard current.lastSubmission.needsUpdate(for: current.subscribedWindowIDs) else { return nil }
                return current.subscribedWindowIDs
            }
            guard let snapshot else { return (.success(()), []) }
            do throws(DomainError<WindowServerReason>) {
                let sortedIDs = snapshot.sorted()
                if let transport {
                    try transport.requestWindowNotifications(sortedIDs, connection.id)
                } else {
                    let status = CGError(rawValue: rasm_sls_window_notifications_request(connection.id, sortedIDs.span)) ?? .failure
                    guard status == .success else { throw DomainError<WindowServerReason>(status, subject: "SLSRequestNotificationsForWindows") }
                }
                state.withLock { current in
                    current.lastSubmission = .confirmed(snapshot)
                }
                return (.success(()), [])
            } catch {
                let subscribers = state.withLock { current in
                    current.lastSubmission = .failed(error)
                    return current.subscribers.values.map(\.continuation)
                }
                return (.failure(error), subscribers)
            }
        }
        if case .failure(let error) = result {
            for subscriber in subscribers { subscriber.finish(throwing: error) }
        }
        return result
    }

    public func notifications(for kinds: Set<WindowServerNotification>) throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<WindowServerEvent, any Error> {
        try onEventLoop { [self] () throws(DomainError<WindowServerReason>) in
            try subscribeNotifications(for: kinds)
        }
    }

    private func subscribeNotifications(for kinds: Set<WindowServerNotification>) throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<WindowServerEvent, any Error> {
        try flushScheduledWindowNotifications()
        let (stream, continuation) = AsyncThrowingStream<WindowServerEvent, any Error>.makeStream()
        let id = UUID()
        try eventConnection.withLock { connection throws(DomainError<WindowServerReason>) in
            if let failure = state.withLock({ current in current.lastSubmission.failure }) { throw failure }
            let onMissionControl: @Sendable () -> Void = { [weak self] in
                self?.deliverNotification(to: continuation) { [weak self] in
                    .missionControlChanged(active: self?.probeMissionControlShield() ?? false)
                }
            }
            let onEvent: @Sendable (WindowServerEvent) -> Void = { [weak self] event in
                self?.deliverNotification(to: continuation) { event }
            }
            let token =
                if let transport {
                    try transport.subscribeNotifications(kinds, connection.id, onMissionControl, onEvent)
                } else {
                    try SkyLightRegistry.subscribeSkyLightNotifications(
                        kinds,
                        connectionID: connection.id,
                        missionControlChanged: onMissionControl,
                        handler: onEvent,
                    )
                }
            continuation.onTermination = { @Sendable [weak self] _ in
                self?.unsubscribeNotifications(for: kinds, token: token, id: id)
            }
            state.withLock { current in current.subscribers[id] = Subscription(kinds: kinds, token: token, continuation: continuation) }
        }
        return stream
    }

    private func deliverNotification(
        to continuation: AsyncThrowingStream<WindowServerEvent, any Error>.Continuation,
        _ event: @escaping @Sendable () -> WindowServerEvent,
    ) {
        let receive: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let decoded = event()
            recordNotificationState(decoded)
            continuation.yield(decoded)
        }
        if let thread = eventThread {
            thread.perform(receive)
        } else {
            receive()
        }
    }

    private func unsubscribeNotifications(for kinds: Set<WindowServerNotification>, token: UInt, id: UUID) {
        let remove: @Sendable () -> Void = { [self] in
            eventConnection.withLock { connection in
                _ = state.withLock { current in current.subscribers.removeValue(forKey: id) }
                if let transport {
                    transport.unsubscribeNotifications(kinds, connection.id, token)
                } else {
                    SkyLightRegistry.unsubscribeSkyLightNotifications(kinds, connectionID: connection.id, token: token)
                }
            }
        }
        if let thread = eventThread {
            thread.perform(remove)
        } else {
            remove()
        }
    }

    // --- [STATE_PROJECTION]

    public var isMissionControlActive: Bool {
        state.withLock(\.activeMissionControl) ?? probeMissionControlShield()
    }

    public static func processDisplayName(of pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.localizedName ?? ProcessInstance.name(of: pid)
    }

    public func processDisplayName(of pid: pid_t) -> String? {
        withQueryConnection { queryID in
            transport?.processDisplayName(pid, queryID) ?? Self.processDisplayName(of: pid)
        }
    }

    public func connectionVersion() throws(DomainError<WindowServerReason>) -> (pid: pid_t, version: UInt32) {
        if let transport {
            return try transport.connectionVersion(sharedConnectionID)
        }
        var pid: pid_t = 0
        var version: UInt32 = 0
        let code = unsafe CGError(rawValue: rasm_sls_connection_pid_version_get(sharedConnectionID, &pid, &version)) ?? .failure
        guard code == .success else { throw DomainError<WindowServerReason>(code, subject: "SLSConnectionGetPIDAndVersion") }
        return (pid, version)
    }

    public func authenticateEvent(_ event: CGEvent, pid: pid_t, version: UInt32) -> Bool {
        transport?.authenticateEvent(event, pid, version) ?? rasm_sls_event_authenticate(event, pid, version)
    }

    public static func setEventWindowLocation(_ event: CGEvent, _ location: CGPoint) {
        rasm_sls_event_window_location_set(event, location)
    }

    public func focusProcess(pid: pid_t, windowID: CGWindowID? = nil, options: UInt32 = 0x2) throws(DomainError<WindowServerReason>) {
        if let transport {
            guard let psn = transport.processSerialNumber(pid) else {
                throw DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .noSuchProcess)
            }
            try transport.focusFrontProcess(psn, windowID, options)
            return
        }
        guard let serial = ProcessSerial(process: pid) else {
            throw DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .noSuchProcess)
        }
        let status = CGError(rawValue: rasm_sls_front_process_set(serial.number, windowID ?? kCGNullWindowID, options)) ?? .failure
        guard status == .success else { throw DomainError<WindowServerReason>(status, subject: "SLSSetFrontProcessWithOptions") }
    }

    public func recordNotificationState(_ event: WindowServerEvent) {
        let needsShieldProbe = state.withLock { current -> Bool in
            switch (event, current.activeMissionControl) {
                case (.missionControlChanged(let active), _):
                    current.activeMissionControl = active
                    return false
                case (.frontmostApplicationChanged, true?),
                    (.windowCreated, _), (.windowDestroyed, _), (.windowShown, _), (.windowHidden, _), (.activeSpaceChanged, _):
                    return true
                default:
                    return false
            }
        }
        guard needsShieldProbe else { return }
        let shieldVisible = probeMissionControlShield()
        state.withLock { current in
            current.activeMissionControl = shieldVisible
        }
    }

    // --- [SUBSCRIPTION_SCHEDULING]

    private func onEventLoop<Value: Sendable>(_ work: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value) throws(DomainError<WindowServerReason>) -> Value {
        guard let thread = eventThread, CFRunLoopGetCurrent() !== thread.runLoop else { return try work() }
        let request = EventLoopRequest<Value>()
        thread.perform {
            request.complete(with: Result { () throws(DomainError<WindowServerReason>) in try work() })
        }
        return try request.value()
    }

    private func scheduleNotificationUpdate(_ change: (Set<CGWindowID>) -> Set<CGWindowID>) {
        let shouldSchedule = state.withLock { current -> Bool in
            let next = change(current.subscribedWindowIDs)
            let needsFlush = next != current.subscribedWindowIDs || current.lastSubmission.needsUpdate(for: next)
            current.subscribedWindowIDs = next
            guard needsFlush else { return false }
            guard !current.scheduledFlush else { return false }
            current.scheduledFlush = true
            return true
        }
        guard shouldSchedule else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            _ = self?.submitScheduledWindowNotifications()
        }
        CFRunLoopWakeUp(runLoop)
    }

    private func probeMissionControlShield() -> Bool {
        withQueryConnection { queryID in
            transport?.isExposeShieldVisible(queryID) ?? SkyLightRegistry.isSkyLightExposeShieldVisible(connectionID: queryID)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func coversDisplay(_ bounds: CGRect) -> Bool {
    var count: UInt32 = 0
    guard unsafe CGGetDisplaysWithRect(bounds, 0, nil, &count) == .success, count > 0 else { return false }
    var displays = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: Int(count))
    guard unsafe CGGetDisplaysWithRect(bounds, count, &displays, &count) == .success else { return false }
    return displays.prefix(Int(count)).contains { bounds.contains(CGDisplayBounds($0)) }
}

private func openLiveConnection() throws(DomainError<WindowServerReason>) -> SLSConnection {
    var created = SLSConnection()
    let status = unsafe CGError(rawValue: rasm_sls_connection_open(&created)) ?? .failure
    guard status == .success else { throw DomainError<WindowServerReason>(status, subject: "SLSNewConnection") }
    guard created.connection_id != 0 else { throw DomainError<WindowServerReason>(subject: "SLSNewConnection", reason: .notOpen) }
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
    if let pointer = unsafe data, dataLength > 0 {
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
                let spaceID = UInt64(payload.space_id)
                return notification == .windowAddedToSpace
                    ? .windowAddedToSpace(spaceID: spaceID, windowID: payload.window_id)
                    : .windowRemovedFromSpace(spaceID: spaceID, windowID: payload.window_id)
            }
        case .missionControlStateChanged:
            nil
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
