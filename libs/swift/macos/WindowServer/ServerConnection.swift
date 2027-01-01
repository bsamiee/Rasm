public import AccessibilityControl
internal import AppKit
internal import AsyncAlgorithms
public import Concurrency
public import CoreGraphics
internal import Encoding
internal import Foundation
internal import MemberwiseInit
public import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ServerConnection: Sendable {
    @MemberwiseInit(.public) public struct WindowPolicy: Equatable, Sendable {
        @MemberwiseInit(.public) public struct HiddenWindowSearch: Equatable, Sendable {
            public var duration: Duration = .milliseconds(150)
            public var limit: Int = 3_000
            public var rest: Duration = .seconds(5)
        }

        public var windowCacheCapacity: Int = 256
        public var menuSearchDepth: Int = 4
        public var consecutiveUnknownCursors: Int = 8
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

    @TaskLocal private static var activeTransactions: [ObjectIdentifier: WindowTransaction] = [:]

    private static let notificationThread = DedicatedRunLoopThread(name: "WindowServer.notifications")

    let transport: ServerTransport
    public let accessibility: AccessibilityClient
    let windowAccess: WindowAccess
    let frameWriter: FrameWriter
    let sharedConnectionID: Int32
    let spaceMembershipChanges = Mutex<[CGWindowID: PendingSpaceMembership]>([:])
    private let queryConnection: OwnedConnection
    private let captureConnection: OwnedConnection
    private let subscriptions: NotificationSubscriptions
    private let observers = Mutex<[UUID: Task<Void, Never>]?>([:])
    private let ownedClient: AccessibilityClient?
    private let retired = Deferred<Void, Never>()

    public convenience init(accessibility policy: AccessibilityClient.Policy = .init(), windows: WindowPolicy = .init()) throws(WindowServerError) {
        try self.init(transport: .live, accessibility: policy, windows: windows)
    }

    public convenience init(client: AccessibilityClient, windows: WindowPolicy = .init()) throws(WindowServerError) { try self.init(transport: .live, client: client, windows: windows) }

    init(
        transport: ServerTransport, accessibility policy: AccessibilityClient.Policy = .init(), client: AccessibilityClient? = nil, windows: WindowPolicy = .init(),
        eventThread: DedicatedRunLoopThread? = nil
    ) throws(WindowServerError) {
        let shared = try transport.mainConnectionID()
        queryConnection = try OwnedConnection(transport)
        subscriptions = try NotificationSubscriptions(transport: transport, query: queryConnection, thread: eventThread ?? Self.notificationThread)
        captureConnection = try OwnedConnection(transport)
        let active =
            client ?? AccessibilityClient(policy: policy) { pid throws(AccessibilityError) in try AccessibilityError.catching { try ProcessSerial.of(pid)?.pendingEventAge(connectionID: shared) } }
        (self.transport, accessibility, ownedClient, sharedConnectionID) = (transport, active, client == nil ? active : nil, shared)
        windowAccess = .live(in: active, policy: windows)
        frameWriter = FrameWriter(
            accessor: windowAccess,
            requireOwner: { [queryConnection, windowOwner = transport.windowOwner, windows = transport.windows] id, owner throws(WindowServerError) in
                let current = try queryConnection.access { connection in windowOwner?(id, connection) ?? windows(connection, .ids([id]), false, [])?.first { $0.id == id }?.ownerConnection }
                try WindowServerError.require(current == owner, .absent)
            })
    }

    deinit { close() }

    public var isMissionControlActive: Bool { subscriptions.isMissionControlActive }
    var stageManagerWindows: [CGRect] { (try? withQueryConnection(transport.stageManagerWindows)) ?? [] }

    // --- [CONNECTIONS]

    func requireOpen() throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        try WindowServerError.require(observers.withLock { $0 != nil }, .cancelled)
    }

    func withQueryConnection<Value>(_ body: (Int32) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value { try queryConnection.access(body) }
    func withCaptureConnection<Value>(_ body: (Int32) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value { try captureConnection.access(body) }

    // --- [PROCESSES]

    public static func processDisplayName(of pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.localizedName ?? ProcessInstance.name(of: pid) }

    public func pendingEventAge(for process: ProcessInstance) throws(WindowServerError) -> Duration? {
        try requireOpen()
        try process.requireLiving()
        return try WindowServerError.require(ProcessSerial.of(process.pid), or: .absent).pendingEventAge(connectionID: sharedConnectionID)
    }

    // --- [TRANSACTIONS]

    public func withTransaction<Value>(synchronous: Bool = false, _ body: () throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
        let scope = WindowTransaction(synchronous: synchronous)
        let scopes = Self.activeTransactions.merging([ObjectIdentifier(self): scope]) { _, child in child }
        let outcome = Self.$activeTransactions.withValue(scopes) { Result(catching: body) }
        let staged = scope.close()
        let value = try outcome.get()
        try performTransaction(staged.operations, synchronous: staged.synchronous)
        return value
    }

    public func performTransaction(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(WindowServerError) {
        switch Self.activeTransactions[ObjectIdentifier(self)] {
        case _ where operations.isEmpty: ()
        case let scope?: try scope.stage(operations, synchronous: synchronous)
        case nil: try withQueryConnection { _ throws(WindowServerError) in try transport.applyTransaction(operations, sharedConnectionID, synchronous) }
        }
    }

    // --- [OBSERVATIONS]

    public func notifications(for kinds: Set<WindowServerNotification>, windows: Set<CGWindowID> = []) throws(WindowServerError) -> Notifications {
        let (id, events) = try subscriptions.subscribe(to: kinds, windows: windows) { [weak self] window in self?.forget(windowID: window) }
        return Notifications(connection: self, id: id, events: events)
    }

    package func forget(windowID id: CGWindowID) {
        let successor = (try? window(id: id, reading: [])).map { record in WindowOwner(record, process: try? transport.processInstance(record.ownerPID)) }
        spaceMembershipChanges.withLock { pending in pending[id] = pending[id].flatMap { change in successor?.agrees(with: change.owner) == true ? change : nil } }
        frameWriter.invalidate(windowID: id, preserving: successor)
    }

    func observeFocus(of pid: pid_t) throws(WindowServerError) -> FocusObservation {
        let id = UUID()
        return try observers.withLock { active throws(WindowServerError) in
            try WindowServerError.require(active != nil, .cancelled)
            let observation = FocusObservation(of: pid, in: accessibility) { [weak self] in self?.observers.withLock { $0?[id] = nil } }
            active?[id] = observation.task
            return observation
        }
    }

    // --- [EVENTS]

    public func post(_ event: CGEvent, to pid: pid_t) { transport.postEvent(event, pid) }
    public func holdsHardwareButton(_ button: CGMouseButton) -> Bool { transport.hardwareButtonHeld(button) }

    // --- [CAPTURE_EXCLUSION]

    public func setWindowCaptureIgnored(_ ignored: Bool, for windowID: CGWindowID) throws(WindowServerError) {
        try withCaptureConnection { _ throws(WindowServerError) in try WindowServerError.check(transport.setWindowCaptureIgnored(ignored, windowID, sharedConnectionID)) }
    }

    // --- [SHUTDOWN]

    public func close() {
        switch observers.withLock({ $0.take() }) {
        case nil: ()
        case let active?:
            let written = frameWriter.close()
            active.values.forEach { $0.cancel() }
            let releases = [subscriptions.close(), queryConnection.close(), captureConnection.close()]
            Task.detached { [processes = windowAccess.processes, ownedClient, retired] in
                _ = await written.wait()
                await active.values.async.forEach { await $0.value }
                await releases.async.forEach { _ = await $0.wait() }
                await processes?.finish()
                await ownedClient?.finish()
                retired.resolve()
            }
        }
    }

    public func finish() async {
        close()
        _ = await retired.wait()
    }
}

final class OwnedConnection: Sendable {
    final class Handle: Sendable {
        let id: Int32
        let released = Deferred<Void, Never>()
        private let release: @Sendable (Int32) -> Void

        init(_ transport: ServerTransport) throws(WindowServerError) { (id, release) = (try transport.openConnection(), transport.releaseConnection) }

        deinit {
            release(id)
            released.resolve()
        }
    }

    private let current: Mutex<Handle?>
    private let serial = Mutex(())
    let released: Deferred<Void, Never>

    init(_ transport: ServerTransport) throws(WindowServerError) {
        let handle = try Handle(transport)
        current = Mutex(handle)
        released = handle.released
    }

    var handle: Handle? { current.withLock { $0 } }

    func access<Value>(_ operation: (Int32) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
        let handle = try WindowServerError.require(self.handle, or: .notOpen)
        defer { extendLifetime(handle) }
        return try serial.withLock { _ throws(WindowServerError) in try operation(handle.id) }
    }

    @discardableResult func close() -> Deferred<Void, Never> {
        _ = current.withLock { $0.take() }
        return released
    }
}
