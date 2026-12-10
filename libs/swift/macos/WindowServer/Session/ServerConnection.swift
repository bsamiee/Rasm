internal import AppKit
@unsafe @preconcurrency public import CoreFoundation
public import CoreGraphics
internal import Foundation
internal import PrivateSPI.SkyLightProcesses
internal import PrivateSPI.SkyLightSession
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

    fileprivate var spi: SLSWindowNotification {
        switch self {
            case .applicationUnresponsive: .applicationUnresponsive
            case .applicationResponsive: .applicationResponsive
            case .secureInputEnabled: .secureInputEnabled
            case .secureInputDisabled: .secureInputDisabled
            case .windowDestroyed: .windowDestroyed
            case .windowMoved: .windowMoved
            case .windowResized: .windowResized
            case .windowReordered: .windowReordered
            case .windowCreated: .windowCreated
            case .windowShown: .windowShown
            case .windowHidden: .windowHidden
            case .windowTitleChanged: .windowTitleChanged
            case .windowAddedToSpace: .windowAddedToSpace
            case .windowRemovedFromSpace: .windowRemovedFromSpace
            case .missionControlStateChanged: .missionControlStateChanged
            case .activeSpaceChanged: .activeSpaceChanged
            case .frontmostApplicationChanged: .frontmostApplicationChanged
        }
    }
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

// --- [TRANSPORT] -----------------------------------------------------------------------

package struct ServerTransport: Sendable {
    package var mainConnectionID: @Sendable () -> Int32
    package var openConnection: @Sendable () throws(WindowServerError) -> Int32
    package var releaseConnection: @Sendable (Int32) -> Void
    package var connectionVersion: @Sendable (Int32) throws(WindowServerError) -> (pid: pid_t, version: UInt32)
    package var applyTransaction: @Sendable ([WindowTransactionOperation], Int32) throws(WindowServerError) -> Void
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

    package init(
        mainConnectionID: @escaping @Sendable () -> Int32 = { 1 },
        openConnection: @escaping @Sendable () throws(WindowServerError) -> Int32 = { 1 },
        releaseConnection: @escaping @Sendable (Int32) -> Void = { _ in },
        connectionVersion: @escaping @Sendable (Int32) throws(WindowServerError) -> (pid: pid_t, version: UInt32) = { _ in (0, 0) },
        applyTransaction: @escaping @Sendable ([WindowTransactionOperation], Int32) throws(WindowServerError) -> Void = { _, _ in },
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
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let missionControlShieldTitles: Set<String> = ["ExposeShieldWindow", "Mission Control"]

// --- [SERVICES] ------------------------------------------------------------------------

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
            var connectionID: Int32 = 0
            let code = unsafe CGError(rawValue: rasm_sls_connection_open(&connectionID)) ?? .failure
            guard code == .success else { throw WindowServerError(code, subject: "SLSConnectionOpen") }
            return connectionID
        },
        releaseConnection: { connectionID in
            _ = rasm_sls_connection_release(connectionID)
        },
        connectionVersion: { connectionID throws(WindowServerError) -> (pid: pid_t, version: UInt32) in
            var pid: pid_t = 0
            var version: UInt32 = 0
            let code = unsafe CGError(rawValue: rasm_sls_connection_pid_version_get(connectionID, &pid, &version)) ?? .failure
            guard code == .success else { throw WindowServerError(code, subject: "SLSConnectionGetPIDAndVersion") }
            return (pid, version)
        },
        applyTransaction: { operations, connectionID throws(WindowServerError) in
            guard !operations.isEmpty else { return }
            guard let transaction = rasm_sls_transaction_create(connectionID) else {
                throw WindowServerError(CGError.cannotComplete, subject: "SLSTransactionCreate")
            }
            for operation in operations {
                let (rawStatus, subject): (Int32, String) =
                    switch operation {
                        case .alpha(let windowID, let alpha):
                            (rasm_sls_transaction_window_alpha_set(transaction, windowID, alpha), "SLSTransactionSetWindowAlpha")
                        case .transform(let windowID, let transform, let flags):
                            (
                                withUnsafePointer(to: transform) { pointer in
                                    unsafe rasm_sls_transaction_window_transform_set(transaction, windowID, 0, flags, pointer)
                                },
                                "SLSTransactionSetWindowTransform",
                            )
                        case .order(let windowID, let otherWindowID, let placement):
                            (
                                rasm_sls_transaction_window_order_set(transaction, windowID, placement.rawValue, otherWindowID),
                                "SLSTransactionOrderWindowGroup",
                            )
                    }
                let setStatus = CGError(rawValue: rawStatus) ?? .failure
                guard setStatus == .success else { throw WindowServerError(setStatus, subject: subject) }
            }
            let commitStatus = CGError(rawValue: rasm_sls_transaction_commit(transaction, 0)) ?? .failure
            guard commitStatus == .success else { throw WindowServerError(commitStatus, subject: "SLSTransactionCommit") }
        },
        requestWindowNotifications: { windowIDs, connectionID throws(WindowServerError) in
            guard !windowIDs.isEmpty else { return }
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
                let spiRaw = notification.spi.rawValue
                let status = unsafe CGError(rawValue: rasm_sls_connection_notify_register(connectionID, skyLightNotificationTrampoline, spiRaw, context)) ?? .failure
                guard status == .success else {
                    for prior in ordered.prefix(index) {
                        _ = unsafe rasm_sls_connection_notify_remove(connectionID, skyLightNotificationTrampoline, prior.spi.rawValue, context)
                    }
                    _ = SkyLightRegistry.state.withLock { current in current.registrations.removeValue(forKey: token) }
                    throw WindowServerError(status, subject: "SLSRegisterConnectionNotifyProc(\(spiRaw))")
                }
            }
            return token
        },
        unsubscribeNotifications: { notifications, connectionID, token in
            let removed = SkyLightRegistry.state.withLock { current in current.registrations.removeValue(forKey: token) }
            guard removed != nil else { return }
            let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
            for notification in notifications {
                _ = unsafe rasm_sls_connection_notify_remove(connectionID, skyLightNotificationTrampoline, notification.spi.rawValue, context)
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
                let query = rasm_sls_window_query_windows_create(connectionID, [] as CFArray, 0),
                let iterator = rasm_sls_window_query_result_windows_copy(query)
            else { return false }
            while rasm_sls_window_iterator_advance(iterator) {
                if let title = rasm_sls_window_iterator_title_copy(iterator) as String?, missionControlShieldTitles.contains(title) {
                    return true
                }
            }
            return false
        },
        authenticateEvent: { event, pid, version in
            rasm_sls_event_authenticate(event, pid, version)
        },
    )
}

public final class ServerConnection: Sendable {
    // --- [STATE]

    private struct NotificationScheduleState: Sendable {
        var pendingWindowIDs: Set<CGWindowID> = []
        var scheduledFlush = false
        var activeMissionControl = false
        var missionControlSignals = false
        var lastError: WindowServerError?
    }

    private let transport: ServerTransport
    private let runLoop: CFRunLoop
    private let state = Mutex(NotificationScheduleState())

    public let sharedConnectionID: Int32
    public let eventConnectionID: Int32
    public let transactionConnectionID: Int32

    // --- [INITIALIZATION]

    public convenience init() throws(WindowServerError) {
        try self.init(transport: .skyLight, runLoop: CFRunLoopGetMain())
    }

    package init(transport: ServerTransport, runLoop: CFRunLoop = CFRunLoopGetMain()) throws(WindowServerError) {
        self.transport = transport
        self.runLoop = runLoop
        sharedConnectionID = transport.mainConnectionID()
        eventConnectionID = try transport.openConnection()
        do throws(WindowServerError) {
            transactionConnectionID = try transport.openConnection()
        } catch {
            transport.releaseConnection(eventConnectionID)
            throw error
        }
    }

    deinit {
        transport.releaseConnection(eventConnectionID)
        transport.releaseConnection(transactionConnectionID)
    }

    // --- [TRANSACTIONS]

    public func performTransaction(_ operations: [WindowTransactionOperation]) throws(WindowServerError) {
        try transport.applyTransaction(operations, transactionConnectionID)
    }

    public func setWindowAlpha(_ windowID: CGWindowID, alpha: Float) throws(WindowServerError) {
        try performTransaction([.alpha(windowID, alpha)])
    }

    public func setWindowTransform(_ windowID: CGWindowID, transform: CGAffineTransform, flags: Int32 = 0) throws(WindowServerError) {
        try performTransaction([.transform(windowID, transform, flags: flags)])
    }

    public func orderWindow(_ windowID: CGWindowID, placement: WindowOrderPlacement, relativeTo otherWindowID: CGWindowID = kCGNullWindowID) throws(WindowServerError) {
        try performTransaction([.order(windowID, relativeTo: otherWindowID, placement: placement)])
    }

    // --- [NOTIFICATIONS]

    public func scheduleWindowNotifications(for windowIDs: [CGWindowID]) {
        guard !windowIDs.isEmpty else { return }
        let shouldSchedule = state.withLock { current in
            current.pendingWindowIDs.formUnion(windowIDs)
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

    public func flushScheduledWindowNotifications() {
        let batch = state.withLock { current -> [CGWindowID] in
            current.scheduledFlush = false
            let drained = Array(current.pendingWindowIDs)
            current.pendingWindowIDs.removeAll(keepingCapacity: true)
            return drained
        }
        guard !batch.isEmpty else { return }
        do throws(WindowServerError) {
            try transport.requestWindowNotifications(batch, eventConnectionID)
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
        return snapshot.0 ? snapshot.1 : transport.isExposeShieldVisible(sharedConnectionID)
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
        let shieldVisible = transport.isExposeShieldVisible(sharedConnectionID)
        state.withLock { current in
            current.activeMissionControl = shieldVisible
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    switch notification {
        case .windowDestroyed:
            unsafe decodeUInt32Payload(data: data, dataLength: dataLength).map(WindowServerEvent.windowDestroyed)
        case .windowMoved:
            unsafe decodeUInt32Payload(data: data, dataLength: dataLength).map(WindowServerEvent.windowMoved)
        case .windowResized:
            unsafe decodeUInt32Payload(data: data, dataLength: dataLength).map(WindowServerEvent.windowResized)
        case .windowReordered:
            unsafe decodeUInt32Payload(data: data, dataLength: dataLength).map(WindowServerEvent.windowReordered)
        case .windowCreated:
            unsafe decodeUInt32Payload(data: data, dataLength: dataLength).map(WindowServerEvent.windowCreated)
        case .windowShown:
            unsafe decodeUInt32Payload(data: data, dataLength: dataLength).map(WindowServerEvent.windowShown)
        case .windowHidden:
            unsafe decodeUInt32Payload(data: data, dataLength: dataLength).map(WindowServerEvent.windowHidden)
        case .windowTitleChanged:
            unsafe decodeUInt32Payload(data: data, dataLength: dataLength).map(WindowServerEvent.windowTitleChanged)
        case .windowAddedToSpace, .windowRemovedFromSpace:
            unsafe decodePayload(
                data: data,
                dataLength: dataLength,
                initial: SLSSpaceNotificationPayload(space_id: 0, window_id: 0, reserved: 0),
                decoder: rasm_sls_space_notification_payload_decode,
            ).map { payload in
                let spaceID = SpaceID(payload.space_id)
                return notification == .windowAddedToSpace
                    ? .windowAddedToSpace(spaceID: spaceID, windowID: payload.window_id)
                    : .windowRemovedFromSpace(spaceID: spaceID, windowID: payload.window_id)
            }
        case .missionControlStateChanged:
            .missionControlChanged(active: (unsafe decodeUInt32Payload(data: data, dataLength: dataLength) ?? 1) != 0)
        case .activeSpaceChanged:
            .activeSpaceChanged
        case .frontmostApplicationChanged, .applicationUnresponsive, .applicationResponsive:
            unsafe decodePayload(
                data: data,
                dataLength: dataLength,
                initial: SLSProcessNotificationPayload(minor: 0, major: 0, length: 0, connection: 0, pid: 0),
                decoder: rasm_sls_process_notification_payload_decode,
            ).map { payload in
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
        default:
            nil
    }
}

@unsafe
private func decodeUInt32Payload(data: UnsafeRawPointer?, dataLength: Int) -> UInt32? {
    unsafe decodePayload(data: data, dataLength: dataLength, initial: UInt32(0), decoder: rasm_sls_uint32_notification_payload_decode)
}

@unsafe
private func decodePayload<Payload>(
    data: UnsafeRawPointer?,
    dataLength: Int,
    initial: Payload,
    decoder: (UnsafeRawPointer?, Int, UnsafeMutablePointer<Payload>) -> Bool,
) -> Payload? {
    guard let data = unsafe data else { return nil }
    var value = initial
    return unsafe decoder(data, dataLength, &value) ? value : nil
}
