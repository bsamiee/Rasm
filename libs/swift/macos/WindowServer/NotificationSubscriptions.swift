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

        func send(_ event: WindowServerEvent) {
            switch event {
            case .window(let id, .destroyed): onDestroyed(id)
            default: ()
            }
            events.yield(event)
        }

        @discardableResult func finish(throwing failure: WindowServerError? = nil) -> WindowServerError? {
            let outcome = WindowServerError([failure, stop()])
            events.onTermination = nil
            events.finish(throwing: outcome)
            return outcome
        }
    }

    private struct State: Sendable {
        var subscribers: [UUID: Subscriber]? = [:] { didSet { missionControl = (observesMissionControl ? missionControl.isActive : nil, missionControl.revision + 1) } }
        var retiring: [UUID: Subscriber] = [:]
        var submitted: Set<CGWindowID>? = []
        private(set) var missionControl: (isActive: Bool?, revision: Int) = (nil, 0)

        private var observesMissionControl: Bool { subscribers?.values.contains(where: \.observesMissionControl) == true }

        mutating func watch(adding windows: Set<CGWindowID>, replacing id: UUID?) -> Set<CGWindowID>? {
            let wanted = subscribers.map { held in windows.union(held.lazy.filter { $0.key != id }.flatMap(\.value.windows)) }
            let next = wanted == submitted ? nil : wanted
            submitted = next == nil ? submitted : nil
            return next
        }

        mutating func delivery(of event: WindowServerEvent, to id: UUID) -> Subscriber? {
            let subscriber = subscribers?[id].flatMap { subscriber in event.isAwaited(watching: subscriber.windows) ? subscriber : nil }
            missionControl = subscriber.flatMap { _ in event.missionControlEvidence }.map { isActive in (isActive, missionControl.revision + 1) } ?? missionControl
            return subscriber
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

    var connectionID: Int32? { connection.id }

    var isMissionControlActive: Bool {
        let known = state.withLock(\.missionControl)
        return known.isActive ?? state.withLock { [isActive = readMissionControl()] held in held.admit(missionControl: isActive, readAt: known.revision) }
    }

    // --- [SUBSCRIPTION]

    func subscribe(
        to kinds: Set<WindowServerNotification>, windows: Set<CGWindowID>, onDestroyed: @escaping @Sendable (CGWindowID) -> Void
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
            events.onTermination = { [weak self] _ in self?.retire(id) }
            return (id, stream)
        }
    }

    func watch(_ windows: Set<CGWindowID>, for id: UUID) throws(WindowServerError) {
        let changes = watchedWindows(of: id) == windows ? nil : thread.runLoop
        try changes?.run { [self] () throws(WindowServerError) in
            try state.withLock { held throws(WindowServerError) in try WindowServerError.require(held.subscribers?[id] != nil, .notOpen) }
            try submitWatch(adding: windows, replacing: id)
            try state.withLock { held throws(WindowServerError) in
                try WindowServerError.require(held.subscribers?[id] != nil, .notOpen)
                held.subscribers?[id]?.windows = windows
            }
        }
    }

    func watchedWindows(of id: UUID) -> Set<CGWindowID>? { state.withLock { held in held.submitted.flatMap { _ in held.subscribers?[id]?.windows } } }

    private func submitWatch(adding windows: Set<CGWindowID> = [], replacing id: UUID? = nil) throws(WindowServerError) {
        let watch = state.withLock { $0.watch(adding: windows, replacing: id) }
        try watch.map { wanted throws(WindowServerError) in
            try connection.access { id throws(WindowServerError) in try transport.requestWindowNotifications(wanted.sorted(), id) }
            state.withLock { $0.submitted = wanted }
        }
    }

    private func deliver(to id: UUID, _ event: @escaping @Sendable () -> WindowServerEvent) {
        thread.runLoop.perform { [weak self] in
            let isLive = self?.state.withLock { $0.subscribers?[id] != nil } == true
            let decoded = isLive ? event() : nil
            decoded.map { event in self?.state.withLock { $0.delivery(of: event, to: id) }?.send(event) }
        }
    }

    // --- [RETIREMENT]

    private func retire(_ id: UUID) {
        state.withLock { held in held.retiring[id] = held.subscribers?.removeValue(forKey: id) ?? held.retiring[id] }
        thread.runLoop.perform { [self] in finish(state.withLock { $0.retiring.removeValue(forKey: id) }) }
    }

    func cancel(_ id: UUID) { thread.runLoop.run { [self] in finish(state.withLock { $0.subscribers?.removeValue(forKey: id) }) } }

    func close() {
        let ended = state.withLock { held in Array((held.subscribers.take() ?? [:]).values) + exchange(&held.retiring, with: [:]).values }
        thread.runLoop.run { [connection] in
            ended.forEach { $0.finish() }
            connection.close()
        }
    }

    private func finish(_ subscriber: Subscriber?) { subscriber?.finish(throwing: WindowServerError.failure { () throws(WindowServerError) in try submitWatch() }) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowServerEvent {
    fileprivate var missionControlEvidence: Bool?? {
        switch self {
        case .missionControlChanged(let isActive): .some(isActive)
        case .window(_, .created), .window(_, .destroyed), .window(_, .shown), .window(_, .hidden), .activeSpaceChanged, .frontmostApplicationChanged: .some(nil)
        case .window, .application, .secureInputChanged: nil
        }
    }

    fileprivate func isAwaited(watching windows: Set<CGWindowID>) -> Bool {
        switch self {
        case .window(_, .created), .window(_, .shown): true
        case .window(let id, _): windows.contains(id)
        case .application, .frontmostApplicationChanged, .activeSpaceChanged, .missionControlChanged, .secureInputChanged: true
        }
    }
}
