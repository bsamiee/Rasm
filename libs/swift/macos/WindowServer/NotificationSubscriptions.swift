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
        let onDestroyed: @Sendable (CGWindowID) -> Void
        var windows: Set<CGWindowID>?
        var stop: (@Sendable () -> WindowServerError?)?

        func send(_ event: WindowServerEvent) {
            switch event {
            case .window(let id, .destroyed): onDestroyed(id)
            default: ()
            }
            events.yield(event)
        }

        func finish(throwing failure: WindowServerError? = nil) {
            events.onTermination = nil
            events.finish(throwing: WindowServerError([failure, stop?()]))
        }
    }

    private struct State: Sendable {
        var subscribers: [UUID: Subscriber]? = [:] { didSet { recordMissionControl(observesMissionControl ? missionControl.isActive : nil) } }
        var submitted: Set<CGWindowID>? = []
        private(set) var missionControl: (isActive: Bool?, revision: Int) = (nil, 0)

        private var observesMissionControl: Bool { subscribers?.values.contains { $0.stop != nil && $0.windows != nil && $0.observesMissionControl } == true }

        mutating func watch(adding windows: Set<CGWindowID>, replacing id: UUID?) throws(WindowServerError) -> Set<CGWindowID>? {
            try WindowServerError.require(id.map { subscribers?[$0]?.windows != nil } ?? true, .notOpen)
            let wanted = subscribers.map { held in windows.union(held.lazy.compactMap { $0.key == id ? nil : $0.value.windows }.joined()) }
            let change = wanted == submitted ? nil : wanted
            submitted = change == nil ? submitted : nil
            return change
        }

        mutating func delivery(of event: WindowServerEvent, to id: UUID) -> Subscriber? {
            let subscriber = subscribers?[id]
            switch event {
            case _ where subscriber?.windows == nil: return nil
            case .window(_, .created), .window(_, .shown), .activeSpaceChanged, .frontmostApplicationChanged: recordMissionControl(nil)
            case .window(let window, _) where subscriber?.windows?.contains(window) != true: return nil
            case .window(_, .destroyed), .window(_, .hidden): recordMissionControl(nil)
            case .missionControlChanged(let active): recordMissionControl(observesMissionControl ? active : nil)
            case .window, .application, .secureInputChanged: break
            }
            return subscriber
        }

        private mutating func recordMissionControl(_ active: Bool?) { missionControl = (subscribers == nil ? false : active, missionControl.revision + 1) }

        mutating func admit(missionControl isActive: Bool, readAt revision: Int) -> Bool {
            missionControl.isActive = missionControl.isActive ?? (observesMissionControl && missionControl.revision == revision ? isActive : nil)
            return missionControl.isActive ?? isActive
        }
    }

    private let transport: ServerTransport
    private let connection: OwnedConnection
    private let thread: DedicatedRunLoopThread
    private let query: OwnedConnection
    private let state = Mutex(State())

    init(transport: ServerTransport, query: OwnedConnection, thread: DedicatedRunLoopThread) throws(WindowServerError) {
        (self.transport, self.query, self.thread) = (transport, query, thread)
        connection = try thread.run { () throws(WindowServerError) in try OwnedConnection(transport) }
    }

    deinit { close() }

    private var isExposeShieldVisible: Bool { (try? query.access(transport.isExposeShieldVisible)) ?? false }

    var isMissionControlActive: Bool {
        let known = state.withLock(\.missionControl)
        return known.isActive ?? state.withLock { [isExposeShieldVisible] held in held.admit(missionControl: isExposeShieldVisible, readAt: known.revision) }
    }

    // --- [SUBSCRIPTION]

    func subscribe(
        to kinds: Set<WindowServerNotification>, windows: Set<CGWindowID>, onDestroyed: @escaping @Sendable (CGWindowID) -> Void
    ) throws(WindowServerError) -> (id: UUID, events: ThrowingStream<WindowServerEvent, WindowServerError>) {
        try thread.run { [self] () throws(WindowServerError) in
            let handle = try WindowServerError.require(connection.handle, or: .notOpen)
            defer { extendLifetime(handle) }
            let id = UUID()
            let (stream, events) = ThrowingStream<WindowServerEvent, WindowServerError>.makeStream()
            let subscriber = Subscriber(events: events, observesMissionControl: kinds.contains(.missionControlStateChanged), onDestroyed: onDestroyed, windows: windows)
            try state.withLock { held throws(WindowServerError) in
                try WindowServerError.require(held.subscribers != nil, .notOpen)
                held.subscribers?[id] = subscriber
            }
            let registration = Result { () throws(WindowServerError) in
                try transport.subscribeNotifications(kinds, handle.id, { [weak self] in self?.deliver(to: id) }, { [weak self] event in self?.deliver(event, to: id) })
            }
            do throws(WindowServerError) {
                let stop = try registration.get()
                try submitWatch(on: handle.id)
                try state.withLock { held throws(WindowServerError) in
                    try WindowServerError.require(held.subscribers?[id] != nil, .notOpen)
                    held.subscribers?[id]?.stop = stop
                }
                events.onTermination = { [weak self] _ in self?.retire(id) }
                return (id, stream)
            } catch {
                state.withLock { $0.subscribers?[id] = nil }
                let cleanup = registration.success.map { stop in
                    let restored = WindowServerError.failure { () throws(WindowServerError) in try submitWatch(on: handle.id) }
                    return error.adding([restored, stop()])
                }
                throw cleanup ?? error
            }
        }
    }

    func watch(_ windows: Set<CGWindowID>, for id: UUID) throws(WindowServerError) {
        let changes = watchedWindows(of: id) == windows ? nil : thread
        try changes?.run { [self] () throws(WindowServerError) in
            let handle = try WindowServerError.require(connection.handle, or: .notOpen)
            defer { extendLifetime(handle) }
            try submitWatch(on: handle.id, adding: windows, replacing: id)
        }
    }

    func watchedWindows(of id: UUID) -> Set<CGWindowID>? { state.withLock { held in held.submitted == nil ? nil : held.subscribers?[id]?.windows } }

    private func submitWatch(on connection: Int32, adding windows: Set<CGWindowID> = [], replacing id: UUID? = nil) throws(WindowServerError) {
        let wanted = try state.withLock { held throws(WindowServerError) in try held.watch(adding: windows, replacing: id) }
        switch wanted {
        case let request?: try transport.requestWindowNotifications(request.sorted(), connection)
        case nil where id == nil: return
        case nil: break
        }
        try state.withLock { held throws(WindowServerError) in
            switch id {
            case let id?:
                try WindowServerError.require(held.subscribers?[id]?.windows != nil, .notOpen)
                held.subscribers?[id]?.windows = windows
            case nil: break
            }
            held.submitted = held.submitted ?? wanted
        }
    }

    private func deliver(_ event: WindowServerEvent? = nil, to id: UUID) {
        thread.perform { [weak self] in
            switch self {
            case let source? where event != nil || source.state.withLock({ $0.subscribers?[id]?.windows != nil }):
                let delivery = event ?? .missionControlChanged(active: source.isExposeShieldVisible)
                source.state.withLock { $0.delivery(of: delivery, to: id) }?.send(delivery)
            default: break
            }
        }
    }

    // --- [RETIREMENT]

    private func retire(_ id: UUID) {
        state.withLock { $0.subscribers?[id]?.windows = nil }
        thread.perform { [self] in finish(id) }
    }

    func cancel(_ id: UUID) { thread.run { [self] in finish(id) } }

    private func finish(_ id: UUID) {
        let handle = connection.handle
        defer { extendLifetime(handle) }
        let subscriber = state.withLock { $0.subscribers?.removeValue(forKey: id) }
        subscriber?.finish(throwing: WindowServerError.failure { () throws(WindowServerError) in try submitWatch(on: WindowServerError.require(handle?.id, or: .notOpen)) })
    }

    @discardableResult func close() -> Deferred<Void, Never> {
        switch state.withLock({ $0.subscribers.take() }) {
        case nil: break
        case let ended?:
            thread.perform { [connection] in
                ended.values.forEach { $0.finish() }
                connection.close()
            }
        }
        return connection.released
    }
}
