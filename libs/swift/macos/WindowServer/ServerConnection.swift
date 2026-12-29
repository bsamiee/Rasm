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

private final class OwnedConnection: Sendable {
    private let current: Mutex<Int32?>
    private let release: @Sendable (Int32) -> Void

    init(id: Int32, release: @escaping @Sendable (Int32) -> Void) {
        current = Mutex(id)
        self.release = release
    }

    deinit { close() }

    var id: Int32? { current.withLock { $0 } }

    func close() {
        switch current.withLock({ $0.take() }) {
        case let id?: release(id)
        case nil: ()
        }
    }

    func access<Value>(_ operation: (Int32) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
        try current.withLock { id throws(WindowServerError) in
            switch id {
            case let id?: try operation(id)
            case nil: throw .notOpen
            }
        }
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
        fileprivate let stream: ThrowingStream<WindowServerEvent, WindowServerError>

        public func makeAsyncIterator() -> ThrowingStream<WindowServerEvent, WindowServerError>.AsyncIterator { stream.makeAsyncIterator() }

        public func watch(_ windows: Set<CGWindowID>) throws(WindowServerError) {
            switch connection.state.withLock({ held in (held.submitted, held.subscribers[id]) }) {
            case (.some, let active?) where active.continuation != nil && active.windows == windows: return
            default: try connection.eventThread.runLoop.run { [connection, id] () throws(WindowServerError) in try connection.submit(for: id, watching: windows) }
            }
        }

        public func cancel() { connection.eventThread.runLoop.run { [connection, id] in connection.unsubscribe(id) } }
    }

    private struct Subscriber: Sendable {
        let observesMissionControl: Bool
        let stop: @Sendable () -> Void
        var continuation: ThrowingStream<WindowServerEvent, WindowServerError>.Continuation?
        var windows: Set<CGWindowID> = []

        func finish(throwing failure: WindowServerError? = nil) {
            stop()
            continuation?.onTermination = nil
            continuation?.finish(throwing: failure)
        }
    }

    private struct State {
        var closed = false
        var focusObservations: [UUID: Task<Void, Never>] = [:]
        var submitted: Set<CGWindowID>? = []
        var missionControl: (active: Bool?, revision: Int)?
        var missionControlRevision = 0
        var subscribers: [UUID: Subscriber] = [:] {
            didSet {
                missionControlRevision += 1
                missionControl = subscribers.values.first { $0.observesMissionControl && $0.continuation != nil }.map { _ in (missionControl?.active, missionControlRevision) }
            }
        }
    }

    @TaskLocal private static var activeTransactions: [ObjectIdentifier: WindowTransaction] = [:]

    private static let notificationThread = DedicatedRunLoopThread(name: "WindowServer.notifications")
    let transport: ServerTransport
    public let accessibility: AccessibilityClient
    private let ownedClient: AccessibilityClient?
    let windowAccess: WindowAccess
    package let frameWriter: FrameWriter
    private let eventThread: DedicatedRunLoopThread
    private let state = Mutex(State())
    private let retired = Deferred<Void, Never>()
    let spaceMembershipChanges = Mutex<[CGWindowID: PendingSpaceMembership]>([:])
    private let queryConnection: OwnedConnection
    private let captureConnection: OwnedConnection
    private let eventConnection: OwnedConnection
    package let sharedConnectionID: Int32

    public convenience init(accessibility policy: AccessibilityClient.Policy = .init(), windows: WindowPolicy = .init()) throws(WindowServerError) {
        try self.init(transport: .live, accessibility: policy, windows: windows)
    }

    public convenience init(client: AccessibilityClient, windows: WindowPolicy = .init()) throws(WindowServerError) { try self.init(transport: .live, client: client, windows: windows) }

    package init(
        transport: ServerTransport, accessibility policy: AccessibilityClient.Policy = .init(), client: AccessibilityClient? = nil, windows: WindowPolicy = .init(),
        eventThread thread: DedicatedRunLoopThread? = nil
    ) throws(WindowServerError) {
        self.transport = transport
        let eventThread = thread ?? Self.notificationThread
        self.eventThread = eventThread
        let mainConnection = try transport.mainConnectionID()
        sharedConnectionID = mainConnection
        let active =
            client
            ?? AccessibilityClient(policy: policy) { pid throws(AccessibilityError) in try AccessibilityError.catching { try ProcessSerial.of(pid)?.pendingEventAge(connectionID: mainConnection) } }
        accessibility = active
        ownedClient =
            switch client {
            case nil: active
            case .some: nil
            }
        windowAccess = .live(in: active, policy: windows)
        frameWriter = FrameWriter(accessor: windowAccess)
        queryConnection = OwnedConnection(id: try transport.openConnection(), release: transport.releaseConnection)
        eventConnection = OwnedConnection(id: try eventThread.runLoop.run(transport.openConnection), release: { connection in eventThread.runLoop.run { transport.releaseConnection(connection) } })
        captureConnection = OwnedConnection(id: try transport.openConnection(), release: transport.releaseConnection)
    }

    deinit { close() }

    public func close() {
        let active = state.withLock { held -> ([UUID: Task<Void, Never>], [UUID: Subscriber])? in
            switch held.closed {
            case true: return nil
            case false:
                held.closed = true
                return (exchange(&held.focusObservations, with: [:]), exchange(&held.subscribers, with: [:]))
            }
        }
        switch active {
        case nil: return
        case (let observations, let subscribers)?:
            let frames = frameWriter.close()
            observations.values.forEach { $0.cancel() }
            eventThread.runLoop.run { [eventConnection] in
                subscribers.values.forEach { $0.finish() }
                eventConnection.close()
            }
            queryConnection.close()
            captureConnection.close()
            let release: @Sendable () -> Void = { [windowAccess, ownedClient, retired] in
                windowAccess.processes?.invalidate()
                ownedClient?.close()
                retired.resolve()
            }
            switch (frames.isResolved, observations.isEmpty) {
            case (true, true): release()
            default:
                Task.detached {
                    _ = await frames.outcome()
                    await observations.values.async.forEach { await $0.value }
                    release()
                }
            }
        }
    }

    public func finish() async {
        close()
        await withTaskCancellationShield { [retired, ownedClient] in
            _ = await retired.outcome()
            await ownedClient?.finish()
        }
    }

    // --- [CONNECTIONS]

    func requireOpen() throws(WindowServerError) {
        try WindowServerError.checkCancellation()
        switch state.withLock(\.closed) {
        case true: throw .cancelled
        case false: ()
        }
    }

    package var queryConnectionID: Int32? { queryConnection.id }

    package var eventConnectionID: Int32? { eventConnection.id }

    func withQueryConnection<Value>(_ body: (Int32) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value { try queryConnection.access(body) }

    func withCaptureConnection<Value>(_ body: (Int32) throws(WindowServerError) -> Value) throws(WindowServerError) -> Value { try captureConnection.access(body) }

    public func pendingEventAge(for process: ProcessInstance) throws(WindowServerError) -> Duration? {
        switch process.hasExited {
        case true: throw .noSuchProcess
        case false: try ProcessSerial.of(process.pid)?.pendingEventAge(connectionID: sharedConnectionID)
        }
    }

    package func connectionIdentity(of connectionID: Int32? = nil) throws(WindowServerError) -> (process: pid_t, version: UInt32)? {
        try transport.connectionIdentity(connectionID ?? sharedConnectionID)
    }

    public static func processDisplayName(of pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.localizedName ?? ProcessInstance.name(of: pid) }

    public func processDisplayName(of pid: pid_t) -> String? { try? withQueryConnection { queryID in transport.processDisplayName(pid, queryID) } }

    // --- [TRANSACTIONS]

    public func withTransaction<Value>(synchronous: Bool = false, _ body: () throws(WindowServerError) -> Value) throws(WindowServerError) -> Value {
        let key = ObjectIdentifier(self)
        let scope = WindowTransaction(synchronous: synchronous)
        let scoped = Self.activeTransactions.merging([key: scope]) { _, child in child }
        let result = try WindowServerError.catching { try Self.$activeTransactions.withValue(scoped, operation: body) }
        let staged = scope.snapshot()
        try performTransaction(staged.operations, synchronous: staged.synchronous)
        return result
    }

    public func performTransaction(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(WindowServerError) {
        switch (operations.isEmpty, Self.activeTransactions[ObjectIdentifier(self)]) {
        case (true, _): ()
        case (false, let scope?): scope.stage(operations, synchronous: synchronous)
        case (false, nil): try withQueryConnection { _ throws(WindowServerError) in try transport.applyTransaction(operations, sharedConnectionID, synchronous) }
        }
    }

    public func setWindowCaptureIgnored(_ ignored: Bool, for windowID: CGWindowID) throws(WindowServerError) {
        try withCaptureConnection { _ throws(WindowServerError) in try WindowServerError.check(transport.setWindowCaptureIgnored(ignored, windowID, sharedConnectionID)) }
    }

    // --- [NOTIFICATIONS]

    func observeFocus(of pid: pid_t) throws(WindowServerError) -> FocusObservation {
        let id = UUID()
        return try state.withLock { held throws(WindowServerError) in
            switch held.closed {
            case true: throw .cancelled
            case false:
                let observation = FocusObservation(of: pid, in: accessibility) { [weak self] in self?.state.withLock { $0.focusObservations[id] = nil } }
                held.focusObservations[id] = observation.task
                return observation
            }
        }
    }

    public func notifications(for kinds: Set<WindowServerNotification>, windows: Set<CGWindowID> = []) throws(WindowServerError) -> Notifications {
        try eventThread.runLoop.run { [self] () throws(WindowServerError) -> Notifications in
            let (stream, continuation) = ThrowingStream<WindowServerEvent, WindowServerError>.makeStream()
            let id = UUID()
            let stop = try eventConnection.access { connection throws(WindowServerError) in
                try transport.subscribeNotifications(
                    kinds, connection, { [weak self] in self?.deliver(to: id) { server in .missionControlChanged(active: server.exposeShieldVisible) } },
                    { [weak self] event in self?.deliver(to: id) { _ in event } })
            }
            do throws(WindowServerError) {
                try state.withLock { held throws(WindowServerError) in
                    switch held.closed {
                    case true: throw .notOpen
                    case false: held.subscribers[id] = Subscriber(observesMissionControl: kinds.contains(.missionControlStateChanged), stop: stop, continuation: continuation)
                    }
                }
            } catch {
                stop()
                throw error
            }
            continuation.onTermination = { [self] _ in
                state.withLock { $0.subscribers[id]?.continuation = nil }
                eventThread.runLoop.perform { [self] in unsubscribe(id) }
            }
            let subscription = Notifications(connection: self, id: id, stream: stream)
            do throws(WindowServerError) { try subscription.watch(windows) } catch {
                unsubscribe(id)
                throw error
            }
            return subscription
        }
    }

    private func unsubscribe(_ id: UUID) {
        switch state.withLock({ $0.subscribers.removeValue(forKey: id) }) {
        case nil: return
        case let subscriber?:
            do throws(WindowServerError) {
                try submit(for: id)
                subscriber.finish()
            } catch { subscriber.finish(throwing: error) }
        }
    }

    private func submit(for id: UUID, watching windows: Set<CGWindowID>? = nil) throws(WindowServerError) {
        let (previous, wanted) = try state.withLock { held throws(WindowServerError) in
            switch windows {
            case .some where held.subscribers[id]?.continuation == nil: throw .notOpen
            default: break
            }
            let others = held.subscribers.lazy.filter { $0.key != id && $0.value.continuation != nil }
            return (held.submitted, (windows ?? []).union(others.flatMap(\.value.windows)))
        }
        switch previous {
        case wanted?: break
        default:
            state.withLock { $0.submitted = nil }
            try eventConnection.access { connection throws(WindowServerError) in try transport.requestWindowNotifications(wanted.sorted(), connection) }
        }
        state.withLock { held in
            held.submitted = wanted
            held.subscribers[id]?.windows = windows ?? []
        }
    }

    private func deliver(to id: UUID, _ event: @escaping @Sendable (ServerConnection) -> WindowServerEvent) {
        eventThread.runLoop.perform { [weak self] in
            switch (self, self?.state.withLock({ $0.subscribers[id] })) {
            case (let server?, let subscriber?) where subscriber.continuation != nil:
                let decoded = event(server)
                switch decoded {
                case .window(let window, let change) where change != .created && change != .shown && !subscriber.windows.contains(window): ()
                default:
                    server.recordNotificationState(decoded, from: id)
                    subscriber.continuation?.yield(decoded)
                }
            default: ()
            }
        }
    }

    // --- [MISSION_CONTROL]

    public var isMissionControlActive: Bool {
        switch state.withLock(\.missionControl) {
        case (let active?, _)?: return active
        case nil: return exposeShieldVisible
        case (nil, let revision)?:
            let active = exposeShieldVisible
            return state.withLock { held in
                held.missionControl =
                    switch held.missionControl {
                    case (nil, revision)?: (active, revision)
                    default: held.missionControl
                    }
                return held.missionControl?.active
            } ?? exposeShieldVisible
        }
    }

    private var exposeShieldVisible: Bool { (try? withQueryConnection(transport.isExposeShieldVisible)) ?? false }

    var stageManagerWindows: [CGRect] { (try? withQueryConnection(transport.stageManagerWindows)) ?? [] }

    func recordNotificationState(_ event: WindowServerEvent, from observer: UUID? = nil) {
        switch event {
        case .window(let id, .destroyed):
            spaceMembershipChanges.withLock { $0[id] = nil }
            frameWriter.invalidate(windowID: id)
        default: ()
        }
        state.withLock { held in
            switch event {
            case _ where observer.map({ held.subscribers[$0]?.continuation == nil }) == true: return
            case .missionControlChanged(let active): held.missionControl?.active = active
            case .window(_, .created), .window(_, .destroyed), .window(_, .shown), .window(_, .hidden), .activeSpaceChanged, .frontmostApplicationChanged: held.missionControl?.active = nil
            case .window, .application, .secureInputChanged: return
            }
            held.missionControlRevision += 1
            held.missionControl?.revision = held.missionControlRevision
        }
    }

    // --- [EVENTS]

    package func authenticateEvent(_ event: CGEvent, pid: pid_t, version: UInt32) -> Bool { transport.authenticateEvent(event, pid, version) }

    public func post(_ event: CGEvent, to pid: pid_t) { transport.postEvent(event, pid) }

    public func holdsHardwareButton(_ button: CGMouseButton) -> Bool { transport.hardwareButtonHeld(button) }

    package static func setEventWindowLocation(_ event: CGEvent, _ location: CGPoint) { _ = SLEventSetWindowLocation?(event, location) }
}
