internal import AppKit
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Desktop
internal import Encoding
public import Foundation
internal import Host
internal import MacOSSPI
internal import MemberwiseInit
internal import Processes
internal import Synchronization
public import Tagged

// --- [VALUES] --------------------------------------------------------------------------

extension CGEventField {
    package static let windowNumber = Self(rawValue: 51)
    package static let compoundSubtype = Self(rawValue: 83)
}

extension CGEventType { package static let appKitDefined = Self(rawValue: UInt32(NSEvent.EventType.appKitDefined.rawValue)) }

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

public enum WindowServerNotification: UInt32, CaseIterable, Sendable {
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

    public static let windows: Set<Self> = [
        .windowDestroyed, .windowMoved, .windowResized, .windowReordered, .windowCreated, .windowShown, .windowHidden, .windowTitleChanged, .windowAddedToSpace, .windowRemovedFromSpace
    ]
}

public enum WindowServerEvent: Hashable, Sendable {
    public enum Change: Hashable, Sendable {
        case created
        case destroyed
        case moved
        case resized
        case reordered
        case shown
        case hidden
        case titleChanged
        case addedToSpace(SpaceRecord.ID)
        case removedFromSpace(SpaceRecord.ID)
    }

    case window(CGWindowID, Change)
    case application(pid_t, isResponsive: Bool)
    case frontmostApplicationChanged(pid: pid_t)
    case activeSpaceChanged
    case missionControlChanged(active: Bool)
    case secureInputChanged(enabled: Bool)
}

extension WindowServerEvent {
    fileprivate static func decoded(_ notification: WindowServerNotification, _ payload: RawSpan) -> Self? {
        let number = payload.loadUnaligned(fromByteOffset: 0, as: CGWindowID.self)
        let space = payload.loadUnaligned(fromByteOffset: 0, as: UInt64.self).map(SpaceRecord.ID.init(rawValue:))
        let member = payload.loadUnaligned(fromByteOffset: 8, as: CGWindowID.self)
        let pid = payload.loadUnaligned(fromByteOffset: 12, as: pid_t.self)
        let window = { (change: Change) -> Self? in number.map { number in .window(number, change) } }
        return switch notification {
        case .windowDestroyed: window(.destroyed)
        case .windowMoved: window(.moved)
        case .windowResized: window(.resized)
        case .windowReordered: window(.reordered)
        case .windowCreated: window(.created)
        case .windowShown: window(.shown)
        case .windowHidden: window(.hidden)
        case .windowTitleChanged: window(.titleChanged)
        case .windowAddedToSpace: space.flatMap { space in member.map { number in .window(number, .addedToSpace(space)) } }
        case .windowRemovedFromSpace: space.flatMap { space in member.map { number in .window(number, .removedFromSpace(space)) } }
        case .missionControlStateChanged: nil
        case .activeSpaceChanged: .activeSpaceChanged
        case .frontmostApplicationChanged: pid.map(Self.frontmostApplicationChanged)
        case .applicationUnresponsive: pid.map { pid in .application(pid, isResponsive: false) }
        case .applicationResponsive: pid.map { pid in .application(pid, isResponsive: true) }
        case .secureInputEnabled: .secureInputChanged(enabled: true)
        case .secureInputDisabled: .secureInputChanged(enabled: false)
        }
    }
}

public enum SpaceLayout: Equatable, Sendable {
    case separate
    case shared(primary: UUID?)
}

@MemberwiseInit(.package) package struct ProcessSerial: Hashable, Sendable {
    @MemberwiseInit(.package) package struct FrontOptions: OptionSet, Hashable, Sendable {
        package static let allWindows = Self(rawValue: 1 << 8)
        package static let causedByUser = Self(rawValue: 1 << 9)
        package static let noWindows = Self(rawValue: 1 << 10)
        package static let dontUnhide = Self(rawValue: 1 << 11)

        package let rawValue: UInt32
    }

    package let number: UInt64

    private init(_ psn: ProcessSerialNumber) { number = UInt64(psn.highLongOfPSN) << 32 | UInt64(psn.lowLongOfPSN) }

    private var psn: ProcessSerialNumber { ProcessSerialNumber(highLongOfPSN: UInt32(number >> 32), lowLongOfPSN: UInt32(truncatingIfNeeded: number)) }

    package static func of(_ process: pid_t) -> Self? {
        var psn = ProcessSerialNumber()
        return unsafe SLPSFindProcessByPID?(process, &psn) == true ? Self(psn) : nil
    }

    package static func fromLaunchNotification(_ userInfo: [AnyHashable: Any]?) -> Self? {
        switch (userInfo?["NSApplicationProcessSerialNumberHigh"] as? UInt32, userInfo?["NSApplicationProcessSerialNumberLow"] as? UInt32) {
        case (let high?, let low?): Self(ProcessSerialNumber(highLongOfPSN: high, lowLongOfPSN: low))
        case (nil, _), (_, nil): nil
        }
    }

    private func call(_ body: (UnsafePointer<ProcessSerialNumber>) -> CGError?) -> CGError { withUnsafePointer(to: psn) { psn in unsafe body(psn) } ?? .notImplemented }

    // --- [QUERIES]

    package static func front() throws(WindowServerError) -> Self? { try read { psn in unsafe SLPSGetFrontProcess?(&psn) } }

    package static func keyFocus() throws(WindowServerError) -> Self? {
        var flag: UInt8 = 0
        return try read { psn in unsafe SLPSGetKeyFocusProcess?(&psn, &flag) }
    }

    package static func frontProcess() throws(WindowServerError) -> pid_t? { try front()?.owner()?.process }

    package static func keyFocusProcess() throws(WindowServerError) -> pid_t? { try keyFocus()?.owner()?.process }

    package static func permittedFront() throws(WindowServerError) -> [Self] {
        switch unsafe (_LSCopyMetaApplicationInformationItem, _LSASNExtractHighAndLowParts) {
        case (let copy?, let extract?):
            switch unsafe copy(kLSDefaultSessionID, "LSPermittedFrontASNs" as CFString)?.takeRetainedValue() {
            case nil: return []
            case let listed as [AnyObject]:
                return try listed.map { entry throws(WindowServerError) in
                    var psn = ProcessSerialNumber()
                    let isExtracted = unsafe extract(entry, &psn.highLongOfPSN, &psn.lowLongOfPSN).boolValue
                    return switch isExtracted {
                    case true: Self(psn)
                    case false: throw .refused
                    }
                }
            case _?: throw .refused
            }
        case (nil, _), (_, nil): throw .absent
        }
    }

    private static func read(_ query: (inout ProcessSerialNumber) -> CGError?) throws(WindowServerError) -> Self? {
        var psn = ProcessSerialNumber()
        return try present(query(&psn) ?? .notImplemented, Self(psn))
    }

    package func owner(connectionID: Int32? = nil) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        let resolved = try SkyLightRegistry.connectionID(connectionID)
        var connection: Int32 = 0
        let status = unsafe call { psn in unsafe SLSGetConnectionIDForPSN?(resolved, psn, &connection) }
        return try Self.present(status, connection).flatMap(SkyLightRegistry.connectionIdentity(of:))
    }

    package func pendingEventAge(connectionID: Int32? = nil) throws(WindowServerError) -> Duration? {
        let resolved = try SkyLightRegistry.connectionID(connectionID)
        var (seconds, flags): (Double, SLSApplicationResponsiveness) = (0, [])
        try WindowServerError.check(unsafe call { psn in unsafe SLSEventAppUnresponsiveStatus?(resolved, psn, &seconds, &flags) })
        return flags.contains(.unresponsive) && seconds.isFinite ? .seconds(seconds) : nil
    }

    private static func present<Value>(_ status: CGError, _ value: Value) throws(WindowServerError) -> Value? {
        switch status {
        case .success: value
        case .invalidContext: nil
        case let failed: throw WindowServerError(failed)
        }
    }

    // --- [MUTATIONS]

    package func addToPermittedFront() throws(WindowServerError) { try WindowServerError.check(unsafe call { psn in unsafe SLPSAddToPermittedFrontPSNList?(psn) }) }

    package func removeFromPermittedFront() throws(WindowServerError) { try WindowServerError.check(unsafe call { psn in unsafe SLPSRemoveFromPermittedFrontPSNList?(psn) }) }

    package func setFront(windowID: CGWindowID = kCGNullWindowID, options: FrontOptions = [.allWindows, .causedByUser]) throws(WindowServerError) {
        try WindowServerError.check(unsafe call { psn in unsafe _SLPSSetFrontProcessWithOptions?(psn, windowID, options.rawValue) })
    }

    // --- [EVENTS]

    func postKeyFocus(_ windowID: CGWindowID, gained isGained: Bool) throws(WindowServerError) {
        let fields: [(offset: Int, bytes: [UInt8])] = [(0x8A, [isGained ? 0x01 : 0x02]), (0x3C, unsafe withUnsafeBytes(of: windowID, Array.init))]
        try WindowServerError.check(unsafe post(Self.eventRecord(kind: 0x0D, fields)))
    }

    package func focusKeyWindow(_ windowID: CGWindowID, options: FrontOptions = .causedByUser, clicking: Bool = true) throws(WindowServerError) {
        let fields: [(offset: Int, bytes: [UInt8])] = [
            (0x20, unsafe withUnsafeBytes(of: CGPoint(x: 300_000, y: 300_000), Array.init)), (0x3A, [0x10]), (0x3C, unsafe withUnsafeBytes(of: windowID, Array.init))
        ]
        try setFront(windowID: windowID, options: options)
        _ = try (clicking ? [0x01, 0x02] : []).map { kind throws(WindowServerError) in try WindowServerError.check(unsafe post(Self.eventRecord(kind: kind, fields))) }
    }

    static func windowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(WindowServerError) -> CGEvent {
        switch (CGEventField.windowNumber, CGEventField.compoundSubtype, CGEventType.appKitDefined, CGEvent(source: nil)) {
        case (let window?, let subtype?, let type?, let event?):
            let kind = active ? NSEvent.EventSubtype.applicationActivated : .applicationDeactivated
            let values: [(field: CGEventField, value: Int64)] = [(subtype, Int64(kind.rawValue)), (.eventSourceUnixProcessID, Int64(receiver)), (window, Int64(windowID))]
            event.type = type
            values.forEach { entry in event.setIntegerValueField(entry.field, value: entry.value) }
            return event
        case (nil, _, _, _), (_, nil, _, _), (_, _, nil, _), (_, _, _, nil): throw .absent
        }
    }

    package func postWindowActivation(windowID: CGWindowID, receiver: pid_t, active: Bool) throws(WindowServerError) {
        try WindowServerError.check(postEventRecord(Self.windowActivation(windowID: windowID, receiver: receiver, active: active)))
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

    private static func eventRecord(kind: UInt8, _ fields: [(offset: Int, bytes: [UInt8])]) -> [UInt8] {
        ([(0x04, [0xF8]), (0x08, [kind])] + fields).reduce(into: [UInt8](repeating: 0, count: 0x100)) { record, field in
            record.replaceSubrange(field.offset..<field.offset + field.bytes.count, with: field.bytes)
        }
    }
}

package struct ServerTransport: Sendable {
    package var mainConnectionID: @Sendable () throws(WindowServerError) -> Int32 = { 1 }
    package var openConnection: @Sendable () throws(WindowServerError) -> Int32 = { 1 }
    package var releaseConnection: @Sendable (Int32) -> Void = { _ in }
    package var connectionIdentity: @Sendable (Int32) throws(WindowServerError) -> (process: pid_t, version: UInt32)? = { _ in nil }
    package var applyTransaction: @Sendable ([WindowTransactionOperation], Int32, Bool) throws(WindowServerError) -> Void = { _, _, _ in }
    package var requestWindowNotifications: @Sendable ([CGWindowID], Int32) throws(WindowServerError) -> Void = { _, _ in }
    package var subscribeNotifications:
        @Sendable (Set<WindowServerNotification>, Int32, @escaping @Sendable () -> Void, @escaping @Sendable (WindowServerEvent) -> Void) throws(WindowServerError) -> @Sendable () -> Void = {
            _, _, _, _ in {}
        }
    package var processDisplayName: @Sendable (pid_t, Int32) -> String? = { _, _ in nil }
    package var isExposeShieldVisible: @Sendable (Int32) -> Bool = { _ in false }
    package var stageManagerWindows: @Sendable (Int32) -> [CGRect] = { _ in [] }
    package var authenticateEvent: @Sendable (CGEvent, pid_t, UInt32) -> Bool = { _, _, _ in false }
    package var postEvent: @Sendable (CGEvent, pid_t) -> Void = { _, _ in }
    package var hardwareButtonHeld: @Sendable (CGMouseButton) -> Bool = { _ in false }
    package var setWindowCaptureIgnored: @Sendable (Bool, CGWindowID, Int32) -> CGError = { _, _, _ in .success }
    package var windows: @Sendable (Int32, [CGWindowID], WindowRecord.Fields) -> [WindowRecord]? = { _, _, _ in nil }
    package var managedDisplays: @Sendable (Int32) -> [ManagedDisplayRecord] = { _ in [] }
    package var windowAt: @Sendable (CGPoint, Int32) -> WindowHit? = { _, _ in nil }
    package var windowSpaces: @Sendable (Int32, CGWindowID, UInt32) -> [SpaceRecord.ID]? = { _, _, _ in nil }
    var spaceLayout: @MainActor @Sendable () -> SpaceLayout = { .separate }
    var spaceChanges: @Sendable () -> AsyncStream<Void> = { AsyncStream(unfolding: { nil }) }
    package var setCurrentSpace: @Sendable (Int32, UUID, SpaceRecord.ID) -> Bool = { _, _, _ in true }
    package var setSpacesVisible: @Sendable (Int32, [SpaceRecord.ID], Bool) -> Bool = { _, _, _ in true }
}

extension ServerTransport {
    static let live = Self(
        mainConnectionID: { () throws(WindowServerError) -> Int32 in try SkyLightRegistry.connectionID() },
        openConnection: { () throws(WindowServerError) -> Int32 in
            var created: Int32 = 0
            let status = SLSReleaseConnection == nil ? CGError.notImplemented : unsafe SLSNewConnection?(0, &created) ?? .notImplemented
            return switch (status, created) {
            case (.success, 0): throw WindowServerError.notOpen
            case (.success, _): created
            case (let failed, _): throw WindowServerError(failed)
            }
        }, releaseConnection: { connection in _ = SLSReleaseConnection?(connection) }, connectionIdentity: SkyLightRegistry.connectionIdentity(of:),
        applyTransaction: { operations, connection, synchronous throws(WindowServerError) in try SkyLightRegistry.commit(operations, on: connection, synchronous: synchronous) },
        requestWindowNotifications: { windows, connection throws(WindowServerError) in
            try WindowServerError.check(unsafe SLSRequestNotificationsForWindows?(connection, windows, Int32(windows.count)) ?? .notImplemented)
        }, subscribeNotifications: { kinds, connection, missionControl, event throws(WindowServerError) in try SkyLightRegistry.subscribe(kinds, on: connection, (missionControl, event)) },
        processDisplayName: { pid, _ in ServerConnection.processDisplayName(of: pid) }, isExposeShieldVisible: SkyLightRegistry.exposeShieldVisible(on:),
        stageManagerWindows: SkyLightRegistry.stageManagerWindows(on:), authenticateEvent: authenticateSkyLightEvent(_:pid:version:), postEvent: { event, pid in event.postToPid(pid) },
        hardwareButtonHeld: { button in CGEventSource.buttonState(.hidSystemState, button: button) }, setWindowCaptureIgnored: SkyLightRegistry.ignoreCapture(_:of:on:),
        windows: { connection, ids, fields in SkyLightRegistry.windows(ids, reading: fields, on: connection) }, managedDisplays: SkyLightRegistry.managedDisplays(on:),
        windowAt: SkyLightRegistry.window(at:on:),
        windowSpaces: { connection, window, options in
            (copySkyLightWindowSpaces(connection: connection, windows: [window].span, options: options, backend: .preferred) as? [NSNumber])?.map { space in SpaceRecord.ID(rawValue: space.uint64Value)
            }
        }, spaceLayout: { NSScreen.screensHaveSeparateSpaces ? .separate : .shared(primary: Display.ID.main.uuid) },
        spaceChanges: { NSWorkspace.shared.notificationCenter.signals(of: NSWorkspace.self, for: .activeSpaceDidChange) },
        setCurrentSpace: { connection, display, space in setSkyLightCurrentSpace(connection: connection, display: display.uuidString as CFString, space: space.rawValue) },
        setSpacesVisible: { connection, spaces, visible in setSkyLightSpacesVisibility(connection: connection, spaces: spaces.map(\.rawValue).span, visible: visible) })
}

private struct OwnedConnection: ~Copyable {
    let id: Int32
    let release: @Sendable (Int32) -> Void

    deinit { release(id) }
}

private final class ServerTransaction: Sendable {
    private struct State: Sendable {
        var operations: [WindowTransactionOperation] = []
        var synchronous: Bool
    }

    private let state: Mutex<State>

    init(synchronous: Bool) { state = Mutex(State(synchronous: synchronous)) }

    func stage(_ operations: [WindowTransactionOperation], synchronous: Bool) {
        state.withLock { held in
            held.operations.append(contentsOf: operations)
            held.synchronous = held.synchronous || synchronous
        }
    }

    func snapshot() -> (operations: [WindowTransactionOperation], synchronous: Bool) { state.withLock { held in (held.operations, held.synchronous) } }
}

public final class ServerConnection: Sendable {
    private struct State {
        var notified: Set<CGWindowID> = []
        var submitted: Result<Set<CGWindowID>, WindowServerError> = .success([])
        var missionControl: Bool?
        var missionControlRevision = 0
        var subscribers: [UUID: (kinds: Set<WindowServerNotification>, stop: @Sendable () -> Void, continuation: ThrowingStream<WindowServerEvent, WindowServerError>.Continuation)] = [:]

        var followsMissionControl: Bool { subscribers.values.contains { subscriber in subscriber.kinds.contains(.missionControlStateChanged) } }
    }

    @TaskLocal private static var activeTransactions: [ObjectIdentifier: ServerTransaction] = [:]

    let transport: ServerTransport
    public let accessibility: AccessibilityService
    package let windowAccess: AXWindowAccess
    package let frameWriter: FrameWriter
    private let eventThread: DedicatedRunLoopThread
    private let state = Mutex(State())
    private let queryConnection: Mutex<OwnedConnection>
    private let captureConnection: Mutex<OwnedConnection>
    private let eventConnection: OwnedConnection
    package let sharedConnectionID: Int32

    public convenience init(accessibility policy: AccessibilityService.Policy = .init()) throws(WindowServerError) { try self.init(transport: .live, accessibility: policy) }

    package init(transport: ServerTransport, accessibility policy: AccessibilityService.Policy = .init(), eventThread: DedicatedRunLoopThread = .notifications) throws(WindowServerError) {
        self.transport = transport
        self.eventThread = eventThread
        let mainConnection = try transport.mainConnectionID()
        sharedConnectionID = mainConnection
        accessibility = AccessibilityService(connectionID: mainConnection, policy: policy)
        windowAccess = .live(in: accessibility)
        frameWriter = FrameWriter(accessor: windowAccess)
        queryConnection = Mutex(OwnedConnection(id: try transport.openConnection(), release: transport.releaseConnection))
        eventConnection = OwnedConnection(
            id: try eventThread.runLoop.run(transport.openConnection), release: { [eventThread] connection in eventThread.runLoop.run { transport.releaseConnection(connection) } })
        captureConnection = Mutex(OwnedConnection(id: try transport.openConnection(), release: transport.releaseConnection))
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

    package var queryConnectionID: Int32 { queryConnection.withLock { connection in connection.id } }

    package var eventConnectionID: Int32 { eventConnection.id }

    package func withQueryConnection<Value, Failure: Error>(_ body: (Int32) throws(Failure) -> Value) throws(Failure) -> Value {
        try queryConnection.withLock { connection throws(Failure) in try body(connection.id) }
    }

    package func withCaptureConnection<Value, Failure: Error>(_ body: (Int32) throws(Failure) -> Value) throws(Failure) -> Value {
        try captureConnection.withLock { connection throws(Failure) in try body(connection.id) }
    }

    package func connectionIdentity(of connectionID: Int32? = nil) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        try transport.connectionIdentity(connectionID ?? sharedConnectionID)
    }

    public static func processDisplayName(of pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.localizedName ?? ProcessInstance.name(of: pid) }

    public func processDisplayName(of pid: pid_t) -> String? { withQueryConnection { queryID in transport.processDisplayName(pid, queryID) } }

    // --- [TRANSACTIONS]

    public func withTransaction<Value>(synchronous: Bool = false, _ body: () throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
        let key = ObjectIdentifier(self)
        let parent = Self.activeTransactions[key]
        let scope = ServerTransaction(synchronous: synchronous)
        var scoped = Self.activeTransactions
        scoped[key] = scope
        let result = try WindowServerError.catching { try Self.$activeTransactions.withValue(scoped, operation: body) }
        let staged = scope.snapshot()
        switch (parent, staged.operations.isEmpty) {
        case (let parent?, _): parent.stage(staged.operations, synchronous: staged.synchronous)
        case (nil, false): try transport.applyTransaction(staged.operations, sharedConnectionID, staged.synchronous)
        case (nil, true): ()
        }
        return result
    }

    public func performTransaction(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(WindowServerError) {
        switch (operations.isEmpty, Self.activeTransactions[ObjectIdentifier(self)]) {
        case (true, _): ()
        case (false, let scope?): scope.stage(operations, synchronous: synchronous)
        case (false, nil): try transport.applyTransaction(operations, sharedConnectionID, synchronous)
        }
    }

    public func setWindowCaptureIgnored(_ ignored: Bool, for windowID: CGWindowID) throws(WindowServerError) {
        try WindowServerError.check(transport.setWindowCaptureIgnored(ignored, windowID, sharedConnectionID))
    }

    // --- [NOTIFICATIONS]

    public func updateNotifiedWindows<Value: Sendable>(_ change: (inout Set<CGWindowID>) -> Value) -> Value {
        let value = state.withLock { held in change(&held.notified) }
        eventThread.runLoop.perform { [weak self] in _ = self?.submit() }
        return value
    }

    package func flushScheduledWindowNotifications() throws(WindowServerError) { _ = try eventThread.runLoop.run { [self] () throws(WindowServerError) -> Set<CGWindowID> in try submit().get() } }

    public func notifications(for kinds: Set<WindowServerNotification>) throws(WindowServerError) -> some AsyncSequence<WindowServerEvent, WindowServerError> & Sendable {
        try eventThread.runLoop.run { [self] () throws(WindowServerError) -> ThrowingStream<WindowServerEvent, WindowServerError> in
            _ = try submit().get()
            let (stream, continuation) = ThrowingStream<WindowServerEvent, WindowServerError>.makeStream()
            let id = UUID()
            let stop = try transport.subscribeNotifications(
                kinds, eventConnection.id, { [weak self] in self?.deliver(to: continuation) { server in .missionControlChanged(active: server.exposeShieldVisible) } },
                { [weak self] event in self?.deliver(to: continuation) { _ in event } })
            state.withLock { held in
                (held.missionControl, held.missionControlRevision) = held.followsMissionControl ? (held.missionControl, held.missionControlRevision) : (nil, held.missionControlRevision + 1)
                held.subscribers[id] = (kinds, stop, continuation)
            }
            continuation.onTermination = { [weak self] _ in self?.eventThread.runLoop.perform { [weak self] in self?.state.withLock { held in held.subscribers.removeValue(forKey: id) }?.stop() } }
            return stream
        }
    }

    private func submit() -> Result<Set<CGWindowID>, WindowServerError> {
        let (prior, wanted) = state.withLock { held in (held.submitted, held.notified) }
        let outcome: Result<Set<CGWindowID>, WindowServerError> =
            switch prior {
            case .success(wanted): prior
            case .success, .failure:
                Result { () throws(WindowServerError) -> Set<CGWindowID> in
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

    private func deliver(to continuation: ThrowingStream<WindowServerEvent, WindowServerError>.Continuation, _ event: @escaping @Sendable (ServerConnection) -> WindowServerEvent) {
        eventThread.runLoop.perform { [weak owner = self] in
            switch owner {
            case let server?:
                let decoded = event(server)
                server.recordNotificationState(decoded)
                continuation.yield(decoded)
            case nil: ()
            }
        }
    }

    // --- [MISSION_CONTROL]

    public var isMissionControlActive: Bool {
        let (known, revision) = state.withLock { held in (held.followsMissionControl ? held.missionControl : nil, held.missionControlRevision) }
        let active = known ?? exposeShieldVisible
        state.withLock { held in held.missionControl = held.missionControlRevision == revision ? active : held.missionControl }
        return active
    }

    private var exposeShieldVisible: Bool { withQueryConnection(transport.isExposeShieldVisible) }

    var stageManagerWindows: [CGRect] { withQueryConnection(transport.stageManagerWindows) }

    func recordNotificationState(_ event: WindowServerEvent) {
        state.withLock { held in
            switch event {
            case .missionControlChanged(let active): (held.missionControl, held.missionControlRevision) = (active, held.missionControlRevision + 1)
            case .window(_, .created), .window(_, .destroyed), .window(_, .shown), .window(_, .hidden), .activeSpaceChanged, .frontmostApplicationChanged:
                (held.missionControl, held.missionControlRevision) = (nil, held.missionControlRevision + 1)
            case .window, .application, .secureInputChanged: ()
            }
        }
    }

    // --- [EVENTS]

    package func authenticateEvent(_ event: CGEvent, pid: pid_t, version: UInt32) -> Bool { transport.authenticateEvent(event, pid, version) }

    public func post(_ event: CGEvent, to pid: pid_t) { transport.postEvent(event, pid) }

    public func holdsHardwareButton(_ button: CGMouseButton) -> Bool { transport.hardwareButtonHeld(button) }

    package static func setEventWindowLocation(_ event: CGEvent, _ location: CGPoint) { _ = SLEventSetWindowLocation?(event, location) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

enum SkyLightRegistry {

    // --- [CONNECTIONS]

    static func connectionID(_ given: Int32? = nil) throws(WindowServerError) -> Int32 {
        switch given ?? SLSMainConnectionID?() {
        case nil: throw WindowServerError.absent
        case 0: throw WindowServerError.notOpen
        case let resolved?: resolved
        }
    }

    static func connectionIdentity(of connection: Int32) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        var (process, version): (pid_t, UInt32) = (0, 0)
        return switch unsafe SLSConnectionGetPIDAndVersion?(connection, &process, &version) ?? .notImplemented {
        case .success: (process, version)
        case .invalidContext: nil
        case let status: throw WindowServerError(status)
        }
    }

    // --- [TRANSACTIONS]

    static func region(_ bounds: CGRect) throws(WindowServerError) -> CGSRegion {
        var region: Unmanaged<CGSRegion>?
        let status = withUnsafePointer(to: bounds) { rect in unsafe CGSNewRegionWithRect?(rect, &region) } ?? .notImplemented
        return switch (status, unsafe region?.takeRetainedValue()) {
        case (.success, let created?): created
        case (.success, nil): throw WindowServerError(CGError.failure)
        case (let failed, _): throw WindowServerError(failed)
        }
    }

    static func commit(_ operations: [WindowTransactionOperation], on connection: Int32, synchronous: Bool) throws(WindowServerError) {
        let transaction: SLSTransaction =
            switch unsafe SLSTransactionCreate?(connection)?.takeRetainedValue() {
            case let created?: created
            case nil: throw WindowServerError(CGError.notImplemented)
            }
        let staged = try operations.map { operation throws(WindowServerError) -> Void? in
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
        try WindowServerError.check(status)
    }

    static func ignoreCapture(_ ignored: Bool, of window: CGWindowID, on connection: Int32) -> CGError {
        SLSSetWindowProperty?(connection, window, "IgnoreForScreencaptureWindowSelection" as CFString, ignored ? kCFBooleanTrue : kCFBooleanFalse) ?? .notImplemented
    }

    // --- [NOTIFICATIONS]

    private static let handlers = CallbackRegistry<(missionControl: @Sendable () -> Void, event: @Sendable (WindowServerEvent) -> Void)>()

    private static let notify: @Sendable @convention(c) (UInt32, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void = { raw, data, length, context, _ in
        let delivery: (@Sendable () -> Void)? =
            switch (unsafe handlers[context], WindowServerNotification(rawValue: raw)) {
            case (let handler?, .missionControlStateChanged?): handler.missionControl
            case (let handler?, let notification?):
                unsafe WindowServerEvent.decoded(notification, UnsafeRawBufferPointer(start: data, count: data == nil ? 0 : max(0, length)).bytes).map {
                    (event: WindowServerEvent) -> @Sendable () -> Void in { handler.event(event) }
                }
            case (nil, _), (_, nil): nil
            }
        delivery?()
    }

    static func subscribe(
        _ kinds: Set<WindowServerNotification>, on connection: Int32, _ handler: (missionControl: @Sendable () -> Void, event: @Sendable (WindowServerEvent) -> Void)
    ) throws(WindowServerError) -> @Sendable () -> Void {
        let operations: (register: SLSConnectionNotifyProcRegistration, remove: SLSConnectionNotifyProcRegistration) =
            switch unsafe (SLSRegisterConnectionNotifyProc, SLSRemoveConnectionNotifyProc) {
            case (let register?, let remove?): unsafe (register, remove)
            case (nil, _), (_, nil): throw .absent
            }
        let registration = handlers.register(handler)
        let ordered = kinds.sorted { lhs, rhs in lhs.rawValue < rhs.rawValue }
        let refusal = ordered.enumerated().lazy.map { index, kind in (index, kind, unsafe operations.register(connection, notify, kind.rawValue, registration.context)) }.first { _, _, status in
            status != .success
        }
        let installed = ordered.prefix(refusal?.0 ?? ordered.count)
        let stop: @Sendable () -> Void = {
            registration.cancel()
            installed.forEach { kind in _ = unsafe operations.remove(connection, notify, kind.rawValue, registration.context) }
        }
        return try refusal.map { _, _, status throws(WindowServerError) -> @Sendable () -> Void in
            stop()
            throw .init(status)
        } ?? stop
    }

    // --- [MISSION_CONTROL]

    private static func processes(of bundleIdentifier: String) -> Set<pid_t> { Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).map(\.processIdentifier)) }

    static func stageManagerWindows(on connection: Int32) -> [CGRect] {
        let windowManager = processes(of: "com.apple.WindowManager")
        let records = windowManager.isEmpty ? [] : windows([], reading: .onscreen, on: connection) ?? []
        return records.filter { record in windowManager.contains(record.ownerPID) && record.alpha > 0 && !record.tags.contains(.hidden) }.map(\.bounds)
    }

    static func exposeShieldVisible(on connection: Int32) -> Bool {
        let (dock, windowManager) = (processes(of: "com.apple.dock"), processes(of: "com.apple.WindowManager"))
        let displays: [CGRect] =
            switch Result(catching: { () throws(DesktopError) in try Display.ids(.online).map(\.bounds) }) {
            case .success(let bounds): bounds
            case .failure: []
            }
        return !(dock.isEmpty && windowManager.isEmpty)
            && windows([], reading: [.title], on: connection)?.contains { record in
                (windowManager.contains(record.ownerPID) && record.level == CGWindowLevelForKey(.utilityWindow) && !record.tags.contains(.hidden)
                    && displays.contains { display in record.bounds.contains(display) })
                    || (dock.contains(record.ownerPID) && record.level == CGWindowLevelForKey(.dockWindow) && record.alpha > 0
                        && record.title.map(["ExposeShieldWindow", "Mission Control"].contains) == true)
            } == true
    }
}
