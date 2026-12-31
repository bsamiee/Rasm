internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class NotificationSubscriptions: Sendable {
    private struct Subscriber: Sendable {
        let events: ThrowingStream<WindowServerEvent, WindowServerError>.Continuation
        let observesMissionControl: Bool
        let stop: @Sendable () -> WindowServerError?
        let onDestroyed: @Sendable (CGWindowID) -> Void
        var windows: Set<CGWindowID>

        @discardableResult func finish(throwing failure: WindowServerError? = nil) -> WindowServerError? {
            let outcome = WindowServerError([failure, stop()])
            events.onTermination = nil
            events.finish(throwing: outcome)
            return outcome
        }
    }

    private struct Delivery: Sendable {
        let event: WindowServerEvent
        let events: ThrowingStream<WindowServerEvent, WindowServerError>.Continuation
        let retireWindow: (@Sendable () -> Void)?

        init(_ event: WindowServerEvent, to subscriber: Subscriber) {
            (self.event, events) = (event, subscriber.events)
            let onDestroyed = subscriber.onDestroyed
            retireWindow = event.destroyedWindow.map { id -> @Sendable () -> Void in { onDestroyed(id) } }
        }

        func send() {
            retireWindow?()
            events.yield(event)
        }
    }

    private struct Watch: Sendable {
        let windows: Set<CGWindowID>

        func submit(through transport: ServerTransport, on connection: OwnedConnection) throws(WindowServerError) {
            try connection.access { id throws(WindowServerError) in try transport.requestWindowNotifications(windows.sorted(), id) }
        }
    }

    private struct State: Sendable {
        var subscribers: [UUID: Subscriber]? = [:] {
            didSet { missionControl = (observesMissionControl ? missionControl.isActive : nil, missionControl.revision + 1) }
        }
        var submitted: Set<CGWindowID>? = []
        private(set) var missionControl: (isActive: Bool?, revision: Int) = (nil, 0)

        private var observesMissionControl: Bool { subscribers?.values.contains(where: \.observesMissionControl) == true }

        mutating func watch(adding windows: Set<CGWindowID>, replacing id: UUID?) -> Watch? {
            let wanted = subscribers.map { held in held.lazy.filter { $0.key != id }.reduce(windows) { joint, entry in joint.union(entry.value.windows) } }
            let next = wanted == submitted ? nil : wanted.map(Watch.init)
            submitted = next == nil ? submitted : nil
            return next
        }

        mutating func delivery(of event: WindowServerEvent, to id: UUID) -> Delivery? {
            let subscriber = subscribers?[id].flatMap { subscriber in event.isAwaited(watching: subscriber.windows) ? subscriber : nil }
            missionControl = subscriber.flatMap { _ in event.missionControlEvidence }.map { isActive in (isActive, missionControl.revision + 1) } ?? missionControl
            return subscriber.map { Delivery(event, to: $0) }
        }

        mutating func admit(missionControl isActive: Bool, readAt revision: Int) -> Bool {
            missionControl.isActive = missionControl.isActive ?? (observesMissionControl && missionControl.revision == revision ? isActive : nil)
            return missionControl.isActive ?? isActive
        }
    }

    private let transport: ServerTransport
    private let connection: OwnedConnection
    private let thread: DedicatedRunLoopThread
    private let readMissionControl: @Sendable () -> Bool
    private let state = Mutex(State())

    init(transport: ServerTransport, connection: OwnedConnection, thread: DedicatedRunLoopThread, readMissionControl: @escaping @Sendable () -> Bool) {
        (self.transport, self.connection, self.thread, self.readMissionControl) = (transport, connection, thread, readMissionControl)
    }

    // --- [SUBSCRIPTION]

    func subscribe(
        to kinds: Set<WindowServerNotification>, windows: Set<CGWindowID>, onDestroyed: @escaping @Sendable (CGWindowID) -> Void, onTermination: @escaping @Sendable (UUID) -> Void
    ) throws(WindowServerError) -> (id: UUID, events: ThrowingStream<WindowServerEvent, WindowServerError>) {
        try thread.runLoop.run { [self] () throws(WindowServerError) in
            let id = UUID()
            let (stream, events) = ThrowingStream<WindowServerEvent, WindowServerError>.makeStream()
            let stop = try connection.access { connection throws(WindowServerError) in
                try transport.subscribeNotifications(
                    kinds, connection, { [weak self] in self?.deliver(to: id) { [weak self] in .missionControlChanged(active: self?.readMissionControl() == true) } },
                    { [weak self] event in self?.deliver(to: id) { event } })
            }
            let subscriber = Subscriber(events: events, observesMissionControl: kinds.contains(.missionControlStateChanged), stop: stop, onDestroyed: onDestroyed, windows: windows)
            do throws(WindowServerError) {
                try submitWatch(adding: windows)
                try state.withLock { held throws(WindowServerError) in
                    try WindowServerError.require(held.subscribers != nil, .notOpen)
                    held.subscribers?[id] = subscriber
                }
            } catch {
                let restored = WindowServerError.failure { () throws(WindowServerError) in try submitWatch() }
                throw subscriber.finish(throwing: error.adding([restored])) ?? error
            }
            events.onTermination = { _ in onTermination(id) }
            return (id, stream)
        }
    }

    func watch(_ windows: Set<CGWindowID>, for id: UUID) throws(WindowServerError) {
        try thread.runLoop.run { [self] () throws(WindowServerError) in
            try state.withLock { held throws(WindowServerError) in try WindowServerError.require(held.subscribers?[id] != nil, .notOpen) }
            try submitWatch(adding: windows, replacing: id)
            state.withLock { $0.subscribers?[id]?.windows = windows }
        }
    }

    func watchedWindows(of id: UUID) -> Set<CGWindowID>? { state.withLock { held in held.submitted.flatMap { _ in held.subscribers?[id]?.windows } } }

    private func submitWatch(adding windows: Set<CGWindowID> = [], replacing id: UUID? = nil) throws(WindowServerError) {
        let watch = state.withLock { $0.watch(adding: windows, replacing: id) }
        try watch?.submit(through: transport, on: connection)
        state.withLock { $0.submitted = watch?.windows ?? $0.submitted }
    }

    // --- [DELIVERY]

    private func deliver(to id: UUID, _ event: @escaping @Sendable () -> WindowServerEvent) {
        thread.runLoop.perform { [weak self] in
            let isLive = self?.state.withLock { $0.subscribers?[id] != nil } == true
            let decoded = isLive ? event() : nil
            decoded.flatMap { event in self?.state.withLock { $0.delivery(of: event, to: id) } }?.send()
        }
    }

    // --- [MISSION_CONTROL]

    var isMissionControlActive: Bool {
        let known = state.withLock(\.missionControl)
        return known.isActive ?? state.withLock { [isActive = readMissionControl()] held in held.admit(missionControl: isActive, readAt: known.revision) }
    }

    // --- [RETIREMENT]

    func retire(_ id: UUID) {
        let subscriber = state.withLock { $0.subscribers?.removeValue(forKey: id) }
        thread.runLoop.perform { [self] in finish(subscriber) }
    }

    func cancel(_ id: UUID) { thread.runLoop.run { [self] in finish(state.withLock { $0.subscribers?.removeValue(forKey: id) }) } }

    private func finish(_ subscriber: Subscriber?) {
        subscriber?.finish(throwing: WindowServerError.failure { () throws(WindowServerError) in try submitWatch() })
    }

    func close() {
        let ended = state.withLock { $0.subscribers.take() }
        thread.runLoop.run { [connection] in
            ended?.values.forEach { $0.finish() }
            connection.close()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowServerEvent {
    fileprivate func isAwaited(watching windows: Set<CGWindowID>) -> Bool {
        switch self {
        case .window(_, .created), .window(_, .shown): true
        case .window(let id, _): windows.contains(id)
        case .application, .frontmostApplicationChanged, .activeSpaceChanged, .missionControlChanged, .secureInputChanged: true
        }
    }

    fileprivate var destroyedWindow: CGWindowID? {
        switch self {
        case .window(let id, .destroyed): id
        case .window, .application, .frontmostApplicationChanged, .activeSpaceChanged, .missionControlChanged, .secureInputChanged: nil
        }
    }

    fileprivate var missionControlEvidence: Bool?? {
        switch self {
        case .missionControlChanged(let isActive): .some(isActive)
        case .window(_, .created), .window(_, .destroyed), .window(_, .shown), .window(_, .hidden), .activeSpaceChanged, .frontmostApplicationChanged: .some(nil)
        case .window, .application, .secureInputChanged: nil
        }
    }
}
