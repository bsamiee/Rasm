public import AccessibilityControl
internal import AppKit
internal import AsyncAlgorithms
public import Concurrency
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import MemberwiseInit
public import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class OwnedConnection: Sendable {
    private let current: Mutex<(id: Int32, release: @Sendable () -> Void)?>

    init(id: Int32, release: @escaping @Sendable (Int32) -> Void) { current = Mutex((id, { release(id) })) }

    deinit { close() }

    var id: Int32? { current.withLock { $0?.id } }

    func access<Value>(_ operation: (Int32) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
        try current.withLock { held throws(WindowServerError) in try operation(WindowServerError.require(held?.id, or: .notOpen)) }
    }

    func close() { current.withLock { $0.take() }?.release() }
}

final class FocusObservations: Sendable {
    private let tasks = Mutex<[UUID: Task<Void, Never>]?>([:])

    func start(of pid: pid_t, in client: AccessibilityClient) throws(WindowServerError) -> FocusObservation {
        let id = UUID()
        return try tasks.withLock { held throws(WindowServerError) in
            try WindowServerError.require(held != nil, .cancelled)
            let observation = FocusObservation(of: pid, in: client) { [weak self] in self?.tasks.withLock { $0?[id] = nil } }
            held?[id] = observation.task
            return observation
        }
    }

    func cancel() -> [Task<Void, Never>] {
        let active = Array((tasks.withLock { $0.take() } ?? [:]).values)
        active.forEach { $0.cancel() }
        return active
    }
}

public final class ServerConnection: Sendable {
    @MemberwiseInit(.public) public struct WindowPolicy: Equatable, Sendable {
        @MemberwiseInit(.public) public struct HiddenWindowSearch: Equatable, Sendable {
            public var duration: Duration = .milliseconds(150)
            public var limit: Int = 3_000
            public var rest: Duration = .seconds(5)
        }

        public var windowCacheCapacity: Int = 256
        public var menuSearchDepth: Int = 4
        public var hiddenWindowSearch: HiddenWindowSearch = .init()
    }

    public struct Notifications: AsyncSequence, Sendable {
        fileprivate let connection: ServerConnection
        fileprivate let id: UUID
        fileprivate let events: ThrowingStream<WindowServerEvent, WindowServerError>

        package var watchedWindows: Set<CGWindowID>? { connection.subscriptions.watchedWindows(of: id) }

        public func makeAsyncIterator() -> ThrowingStream<WindowServerEvent, WindowServerError>.AsyncIterator { events.makeAsyncIterator() }

        public func watch(_ windows: Set<CGWindowID>) throws(WindowServerError) { try connection.subscriptions.watch(windows, for: id) }

        public func cancel() { connection.subscriptions.cancel(id) }
    }

    private struct Shutdown: Sendable {
        let frames: FrameWriter
        let focus: FocusObservations
        let subscriptions: NotificationSubscriptions
        let connections: [OwnedConnection]
        let processes: WindowProcesses?
        let client: AccessibilityClient?
        let retired: Deferred<Void, Never>

        func run() {
            let written = frames.close()
            let observers = focus.cancel()
            subscriptions.close()
            connections.forEach { $0.close() }
            Task.detached {
                _ = await written.wait()
                await observers.async.forEach { await $0.value }
                await processes?.finish()
                client?.close()
                retired.resolve()
            }
        }
    }

    @TaskLocal private static var activeTransactions: [ObjectIdentifier: WindowTransaction] = [:]

    private static let notificationThread = DedicatedRunLoopThread(name: "WindowServer.notifications")
    let transport: ServerTransport
    public let accessibility: AccessibilityClient
    let windowAccess: WindowAccess
    let frameWriter: FrameWriter
    package let sharedConnectionID: Int32
    let spaceMembershipChanges = Mutex<[CGWindowID: PendingSpaceMembership]>([:])
    private let queryConnection: OwnedConnection
    private let captureConnection: OwnedConnection
    private let eventConnection: OwnedConnection
    fileprivate let subscriptions: NotificationSubscriptions
    private let focusObservations = FocusObservations()
    private let ownedClient: AccessibilityClient?
    private let shutdown: Mutex<Shutdown?>
    private let retired = Deferred<Void, Never>()

    public convenience init(accessibility policy: AccessibilityClient.Policy = .init(), windows: WindowPolicy = .init()) throws(WindowServerError) {
        try self.init(transport: .live, accessibility: policy, windows: windows)
    }

    public convenience init(client: AccessibilityClient, windows: WindowPolicy = .init()) throws(WindowServerError) { try self.init(transport: .live, client: client, windows: windows) }

    package init(
        transport: ServerTransport, accessibility policy: AccessibilityClient.Policy = .init(), client: AccessibilityClient? = nil, windows: WindowPolicy = .init(),
        eventThread: DedicatedRunLoopThread? = nil
    ) throws(WindowServerError) {
        let thread = eventThread ?? Self.notificationThread
        let shared = try transport.mainConnectionID()
        let active =
            client
            ?? AccessibilityClient(policy: policy) { pid throws(AccessibilityError) in try AccessibilityError.catching { try ProcessSerial.of(pid)?.pendingEventAge(connectionID: shared) } }
        let owned = client == nil ? active : nil
        let query = OwnedConnection(id: try transport.openConnection(), release: transport.releaseConnection)
        let events = OwnedConnection(id: try thread.runLoop.run(transport.openConnection)) { id in thread.runLoop.run { transport.releaseConnection(id) } }
        let capture = OwnedConnection(id: try transport.openConnection(), release: transport.releaseConnection)
        (self.transport, accessibility, ownedClient, sharedConnectionID) = (transport, active, owned, shared)
        (queryConnection, eventConnection, captureConnection) = (query, events, capture)
        windowAccess = .live(in: active, policy: windows)
        frameWriter = FrameWriter(accessor: windowAccess)
        subscriptions = NotificationSubscriptions(transport: transport, connection: events, thread: thread) { (try? query.access(transport.isExposeShieldVisible)) ?? false }
        shutdown = Mutex(
            Shutdown(
                frames: frameWriter, focus: focusObservations, subscriptions: subscriptions, connections: [query, capture], processes: windowAccess.processes, client: owned, retired: retired))
    }

    deinit { close() }

    // --- [CONNECTIONS]

    func requireOpen() throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(shutdown.withLock { $0 != nil }, .cancelled)
    }

    package var queryConnectionID: Int32? { queryConnection.id }

    package var eventConnectionID: Int32? { eventConnection.id }

    func withQueryConnection<Value>(_ body: (Int32) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value { try queryConnection.access(body) }

    func withCaptureConnection<Value>(_ body: (Int32) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value { try captureConnection.access(body) }

    package func connectionIdentity(of connectionID: Int32? = nil) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        try transport.connectionIdentity(connectionID ?? sharedConnectionID)
    }

    // --- [PROCESSES]

    public func pendingEventAge(for process: ProcessInstance) throws(WindowServerError) -> Duration? {
        try requireOpen()
        try process.requireLiving()
        return try WindowServerError.require(ProcessSerial.of(process.pid), or: .absent).pendingEventAge(connectionID: sharedConnectionID)
    }

    public static func processDisplayName(of pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.localizedName ?? ProcessInstance.name(of: pid) }

    public func processDisplayName(of pid: pid_t) -> String? { try? withQueryConnection { queryID in transport.processDisplayName(pid, queryID) } }

    // --- [TRANSACTIONS]

    public func withTransaction<Value>(synchronous: Bool = false, _ body: () throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
        let scope = WindowTransaction(synchronous: synchronous)
        let scopes = Self.activeTransactions.merging([ObjectIdentifier(self): scope]) { _, child in child }
        let outcome = Result { () throws(WindowServerError) in try WindowServerError.catching { try Self.$activeTransactions.withValue(scopes, operation: body) } }
        let staged = scope.close()
        let value = try outcome.get()
        try submit(staged)
        return value
    }

    public func performTransaction(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(WindowServerError) {
        try submit(WindowTransaction.Batch(operations, synchronous: synchronous))
    }

    private func submit(_ batch: WindowTransaction.Batch?) throws(WindowServerError) {
        try batch?.submit(within: Self.activeTransactions[ObjectIdentifier(self)]) { batch throws(WindowServerError) in
            try withQueryConnection { _ throws(WindowServerError) in try transport.applyTransaction(batch.operations, sharedConnectionID, batch.synchronous) }
        }
    }

    // --- [NOTIFICATIONS]

    public func notifications(for kinds: Set<WindowServerNotification>, windows: Set<CGWindowID> = []) throws(WindowServerError) -> Notifications {
        let (id, events) = try subscriptions.subscribe(
            to: kinds, windows: windows, onDestroyed: { [weak self] window in self?.forget(windowID: window) }, onTermination: { [self] id in subscriptions.retire(id) })
        return Notifications(connection: self, id: id, events: events)
    }

    func observeFocus(of pid: pid_t) throws(WindowServerError) -> FocusObservation { try focusObservations.start(of: pid, in: accessibility) }

    package func forget(windowID id: CGWindowID) {
        let successor = (try? window(id: id, reading: [])).map { record in WindowOwner(record, process: try? transport.processInstance(record.ownerPID)) }
        spaceMembershipChanges.withLock { pending in pending[id] = successor.flatMap { owner in pending[id]?.kept(by: owner) } }
        frameWriter.invalidate(windowID: id, preserving: successor)
    }

    // --- [MISSION_CONTROL]

    public var isMissionControlActive: Bool { subscriptions.isMissionControlActive }

    var stageManagerWindows: [CGRect] { (try? withQueryConnection(transport.stageManagerWindows)) ?? [] }

    // --- [EVENTS]

    package func authenticateEvent(_ event: CGEvent, pid: pid_t, version: UInt32) -> Bool { transport.authenticateEvent(event, pid, version) }

    public func post(_ event: CGEvent, to pid: pid_t) { transport.postEvent(event, pid) }

    public func holdsHardwareButton(_ button: CGMouseButton) -> Bool { transport.hardwareButtonHeld(button) }

    package static func setEventWindowLocation(_ event: CGEvent, _ location: CGPoint) { SLEventSetWindowLocation?(event, location) }

    // --- [CAPTURE_EXCLUSION]

    public func setWindowCaptureIgnored(_ ignored: Bool, for windowID: CGWindowID) throws(WindowServerError) {
        try withCaptureConnection { _ throws(WindowServerError) in try WindowServerError.check(transport.setWindowCaptureIgnored(ignored, windowID, sharedConnectionID)) }
    }

    // --- [SHUTDOWN]

    public func close() { shutdown.withLock { $0.take() }?.run() }

    public func finish() async {
        close()
        await withTaskCancellationShield {
            _ = await retired.wait()
            await ownedClient?.finish()
        }
    }
}
