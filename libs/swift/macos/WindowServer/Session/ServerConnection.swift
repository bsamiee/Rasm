public import Errors
internal import AppKit
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Foundation
internal import PrivateSPI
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
    public static var windowNumberField: CGEventField? { CGEventField(rawValue: 51) }

    public static var compoundSubtypeField: CGEventField? { CGEventField(rawValue: 83) }

    public static var appKitDefinedEventType: CGEventType? { CGEventType(rawValue: 10) }

    public static var dockControlEventType: CGEventType? { CGEventType(rawValue: 30) }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let missionControlShieldTitles: Set<String> = ["ExposeShieldWindow", "Mission Control"]

// --- [MODELS] --------------------------------------------------------------------------

public struct ProcessSerial: Hashable, Sendable {
    // --- [PROPERTIES]

    public let number: UInt64

    public var high: UInt32 { UInt32(number >> 32) }

    public var low: UInt32 { UInt32(truncatingIfNeeded: number) }

    public static let launchNotificationHighKey = "NSApplicationProcessSerialNumberHigh"

    public static let launchNotificationLowKey = "NSApplicationProcessSerialNumberLow"

    private var psn: ProcessSerialNumber { ProcessSerialNumber(highLongOfPSN: high, lowLongOfPSN: low) }

    // --- [INITIALIZATION]

    public init(number: UInt64) { self.number = number }

    public init(high: UInt32, low: UInt32) { number = UInt64(high) << 32 | UInt64(low) }

    public init?(process: pid_t) {
        var psn = ProcessSerialNumber()
        guard #_hasSymbol(unsafe SLPSFindProcessByPID), unsafe SLPSFindProcessByPID(process, &psn) else { return nil }
        self.init(psn)
    }

    private init(_ psn: ProcessSerialNumber) { self.init(high: psn.highLongOfPSN, low: psn.lowLongOfPSN) }

    public static func fromLaunchNotification(_ userInfo: [AnyHashable: Any]?) -> Self? {
        guard let high = userInfo?[launchNotificationHighKey] as? UInt32, let low = userInfo?[launchNotificationLowKey] as? UInt32 else { return nil }
        return Self(high: high, low: low)
    }

    // --- [QUERIES]

    public func owner(connectionID: Int32? = nil) throws(DomainError<WindowServerReason>) -> (process: pid_t, version: UInt32)? {
        let resolvedConnectionID = try SkyLightRegistry.connectionID(connectionID)
        var connection: Int32 = 0
        let status: CGError =
            if #_hasSymbol(unsafe SLSGetConnectionIDForPSN) { withUnsafePointer(to: psn) { psn in unsafe SLSGetConnectionIDForPSN(resolvedConnectionID, psn, &connection) } } else { .notImplemented }
        guard let matched = try Self.present(status, connection, subject: "connection of serial \(number)") else { return nil }
        let (answer, pid, version) = try SkyLightRegistry.version(of: matched)
        return try Self.present(answer, (pid, version), subject: "owner of connection \(matched)")
    }

    public func pendingEventAge(connectionID: Int32? = nil) throws(DomainError<WindowServerReason>) -> Duration? {
        let resolvedConnectionID = try SkyLightRegistry.connectionID(connectionID)
        var (seconds, flags): (Double, SLSApplicationResponsiveness) = (0, [])
        let status: CGError =
            if #_hasSymbol(unsafe SLSEventAppUnresponsiveStatus) { withUnsafePointer(to: psn) { psn in unsafe SLSEventAppUnresponsiveStatus(resolvedConnectionID, psn, &seconds, &flags) } } else {
                .notImplemented
            }
        try DomainError<WindowServerReason>.check(status, subject: "unresponsive status of serial \(number)")
        return flags.contains(.unresponsive) && seconds.isFinite ? .seconds(seconds) : nil
    }

    public static func front() throws(DomainError<WindowServerReason>) -> Self? {
        try querySerial(subject: "front process") { psn in if #_hasSymbol(unsafe SLPSGetFrontProcess) { unsafe SLPSGetFrontProcess(&psn) } else { .notImplemented } }
    }

    public static func keyFocus() throws(DomainError<WindowServerReason>) -> Self? {
        var flag: UInt8 = 0
        return try querySerial(subject: "key-focus process") { psn in if #_hasSymbol(unsafe SLPSGetKeyFocusProcess) { unsafe SLPSGetKeyFocusProcess(&psn, &flag) } else { .notImplemented } }
    }

    public static func frontProcess() throws(DomainError<WindowServerReason>) -> pid_t? { try front()?.owner()?.process }

    public static func keyFocusProcess() throws(DomainError<WindowServerReason>) -> pid_t? { try keyFocus()?.owner()?.process }

    public static func permittedFrontCount() throws(DomainError<WindowServerReason>) -> Int {
        let item: CFTypeRef? = if #_hasSymbol(_LSCopyMetaApplicationInformationItem) { _LSCopyMetaApplicationInformationItem(kLSDefaultSessionID, "LSPermittedFrontASNs" as CFString) } else { nil }
        return switch item {
        case nil: 0
        case let listed as [AnyObject]: listed.count
        case let other?: throw DomainError<WindowServerReason>(subject: "permitted front list (\(CFCopyTypeIDDescription(CFGetTypeID(other)) as String))", reason: .refused)
        }
    }

    // --- [MUTATIONS]

    public func addToPermittedFront() throws(DomainError<WindowServerReason>) {
        let status: CGError = if #_hasSymbol(unsafe SLPSAddToPermittedFrontPSNList) { withUnsafePointer(to: psn) { psn in unsafe SLPSAddToPermittedFrontPSNList(psn) } } else { .notImplemented }
        try DomainError<WindowServerReason>.check(status, subject: "permitted front add of serial \(number)")
    }

    public func removeFromPermittedFront() throws(DomainError<WindowServerReason>) {
        let status: CGError =
            if #_hasSymbol(unsafe SLPSRemoveFromPermittedFrontPSNList) { withUnsafePointer(to: psn) { psn in unsafe SLPSRemoveFromPermittedFrontPSNList(psn) } } else { .notImplemented }
        try DomainError<WindowServerReason>.check(status, subject: "permitted front remove of serial \(number)")
    }

    func setFront(windowID: CGWindowID, options: UInt32) throws(DomainError<WindowServerReason>) {
        let status: CGError =
            if #_hasSymbol(unsafe _SLPSSetFrontProcessWithOptions) { withUnsafePointer(to: psn) { psn in unsafe _SLPSSetFrontProcessWithOptions(psn, windowID, options) } } else { .notImplemented }
        try DomainError<WindowServerReason>.check(status, subject: "SLSSetFrontProcessWithOptions")
    }

    public func postEventRecord(_ event: CGEvent) -> CGError {
        if #_hasSymbol(unsafe SLEventRecordPointer) { unsafe SLEventRecordPointer(event).map { record in unsafe post(record) } ?? .illegalArgument } else { .notImplemented }
    }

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

    private func post(_ record: UnsafeRawPointer) -> CGError {
        if #_hasSymbol(unsafe SLPSPostEventRecordTo) { withUnsafePointer(to: psn) { psn in unsafe SLPSPostEventRecordTo(psn, record) } } else { .notImplemented }
    }

    private static func eventRecord(kind: UInt8, _ fields: [(offset: Int, bytes: [UInt8])]) -> [UInt8] {
        ([(0x04, [0xF8]), (0x08, [kind])] + fields).reduce(into: [UInt8](repeating: 0, count: 0x100)) { record, field in
            record.replaceSubrange(field.offset..<field.offset + field.bytes.count, with: field.bytes)
        }
    }

    public func postWindowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(DomainError<WindowServerReason>) {
        guard let windowNumberField = WindowServerEventConstants.windowNumberField, let compoundSubtypeField = WindowServerEventConstants.compoundSubtypeField,
            let eventType = active ? WindowServerEventConstants.appKitDefinedEventType : WindowServerEventConstants.dockControlEventType, let record = CGEvent(source: nil)
        else { throw DomainError<WindowServerReason>(subject: "window server event fields", reason: .absent) }
        record.type = eventType
        record.setIntegerValueField(compoundSubtypeField, value: active ? 1 : 0)
        record.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(receiver))
        record.setIntegerValueField(windowNumberField, value: Int64(windowID))
        try DomainError<WindowServerReason>.check(postEventRecord(record), subject: "window focus \(number)")
    }

    // --- [DECODING]

    private static func querySerial(subject: String, _ read: (inout ProcessSerialNumber) -> CGError) throws(DomainError<WindowServerReason>) -> Self? {
        var psn = ProcessSerialNumber()
        return try present(read(&psn), Self(psn), subject: subject)
    }

    private static func present<Value>(_ answer: CGError, _ value: Value, subject: String) throws(DomainError<WindowServerReason>) -> Value? {
        switch answer {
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
        @Sendable (Set<WindowServerNotification>, Int32, @escaping @Sendable () -> Void, @escaping @Sendable (WindowServerEvent) -> Void) throws(DomainError<WindowServerReason>) -> UInt
    package var unsubscribeNotifications: @Sendable (Set<WindowServerNotification>, Int32, UInt) -> Void
    package var focusFrontProcess: @Sendable (UInt64, CGWindowID?, UInt32) throws(DomainError<WindowServerReason>) -> Void
    package var processSerialNumber: @Sendable (pid_t) -> UInt64?
    package var processDisplayName: @Sendable (pid_t, Int32) -> String?
    package var isExposeShieldVisible: @Sendable (Int32) -> Bool
    package var authenticateEvent: @Sendable (CGEvent, pid_t, UInt32) -> Bool
    package var setWindowCaptureIgnored: @Sendable (Bool, CGWindowID, Int32) -> CGError

    package init(
        mainConnectionID: @escaping @Sendable () -> Int32 = { 1 }, openConnection: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Int32 = { 1 },
        releaseConnection: @escaping @Sendable (Int32) -> Void = { _ in },
        connectionVersion: @escaping @Sendable (Int32) throws(DomainError<WindowServerReason>) -> (pid: pid_t, version: UInt32) = { _ in (0, 0) },
        applyTransaction: @escaping @Sendable ([WindowTransactionOperation], Int32, Bool) throws(DomainError<WindowServerReason>) -> Void = { _, _, _ in },
        requestWindowNotifications: @escaping @Sendable ([CGWindowID], Int32) throws(DomainError<WindowServerReason>) -> Void = { _, _ in },
        subscribeNotifications:
            @escaping @Sendable (Set<WindowServerNotification>, Int32, @escaping @Sendable () -> Void, @escaping @Sendable (WindowServerEvent) -> Void) throws(DomainError<WindowServerReason>) -> UInt =
            { _, _, _, _ in 0 }, unsubscribeNotifications: @escaping @Sendable (Set<WindowServerNotification>, Int32, UInt) -> Void = { _, _, _ in },
        focusFrontProcess: @escaping @Sendable (UInt64, CGWindowID?, UInt32) throws(DomainError<WindowServerReason>) -> Void = { _, _, _ in },
        processSerialNumber: @escaping @Sendable (pid_t) -> UInt64? = { _ in nil },
        processDisplayName: @escaping @Sendable (pid_t, Int32) -> String? = { pid, _ in ServerConnection.processDisplayName(of: pid) },
        isExposeShieldVisible: @escaping @Sendable (Int32) -> Bool = { _ in false }, authenticateEvent: @escaping @Sendable (CGEvent, pid_t, UInt32) -> Bool = { _, _, _ in false },
        setWindowCaptureIgnored: @escaping @Sendable (Bool, CGWindowID, Int32) -> CGError = { _, _, _ in .success }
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

private struct OwnedConnection: ~Copyable {
    let id: Int32
    let release: @Sendable (Int32) -> Void

    deinit { release(id) }
}

enum SkyLightRegistry {
    struct Registration: Sendable {
        let missionControlChanged: @Sendable () -> Void
        let handler: @Sendable (WindowServerEvent) -> Void
    }

    struct State: Sendable {
        var nextToken: UInt = 1
        var registrations: [UInt: Registration] = [:]
    }

    static let state = Mutex(State())

    static func connectionID(_ given: Int32? = nil) throws(DomainError<WindowServerReason>) -> Int32 {
        if #_hasSymbol(SLSMainConnectionID) {
            switch given ?? SLSMainConnectionID() {
            case 0: throw DomainError<WindowServerReason>(subject: "SLSMainConnectionID", reason: .notOpen)
            case let resolved: resolved
            }
        } else {
            throw DomainError<WindowServerReason>(subject: "SLSMainConnectionID", reason: .absent)
        }
    }

    static func version(of connectionID: Int32) throws(DomainError<WindowServerReason>) -> (status: CGError, pid: pid_t, version: UInt32) {
        if #_hasSymbol(unsafe SLSConnectionGetPIDAndVersion) {
            var (pid, version): (pid_t, UInt32) = (0, 0)
            let status = unsafe SLSConnectionGetPIDAndVersion(connectionID, &pid, &version)
            return (status, pid, version)
        }
        throw DomainError<WindowServerReason>(subject: "SLSConnectionGetPIDAndVersion", reason: .absent)
    }

    static func region(_ bounds: CGRect) throws(DomainError<WindowServerReason>) -> CGSRegion {
        if #_hasSymbol(unsafe CGSNewRegionWithRect) {
            var region: CGSRegion?
            let status = withUnsafePointer(to: bounds) { rect in unsafe CGSNewRegionWithRect(rect, &region) }
            return switch (status, region) {
            case (.success, let created?): created
            default: throw DomainError<WindowServerReason>(status == .success ? .failure : status, subject: "CGSNewRegionWithRect")
            }
        }
        throw DomainError<WindowServerReason>(subject: "CGSNewRegionWithRect", reason: .absent)
    }

    @unsafe static func dispatch(rawEvent: UInt32, data: UnsafeRawPointer?, dataLength: Int, context: UnsafeMutableRawPointer?) {
        guard let context = unsafe context, let notification = WindowServerNotification(rawValue: rawEvent) else { return }
        let token = UInt(bitPattern: context)
        guard let registration = state.withLock({ current in current.registrations[token] }) else { return }
        if notification == .missionControlStateChanged {
            registration.missionControlChanged()
        } else if let event = unsafe decodeEvent(notification, data: data, dataLength: dataLength) {
            registration.handler(event)
        }
    }

    static func applySkyLightTransaction(_ operations: [WindowTransactionOperation], connectionID: Int32, synchronous: Bool) throws(DomainError<WindowServerReason>) {
        if #_hasSymbol(SLSTransactionCreate), #_hasSymbol(SLSTransactionCommit) {
            let transaction =
                switch SLSTransactionCreate(connectionID) {
                case let created?: created
                case nil: throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "SLSTransactionCreate")
                }
            for operation in operations { try stage(operation, in: transaction) }
            let commitStatus = SLSTransactionCommit(transaction, synchronous ? 1 : 0)
            guard commitStatus == .success else { throw DomainError<WindowServerReason>(commitStatus, subject: "SLSTransactionCommit") }
        } else {
            throw DomainError<WindowServerReason>(subject: "SLSTransactionCreate", reason: .absent)
        }
    }

    private static func stage(_ operation: WindowTransactionOperation, in transaction: SLSTransaction) throws(DomainError<WindowServerReason>) {
        switch operation {
        case .alpha(let windowID, let alpha):
            if #_hasSymbol(SLSTransactionSetWindowAlpha) {
                SLSTransactionSetWindowAlpha(transaction, windowID, alpha)
            } else {
                throw DomainError<WindowServerReason>(subject: "SLSTransactionSetWindowAlpha", reason: .absent)
            }
        case .transform(let windowID, let transform, let flags):
            if #_hasSymbol(unsafe SLSTransactionSetWindowTransform) {
                withUnsafePointer(to: transform) { matrix in unsafe SLSTransactionSetWindowTransform(transaction, windowID, 0, flags, matrix) }
            } else {
                throw DomainError<WindowServerReason>(subject: "SLSTransactionSetWindowTransform", reason: .absent)
            }
        case .order(let windowID, let otherWindowID, let placement):
            if #_hasSymbol(SLSTransactionOrderWindow) {
                SLSTransactionOrderWindow(transaction, windowID, placement.rawValue, otherWindowID)
            } else {
                throw DomainError<WindowServerReason>(subject: "SLSTransactionOrderWindow", reason: .absent)
            }
        case .shape(let windowID, let bounds):
            if #_hasSymbol(SLSTransactionSetWindowShape) {
                SLSTransactionSetWindowShape(transaction, windowID, try region(bounds))
            } else {
                throw DomainError<WindowServerReason>(subject: "SLSTransactionSetWindowShape", reason: .absent)
            }
        case .cornerRadius(let windowID, let radius):
            if #_hasSymbol(SLSTransactionSetWindowCornerRadius) {
                SLSTransactionSetWindowCornerRadius(transaction, windowID, radius)
            } else {
                throw DomainError<WindowServerReason>(subject: "SLSTransactionSetWindowCornerRadius", reason: .absent)
            }
        case .level(let windowID, let level):
            if #_hasSymbol(SLSTransactionSetWindowLevel) {
                SLSTransactionSetWindowLevel(transaction, windowID, level)
            } else {
                throw DomainError<WindowServerReason>(subject: "SLSTransactionSetWindowLevel", reason: .absent)
            }
        }
    }

    static func subscribeSkyLightNotifications(
        _ notifications: Set<WindowServerNotification>, connectionID: Int32, missionControlChanged: @escaping @Sendable () -> Void, handler: @escaping @Sendable (WindowServerEvent) -> Void
    ) throws(DomainError<WindowServerReason>) -> UInt {
        if #_hasSymbol(unsafe SLSRegisterConnectionNotifyProc), #_hasSymbol(unsafe SLSRemoveConnectionNotifyProc) {
            let token = state.withLock { current in
                let assigned = current.nextToken
                current.nextToken &+= 1
                current.registrations[assigned] = Registration(missionControlChanged: missionControlChanged, handler: handler)
                return assigned
            }
            let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
            let ordered = Array(notifications)
            for (index, notification) in ordered.enumerated() {
                let rawNotification = notification.rawValue
                let status = unsafe SLSRegisterConnectionNotifyProc(connectionID, skyLightNotificationTrampoline, rawNotification, context)
                guard status == .success else {
                    for prior in ordered.prefix(index) { _ = unsafe SLSRemoveConnectionNotifyProc(connectionID, skyLightNotificationTrampoline, prior.rawValue, context) }
                    _ = state.withLock { current in current.registrations.removeValue(forKey: token) }
                    throw DomainError<WindowServerReason>(status, subject: "SLSRegisterConnectionNotifyProc(\(rawNotification))")
                }
            }
            return token
        }
        throw DomainError<WindowServerReason>(subject: "SLSRegisterConnectionNotifyProc", reason: .absent)
    }

    static func unsubscribeSkyLightNotifications(_ notifications: Set<WindowServerNotification>, connectionID: Int32, token: UInt) {
        let removed = state.withLock { current in current.registrations.removeValue(forKey: token) }
        guard removed != nil else { return }
        let context = unsafe UnsafeMutableRawPointer(bitPattern: token)
        for notification in notifications { _ = unsafe SLSRemoveConnectionNotifyProc(connectionID, skyLightNotificationTrampoline, notification.rawValue, context) }
    }

    static func isSkyLightExposeShieldVisible(connectionID: Int32) -> Bool {
        let dockPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").map(\.processIdentifier))
        let windowManagerPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager").map(\.processIdentifier))
        return (!dockPIDs.isEmpty || !windowManagerPIDs.isEmpty)
            && WindowCatalog.queryWindows(connectionID: connectionID, windowIDs: [], options: [], fields: [.title]).contains { record in
                (windowManagerPIDs.contains(record.ownerPID) && record.level == CGWindowLevelForKey(.utilityWindow) && !record.tags.contains(.hidden) && coversDisplay(record.bounds))
                    || (dockPIDs.contains(record.ownerPID) && record.level == CGWindowLevelForKey(.dockWindow) && record.alpha > 0 && record.title.map(missionControlShieldTitles.contains) == true)
            }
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
        var subscribedWindowIDs: Set<CGWindowID> = []
        var lastSubmission: Result<Set<CGWindowID>, DomainError<WindowServerReason>> = .success([])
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

    private final class EventConnectionStartup: Sendable {
        let connection = Mutex<OwnedConnection?>(nil)
        let completion = BlockingSlot<Result<Void, DomainError<WindowServerReason>>>()
    }

    @TaskLocal private static var activeTransactionScope: TransactionScopeBox?

    private let transport: ServerTransport?
    private let runLoop: CFRunLoop
    private let eventThread: DedicatedRunLoopThread?
    private let state = Mutex(NotificationScheduleState())
    private let queryConnection: Mutex<OwnedConnection>
    private let eventConnection: Mutex<OwnedConnection>

    public let sharedConnectionID: Int32

    public var transactionConnectionID: Int32 { sharedConnectionID }

    public var queryConnectionID: Int32 { queryConnection.withLock { connection in connection.id } }

    public var eventConnectionID: Int32 { eventConnection.withLock { connection in connection.id } }

    public var observedWindowIDs: Set<CGWindowID> { state.withLock(\.subscribedWindowIDs) }

    // --- [INITIALIZATION]

    public init() throws(DomainError<WindowServerReason>) {
        let connectionID = try SkyLightRegistry.connectionID()
        guard let thread = DedicatedRunLoopThread(name: "rasm.windowserver.notifications") else { throw DomainError<WindowServerReason>(subject: "WindowServer event run loop", reason: .refused) }
        self.transport = nil
        self.runLoop = thread.runLoop
        self.eventThread = thread
        self.sharedConnectionID = connectionID
        let openedQuery = try openLiveConnection()
        let startup = EventConnectionStartup()
        thread.perform {
            let result = Result { () throws(DomainError<WindowServerReason>) in
                try startup.connection.withLock { current throws(DomainError<WindowServerReason>) in current = try openLiveConnection() }
            }
            startup.completion.deliver(result)
        }
        try startup.completion.wait().get()
        guard let openedEvent = startup.connection.withLock({ current in current.take() }) else { throw DomainError<WindowServerReason>(subject: "WindowServer event connection", reason: .notOpen) }
        self.queryConnection = Mutex(consume openedQuery)
        self.eventConnection = Mutex(consume openedEvent)
    }

    package init(transport: ServerTransport, runLoop: CFRunLoop = CFRunLoopGetMain()) throws(DomainError<WindowServerReason>) {
        self.transport = transport
        self.runLoop = runLoop
        self.eventThread = nil
        self.sharedConnectionID = transport.mainConnectionID()
        let openedQueryID = try transport.openConnection()
        let ownedQuery = OwnedConnection(id: openedQueryID, release: transport.releaseConnection)
        let openedEventID = try transport.openConnection()
        let ownedEvent = OwnedConnection(id: openedEventID, release: transport.releaseConnection)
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
            let removed = BlockingSlot<Void>()
            thread.perform {
                remove()
                removed.deliver(())
            }
            removed.wait()
        } else {
            remove()
        }
    }

    // --- [CONNECTIONS]

    public func withQueryConnection<Value, Failure: Error>(_ body: (Int32) throws(Failure) -> Value) throws(Failure) -> Value {
        try queryConnection.withLock { connection throws(Failure) in try body(connection.id) }
    }

    // --- [TRANSACTIONS]

    public func withTransactionScope<Value>(synchronous: Bool = false, _ body: () throws(DomainError<WindowServerReason>) -> Value) throws(DomainError<WindowServerReason>) -> Value {
        let ownerID = ObjectIdentifier(self)
        if let active = Self.activeTransactionScope, active.ownerID == ownerID {
            if synchronous { active.batch.withLock { current in current.synchronous = true } }
            return try body()
        }
        let scope = TransactionScopeBox(ownerID: ownerID, synchronous: synchronous)
        let outcome: Result<Value, DomainError<WindowServerReason>> = Self.$activeTransactionScope.withValue(scope) { Result { () throws(DomainError<WindowServerReason>) in try body() } }
        let result = try outcome.get()
        let committed = scope.batch.withLock { current in current }
        if !committed.operations.isEmpty { try applyTransaction(committed.operations, synchronous: committed.synchronous) }
        return result
    }

    public func performTransaction(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(DomainError<WindowServerReason>) {
        guard !operations.isEmpty else { return }
        if let scope = Self.activeTransactionScope, scope.ownerID == ObjectIdentifier(self) {
            scope.batch.withLock { current in
                current.operations.append(contentsOf: operations)
                if synchronous { current.synchronous = true }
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

    public func setWindowAlpha(_ windowID: CGWindowID, alpha: Float) throws(DomainError<WindowServerReason>) { try performTransaction([.alpha(windowID, alpha)]) }

    public func setWindowTransform(_ windowID: CGWindowID, transform: CGAffineTransform, flags: Int32 = 0) throws(DomainError<WindowServerReason>) {
        try performTransaction([.transform(windowID, transform, flags: flags)])
    }

    public func orderWindow(_ windowID: CGWindowID, placement: WindowOrderPlacement, relativeTo otherWindowID: CGWindowID = kCGNullWindowID) throws(DomainError<WindowServerReason>) {
        try performTransaction([.order(windowID, relativeTo: otherWindowID, placement: placement)])
    }

    public func setWindowShape(_ windowID: CGWindowID, bounds: CGRect) throws(DomainError<WindowServerReason>) { try performTransaction([.shape(windowID, bounds)]) }

    public func setWindowCornerRadius(_ windowID: CGWindowID, radius: Double) throws(DomainError<WindowServerReason>) { try performTransaction([.cornerRadius(windowID, radius)]) }

    public func setWindowLevel(_ windowID: CGWindowID, level: Int32) throws(DomainError<WindowServerReason>) { try performTransaction([.level(windowID, level)]) }

    public func setWindowCaptureIgnored(_ ignored: Bool, for windowID: CGWindowID) throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(
            transport?.setWindowCaptureIgnored(ignored, windowID, sharedConnectionID) ?? Self.ignoreCapture(ignored, of: windowID, on: sharedConnectionID),
            subject: "SLSSetWindowCaptureIgnore(\(windowID))")
    }

    package static func ignoreCapture(_ ignored: Bool, of window: CGWindowID, on connection: Int32) -> CGError {
        if #_hasSymbol(SLSSetWindowProperty) {
            SLSSetWindowProperty(connection, window, "IgnoreForScreencaptureWindowSelection" as CFString, ignored ? kCFBooleanTrue : kCFBooleanFalse)
        } else {
            .notImplemented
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

    public func scheduleWindowNotifications(for windowIDs: [CGWindowID]) { addObservedWindows(windowIDs) }

    public func flushScheduledWindowNotifications() throws(DomainError<WindowServerReason>) {
        try onEventLoop { [self] () throws(DomainError<WindowServerReason>) in try submitScheduledWindowNotifications().get() }
    }

    @discardableResult private func submitScheduledWindowNotifications() -> Result<Void, DomainError<WindowServerReason>> {
        let (result, subscribers) = eventConnection.withLock { connection -> (Result<Void, DomainError<WindowServerReason>>, [AsyncThrowingStream<WindowServerEvent, any Error>.Continuation]) in
            let snapshot = state.withLock { current -> Set<CGWindowID>? in
                current.scheduledFlush = false
                guard current.lastSubmission[case: \.success] != current.subscribedWindowIDs else { return nil }
                return current.subscribedWindowIDs
            }
            guard let snapshot else { return (.success(()), []) }
            do throws(DomainError<WindowServerReason>) {
                let sortedIDs = snapshot.sorted()
                if let transport {
                    try transport.requestWindowNotifications(sortedIDs, connection.id)
                } else if #_hasSymbol(unsafe SLSRequestNotificationsForWindows) {
                    let status = SLSRequestNotificationsForWindows(connection.id, sortedIDs.span)
                    guard status == .success else { throw DomainError<WindowServerReason>(status, subject: "SLSRequestNotificationsForWindows") }
                } else {
                    throw DomainError<WindowServerReason>(subject: "SLSRequestNotificationsForWindows", reason: .absent)
                }
                state.withLock { current in current.lastSubmission = .success(snapshot) }
                return (.success(()), [])
            } catch {
                let subscribers = state.withLock { current in
                    current.lastSubmission = .failure(error)
                    return current.subscribers.values.map(\.continuation)
                }
                return (.failure(error), subscribers)
            }
        }
        if case .failure(let error) = result { for subscriber in subscribers { subscriber.finish(throwing: error) } }
        return result
    }

    public func notifications(for kinds: Set<WindowServerNotification>) throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<WindowServerEvent, any Error> {
        try onEventLoop { [self] () throws(DomainError<WindowServerReason>) in try subscribeNotifications(for: kinds) }
    }

    private func subscribeNotifications(for kinds: Set<WindowServerNotification>) throws(DomainError<WindowServerReason>) -> AsyncThrowingStream<WindowServerEvent, any Error> {
        try flushScheduledWindowNotifications()
        let (stream, continuation) = AsyncThrowingStream<WindowServerEvent, any Error>.makeStream()
        let id = UUID()
        try eventConnection.withLock { connection throws(DomainError<WindowServerReason>) in
            if let failure = state.withLock({ current in current.lastSubmission[case: \.failure] }) { throw failure }
            let onMissionControl: @Sendable () -> Void = { [weak self] in
                self?.deliverNotification(to: continuation) { [weak self] in .missionControlChanged(active: self?.probeMissionControlShield() ?? false) }
            }
            let onEvent: @Sendable (WindowServerEvent) -> Void = { [weak self] event in self?.deliverNotification(to: continuation) { event } }
            let token =
                if let transport { try transport.subscribeNotifications(kinds, connection.id, onMissionControl, onEvent) } else {
                    try SkyLightRegistry.subscribeSkyLightNotifications(kinds, connectionID: connection.id, missionControlChanged: onMissionControl, handler: onEvent)
                }
            continuation.onTermination = { @Sendable [weak self] _ in self?.unsubscribeNotifications(for: kinds, token: token, id: id) }
            state.withLock { current in current.subscribers[id] = Subscription(kinds: kinds, token: token, continuation: continuation) }
        }
        return stream
    }

    private func deliverNotification(to continuation: AsyncThrowingStream<WindowServerEvent, any Error>.Continuation, _ event: @escaping @Sendable () -> WindowServerEvent) {
        let receive: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let decoded = event()
            recordNotificationState(decoded)
            continuation.yield(decoded)
        }
        if let thread = eventThread { thread.perform(receive) } else { receive() }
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
        if let thread = eventThread { thread.perform(remove) } else { remove() }
    }

    // --- [STATE_PROJECTION]

    public var isMissionControlActive: Bool { state.withLock(\.activeMissionControl) ?? probeMissionControlShield() }

    public static func processDisplayName(of pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.localizedName ?? ProcessInstance.name(of: pid) }

    public func processDisplayName(of pid: pid_t) -> String? { withQueryConnection { queryID in transport?.processDisplayName(pid, queryID) ?? Self.processDisplayName(of: pid) } }

    public func connectionVersion() throws(DomainError<WindowServerReason>) -> (pid: pid_t, version: UInt32) {
        if let transport { return try transport.connectionVersion(sharedConnectionID) }
        let (code, pid, version) = try SkyLightRegistry.version(of: sharedConnectionID)
        guard code == .success else { throw DomainError<WindowServerReason>(code, subject: "SLSConnectionGetPIDAndVersion") }
        return (pid, version)
    }

    public func authenticateEvent(_ event: CGEvent, pid: pid_t, version: UInt32) -> Bool { transport?.authenticateEvent(event, pid, version) ?? rasm_sls_event_authenticate(event, pid, version) }

    public static func setEventWindowLocation(_ event: CGEvent, _ location: CGPoint) { if #_hasSymbol(SLEventSetWindowLocation) { SLEventSetWindowLocation(event, location) } }

    public func focusProcess(pid: pid_t, windowID: CGWindowID? = nil, options: UInt32 = 0x2) throws(DomainError<WindowServerReason>) {
        if let transport {
            guard let psn = transport.processSerialNumber(pid) else { throw DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .noSuchProcess) }
            try transport.focusFrontProcess(psn, windowID, options)
            return
        }
        guard let serial = ProcessSerial(process: pid) else { throw DomainError<WindowServerReason>(subject: "pid \(pid)", reason: .noSuchProcess) }
        try serial.setFront(windowID: windowID ?? kCGNullWindowID, options: options)
    }

    public func recordNotificationState(_ event: WindowServerEvent) {
        let needsShieldProbe = state.withLock { current -> Bool in
            switch (event, current.activeMissionControl) {
            case (.missionControlChanged(let active), _):
                current.activeMissionControl = active
                return false
            case (.frontmostApplicationChanged, true?), (.windowCreated, _), (.windowDestroyed, _), (.windowShown, _), (.windowHidden, _), (.activeSpaceChanged, _): return true
            default: return false
            }
        }
        guard needsShieldProbe else { return }
        let shieldVisible = probeMissionControlShield()
        state.withLock { current in current.activeMissionControl = shieldVisible }
    }

    // --- [SUBSCRIPTION_SCHEDULING]

    private func onEventLoop<Value: Sendable>(_ work: @escaping @Sendable () throws(DomainError<WindowServerReason>) -> Value) throws(DomainError<WindowServerReason>) -> Value {
        guard let thread = eventThread, CFRunLoopGetCurrent() !== thread.runLoop else { return try work() }
        let outcome = BlockingSlot<Result<Value, DomainError<WindowServerReason>>>()
        thread.perform { outcome.deliver(Result { () throws(DomainError<WindowServerReason>) in try work() }) }
        return try outcome.wait().get()
    }

    private func scheduleNotificationUpdate(_ change: (Set<CGWindowID>) -> Set<CGWindowID>) {
        let shouldSchedule = state.withLock { current -> Bool in
            let next = change(current.subscribedWindowIDs)
            let needsFlush = next != current.subscribedWindowIDs || current.lastSubmission[case: \.success] != next
            current.subscribedWindowIDs = next
            guard needsFlush else { return false }
            guard !current.scheduledFlush else { return false }
            current.scheduledFlush = true
            return true
        }
        guard shouldSchedule else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in _ = self?.submitScheduledWindowNotifications() }
        CFRunLoopWakeUp(runLoop)
    }

    private func probeMissionControlShield() -> Bool {
        withQueryConnection { queryID in transport?.isExposeShieldVisible(queryID) ?? SkyLightRegistry.isSkyLightExposeShieldVisible(connectionID: queryID) }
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

private func openLiveConnection() throws(DomainError<WindowServerReason>) -> OwnedConnection {
    if #_hasSymbol(unsafe SLSNewConnection), #_hasSymbol(SLSReleaseConnection) {
        var created: Int32 = 0
        let status = unsafe SLSNewConnection(0, &created)
        return switch (status, created) {
        case (.success, 0): throw DomainError<WindowServerReason>(subject: "SLSNewConnection", reason: .notOpen)
        case (.success, _): OwnedConnection(id: created) { connectionID in SLSReleaseConnection(connectionID) }
        default: throw DomainError<WindowServerReason>(status, subject: "SLSNewConnection")
        }
    }
    throw DomainError<WindowServerReason>(subject: "SLSNewConnection", reason: .absent)
}

private let skyLightNotificationTrampoline: @Sendable @convention(c) (UInt32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void = { rawEvent, data, dataLength, context, _ in
    unsafe SkyLightRegistry.dispatch(rawEvent: rawEvent, data: data, dataLength: dataLength, context: context)
}

@unsafe private func decodeEvent(_ notification: WindowServerNotification, data: UnsafeRawPointer?, dataLength: Int) -> WindowServerEvent? {
    if let pointer = unsafe data, dataLength > 0 { return decodeEvent(notification, payload: unsafe RawSpan(_unsafeStart: pointer, byteCount: dataLength)) }
    return decodeEvent(notification, payload: nil)
}

private func decodeEvent(_ notification: WindowServerNotification, payload payloadSpan: RawSpan?) -> WindowServerEvent? {
    switch notification {
    case .windowDestroyed: decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowDestroyed)
    case .windowMoved: decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowMoved)
    case .windowResized: decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowResized)
    case .windowReordered: decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowReordered)
    case .windowCreated: decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowCreated)
    case .windowShown: decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowShown)
    case .windowHidden: decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowHidden)
    case .windowTitleChanged: decodeUInt32Payload(payloadSpan).map(WindowServerEvent.windowTitleChanged)
    case .windowAddedToSpace, .windowRemovedFromSpace:
        decodeSpacePayload(payloadSpan).map { payload in
            notification == .windowAddedToSpace
                ? .windowAddedToSpace(spaceID: payload.spaceID, windowID: payload.windowID) : .windowRemovedFromSpace(spaceID: payload.spaceID, windowID: payload.windowID)
        }
    case .missionControlStateChanged: nil
    case .activeSpaceChanged: .activeSpaceChanged
    case .frontmostApplicationChanged, .applicationUnresponsive, .applicationResponsive:
        decodeProcessPayload(payloadSpan).map { payload in
            switch notification {
            case .frontmostApplicationChanged: .frontmostApplicationChanged(pid: payload.pid, connection: payload.connection)
            case .applicationUnresponsive: .applicationUnresponsive(pid: payload.pid, connection: payload.connection)
            default: .applicationResponsive(pid: payload.pid, connection: payload.connection)
            }
        }
    case .secureInputEnabled: .secureInputChanged(enabled: true)
    case .secureInputDisabled: .secureInputChanged(enabled: false)
    }
}

private func load<Value: BitwiseCopyable>(_ payload: RawSpan?, at offset: Int, as _: Value.Type) -> Value? {
    switch payload {
    case .some(let bytes) where bytes.byteCount >= offset + MemoryLayout<Value>.size: unsafe bytes.unsafeLoadUnaligned(fromByteOffset: offset, as: Value.self)
    default: nil
    }
}

private func decodeUInt32Payload(_ payload: RawSpan?) -> UInt32? { load(payload, at: 0, as: UInt32.self) }

private func decodeSpacePayload(_ payload: RawSpan?) -> (spaceID: UInt64, windowID: CGWindowID)? {
    switch (load(payload, at: 0, as: UInt64.self), load(payload, at: 8, as: CGWindowID.self)) {
    case let (spaceID?, windowID?): (spaceID, windowID)
    default: nil
    }
}

private func decodeProcessPayload(_ payload: RawSpan?) -> (pid: pid_t, connection: Int32)? {
    switch (load(payload, at: 12, as: pid_t.self), load(payload, at: 8, as: Int32.self)) {
    case let (pid?, connection?): (pid, connection)
    default: nil
    }
}
