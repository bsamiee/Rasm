internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class NotificationSubscriptions: Sendable {
    private struct Subscriber: Sendable {
        let events: ThrowingStream<WindowServerEvent, WindowServerError>.Continuation
        let observesMissionControl: Bool
        let onDestroyed: @Sendable (CGWindowID) -> Void
        var windows: Set<CGWindowID>?
        var stop: (@Sendable () -> WindowServerError?)?

        func effects(of event: WindowServerEvent) -> [@Sendable () -> Void] {
            let send: @Sendable () -> Void = { [events] in events.yield(event) }
            return switch event {
            case .window(let window, .destroyed) where windows?.contains(window) == true: [{ [onDestroyed] in onDestroyed(window) }, send]
            case .window(_, .created), .window(_, .shown), .application, .frontmostApplicationChanged, .activeSpaceChanged, .missionControlChanged, .secureInputChanged: windows == nil ? [] : [send]
            case .window(let window, _): windows?.contains(window) == true ? [send] : []
            }
        }

        func finish(throwing failure: WindowServerError? = nil) {
            events.onTermination = nil
            events.finish(throwing: WindowServerError([failure, stop?()]))
        }
    }

    private struct MissionControl: Sendable {
        var isActive: Bool?
        var revision = 0

        func recording(_ isActive: Bool?) -> Self { Self(isActive: isActive, revision: revision + 1) }

        func after(_ event: WindowServerEvent, isObserved: Bool) -> Self {
            switch event {
            case .missionControlChanged(let active): recording(isObserved ? active : nil)
            case .window(_, .created), .window(_, .destroyed), .window(_, .shown), .window(_, .hidden), .activeSpaceChanged, .frontmostApplicationChanged: recording(nil)
            case .window, .application, .secureInputChanged: self
            }
        }
    }

    private struct State: Sendable {
        var subscribers: [UUID: Subscriber]? = [:] { didSet { missionControl = missionControl.recording(subscribers == nil ? false : observesMissionControl ? missionControl.isActive : nil) } }
        private(set) var submitted: Set<CGWindowID>? = []
        private(set) var missionControl = MissionControl()

        private var observesMissionControl: Bool { subscribers?.values.contains { $0.stop != nil && $0.windows != nil && $0.observesMissionControl } == true }

        private func requireHeld(_ changes: [UUID: Set<CGWindowID>]) throws(WindowServerError) {
            try WindowServerError.require(changes.keys.allSatisfy { id in subscribers?[id]?.windows != nil }, .notOpen)
        }

        mutating func requests(for changes: [UUID: Set<CGWindowID>]) throws(WindowServerError) -> [Set<CGWindowID>] {
            try requireHeld(changes)
            let wanted = subscribers.map { held in Set(held.compactMapValues(\.windows).merging(changes) { _, next in next }.values.joined()) } ?? submitted
            let requests = [wanted].compactMap { windows in windows == submitted ? nil : windows }
            submitted = requests.isEmpty ? submitted : nil
            return requests
        }

        mutating func settle(_ requests: [Set<CGWindowID>], for changes: [UUID: Set<CGWindowID>]) throws(WindowServerError) {
            try requireHeld(changes)
            changes.forEach { id, windows in subscribers?[id]?.windows = windows }
            submitted = submitted ?? requests.first
        }

        mutating func receive(_ event: WindowServerEvent, for id: UUID) -> [@Sendable () -> Void] {
            let effects = subscribers?[id]?.effects(of: event) ?? []
            missionControl = effects.isEmpty ? missionControl : missionControl.after(event, isObserved: observesMissionControl)
            return effects
        }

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
            let registration = Result { () throws(WindowServerError) in try transport.subscribeNotifications(kinds, handle.id) { [weak self] kind, event in self?.deliver(kind, event, to: id) } }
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
        try thread.run { [self] () throws(WindowServerError) in
            let handle = try WindowServerError.require(connection.handle, or: .notOpen)
            defer { extendLifetime(handle) }
            try submitWatch(on: handle.id, changing: [id: windows])
        }
    }

    func watchedWindows(of id: UUID) -> Set<CGWindowID>? { state.withLock { held in held.submitted == nil ? nil : held.subscribers?[id]?.windows } }

    private func submitWatch(on connection: Int32, changing changes: [UUID: Set<CGWindowID>] = [:]) throws(WindowServerError) {
        let requests = try state.withLock { held throws(WindowServerError) in try held.requests(for: changes) }
        try requests.forEach { windows throws(WindowServerError) in try transport.requestWindowNotifications(windows.sorted(), connection) }
        try state.withLock { held throws(WindowServerError) in try held.settle(requests, for: changes) }
    }

    private func deliver(_ kind: WindowServerNotification, _ event: WindowServerEvent?, to id: UUID) {
        thread.perform { [weak self] in self?.receive(kind, event, for: id).forEach { effect in effect() } }
    }

    private func receive(_ kind: WindowServerNotification, _ event: WindowServerEvent?, for id: UUID) -> [@Sendable () -> Void] {
        let readsMissionControl = kind == .missionControlStateChanged && state.withLock { held in held.subscribers?[id]?.windows != nil }
        let delivery = readsMissionControl ? .missionControlChanged(active: isExposeShieldVisible) : event
        return delivery.map { event in state.withLock { held in held.receive(event, for: id) } } ?? []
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
        let ended = state.withLock { held in held.subscribers.take() }
        thread.perform { [connection] in
            ended?.values.forEach { subscriber in subscriber.finish() }
            connection.close()
        }
        return connection.released
    }
}
