private import AsyncAlgorithms
internal import Concurrency
public import CoreHID
private import DequeModule
private import Encoding
public import Foundation
private import MemberwiseInit
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public final class HIDConnection: Identifiable, Sendable {
    public enum Access<Prepared: Sendable>: Sendable {
        case observing(@Sendable (Descriptor, [Element]) throws(DeviceError) -> (selection: Selection, prepared: Prepared))
        case seized(@Sendable (Descriptor, [Element]) throws(DeviceError) -> (selection: Selection, prepared: Prepared))
    }

    @MemberwiseInit(.public) public struct Selection: Sendable {
        public let capacity: Int
        @Init(default: []) public let reportIDs: [ClosedRange<HIDReportID>]
        @Init(default: []) public let elements: [Element.ID]
        @Init(default: false) public let unnumbered: Bool

        func contains(_ id: HIDReportID?) -> Bool { id.map { id in reportIDs.contains { $0.contains(id) } } ?? unnumbered }

        fileprivate func resolved(for client: Client, isCollection: Bool) throws(DeviceError) -> Self {
            try DeviceError.require(isCollection ? elements.isEmpty : !unnumbered, .unsupportedRoute)
            try DeviceError.require(reportIDs.allSatisfy { $0.lowerBound.rawValue > 0 }, .unsupportedReport)
            let isKnown = Set(elements).isSubset(of: client.elements.filter { $0.type == .input }.map(\.id))
            let selected = client.descriptor.inputIDs.filter(contains)
            try DeviceError.require(capacity > 0 && capacity <= Int.max / MemoryLayout<Event>.stride && isKnown && !(selected.isEmpty && elements.isEmpty), .unsupportedReport)
            return Self(capacity: capacity, reportIDs: selected.compactMap(\.self).sorted().map { $0...$0 }, elements: elements, unnumbered: selected.contains(nil))
        }
    }

    @MemberwiseInit(.internal) struct Client: Sendable {
        let descriptor: Descriptor
        @Init(default: []) let elements: [Element]
        let transport: Transport
        let seize: @Sendable (@Sendable () throws(DeviceError) -> Void) async throws(DeviceError) -> Void
        let monitor: @Sendable (Selection?, @Sendable () throws(DeviceError) -> Void) async throws(DeviceError) -> Void
        let close: @Sendable () async throws(DeviceError) -> Void
    }

    struct State: Sendable {
        var descriptor = Descriptor(bytes: Data())
        var elements: [Element] = [] { didSet { elementsByID = Dictionary(uniqueKeysWithValues: elements.map { ($0.id, $0) }) } }
        private(set) var elementsByID: [Element.ID: Element] = [:]
        var transport: Transport?
        var close: (@Sendable () async throws(DeviceError) -> Void)?
        var presence: HIDDiscovery.Presence?
        var opening: Task<Void, Never>?
        var stopped: DeviceError?
        var interruption: DeviceError?
        var suspended: DeviceError?
        var endpoint: Target
        var session: (any Session)?
        var claims = HIDPP.Claims()
        var capture = Capture()
        var lastWrite: Write?

        func accepts(_ target: Target) -> Bool { target == endpoint || session?.accepts(target) == true }
        func observes(_ id: UInt8) -> Bool { stopped == nil && capture.observes(id) }
    }

    public let id = Tagged<HIDConnection, UUID>(UUID())
    public let attachment: HIDDiscovery.Attachment
    let watch: HIDDiscovery.Watch
    let state: Mutex<State>
    let queue: RequestQueue
    private let closed = Deferred<Void, DeviceError>()

    fileprivate init(_ attachment: HIDDiscovery.Attachment, watch: HIDDiscovery.Watch) {
        (self.attachment, self.watch, queue) = (attachment, watch, RequestQueue(watch))
        state = Mutex(State(endpoint: Target(endpoint: id)))
    }

    public var descriptor: Descriptor { state.withLock(\.descriptor) }
    public var elements: [Element] { state.withLock(\.elements) }
    public var lastAccessChange: Event? { state.withLock(\.capture.lastAccessChange) }
    public var target: Target { state.withLock(\.endpoint) }
    package var acceptsInput: Bool { (try? confirm()) != nil && state.withLock { $0.capture.selection != nil } }

    fileprivate var draining: DeviceError { .closePending { [closed] () async throws(DeviceError) in try await closed.value() } }

    func confirm() throws(DeviceError) {
        try watch.registry.state.withLock { registry throws(DeviceError) in
            try registry.admit(attachment.key)
            _ = try watch.presence(of: attachment)
            try state.withLock { $0.stopped ?? $0.suspended }?.raise()
        }
    }

    // --- [ACQUISITION]

    fileprivate func acquire<Prepared: Sendable>(_ presence: HIDDiscovery.Presence, _ access: Access<Prepared>?, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Prepared? {
        let ready = Deferred<Prepared?, DeviceError>()
        try state.withLock { state throws(DeviceError) in
            try state.stopped?.raise()
            state.presence = presence
            state.opening = Task {
                let outcome = await Result { () async throws(DeviceError) in
                    let prepared = try await prepare(presence, access, until: deadline)
                    try admit(until: deadline)
                    return prepared
                }
                self.state.withLock { $0.opening = nil }
                ready.resolve(with: outcome)
            }
        }
        return try await queue.bounded(ready, until: deadline) { () throws(DeviceError) in try admit(until: deadline) }
    }

    private func admit(until deadline: ContinuousClock.Instant) throws(DeviceError) {
        try confirm()
        try DeviceError.require(watch.now() < deadline, .deadline)
    }

    private func prepare<Prepared: Sendable>(_ presence: HIDDiscovery.Presence, _ access: Access<Prepared>?, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> Prepared? {
        let admit: @Sendable () throws(DeviceError) -> Void = { () throws(DeviceError) in try self.admit(until: deadline) }
        let seizes = if case .seized = access { true } else { false }
        try DeviceError.require(!seizes || !attachment.key.isCollection, .unsupportedRoute)
        try admit()
        let client = try await presence.open(self)
        state.withLock { state in
            (state.descriptor, state.elements, state.transport, state.close) = (client.descriptor, client.elements, client.transport, client.close)
            state.session = Self.session(for: client.descriptor)
        }
        try admit()
        switch access {
        case .observing(let select), .seized(let select):
            let chosen = try select(client.descriptor, client.elements)
            let selection = try chosen.selection.resolved(for: client, isCollection: attachment.key.isCollection)
            let buffer = Deque<Event>(minimumCapacity: selection.capacity)
            try state.withLock { state throws(DeviceError) in
                try state.stopped?.raise()
                (state.capture.selection, state.capture.buffer) = (selection, buffer)
            }
            let seize = seizes ? client.seize : nil
            try await seize?(admit)
            try await client.monitor(selection, admit)
            return chosen.prepared
        case nil:
            try await client.monitor(nil, admit)
            return nil
        }
    }

    // --- [RELEASE]

    func removed() { watch.remove(deviceID: attachment.key.deviceID, object: attachment.key.object, by: self) }

    func stop(_ cause: DeviceError?, closing: Bool = false) {
        let now = watch.now()
        state.withLock { stop(&$0, cause, closing: closing, at: now) }()
    }

    func stop(_ state: inout State, _ cause: DeviceError?, closing: Bool = false, at now: ContinuousClock.Instant) -> @Sendable () -> Void {
        let (reason, prior) = (cause ?? .closed, state.stopped)
        let (buffer, signal, opening) = (Swift.exchange(&state.capture.buffer, with: []), state.capture.signal.take(), state.opening)
        let restoration = state.claims.release(nil, error: cause, closing: closing, now: now)
        state.interruption = prior == nil ? cause : state.interruption
        state.stopped = prior ?? reason
        return { [self] in
            queue.fail(reason) { cause != nil && prior != nil || !$0.restoring }
            signal?.resolve()
            extendLifetime(buffer)
            opening?.cancel()
            restore([restoration])
            switch prior {
            case nil: Task { await release() }
            case .some: ()
            }
        }
    }

    func restore(_ cleanups: [HIDPP.Claims.Cleanup?]) { cleanups.compactMap(\.self).forEach { cleanup in _ = Task { await restore(cleanup) } } }

    private func release() async {
        await state.withLock(\.opening)?.value
        await state.withLock { $0.claims.restorations }.async.forEach { _ = await $0.wait() }
        await queue.drain()
        let lastWrite = state.withLock(\.lastWrite)
        let refusal = await Result { () async throws(DeviceError) -> Void in
            let (close, transport) = state.withLock { ($0.close.take(), $0.transport.take()) }
            defer { extendLifetime(transport) }
            try await close?()
        }.mapError { cause in lastWrite.map { .cleanup(lastWrite: $0, cause: cause) } ?? cause }
        let manager = state.withLock { $0.presence.take() }
        extendLifetime(manager)
        watch.registry.state.withLock { $0.openings[attachment.key.service] = nil }
        let failure = DeviceError([state.withLock { $0.claims.transfer() }, refusal.failure])
        closed.resolve(with: failure.map(Result.failure) ?? .success(()))
    }

    fileprivate func finish(within interval: Duration) async throws(DeviceError) {
        stop(nil, closing: true)
        let (interruption, isOpening) = state.withLock { ($0.interruption.take(), $0.opening != nil) }
        let (pending, limit) = (draining, watch.now().advanced(by: interval))
        let ending =
            isOpening
            ? nil
            : await DeviceError.failure { () async throws(DeviceError) in
                try DeviceError.require(!queue.isStalled, pending)
                try await Task.race({ [closed] () async throws(DeviceError) in try await closed.value() }, against: { [watch] in (try? await watch.sleep(limit)).map { .failure(pending) } })
            }
        let unclaimed = closed.isResolved ? state.withLock { $0.claims.transfer() } : nil
        try DeviceError([interruption, unclaimed, ending])?.raise()
    }

    fileprivate func acknowledge(_ error: DeviceError) { state.withLock { $0.interruption = $0.interruption == error ? nil : $0.interruption } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDDiscovery {
    public func withConnection<Value: Sendable>(
        to attachment: Attachment, until deadline: ContinuousClock.Instant, _ body: @Sendable (HIDConnection) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try await connected(to: attachment, access: Optional<HIDConnection.Access<Void>>.none, until: deadline) { connection, _ async throws(DeviceError) in try await body(connection) }
    }

    public func withConnection<Prepared: Sendable, Value: Sendable>(
        to attachment: Attachment, access: HIDConnection.Access<Prepared>, until deadline: ContinuousClock.Instant, _ body: @Sendable (HIDConnection, Prepared) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try await connected(to: attachment, access: access, until: deadline) { connection, prepared async throws(DeviceError) in try await body(connection, DeviceError.require(prepared, or: .closed))
        }
    }

    private func connected<Prepared: Sendable, Value: Sendable>(
        to attachment: Attachment, access: HIDConnection.Access<Prepared>?, until deadline: ContinuousClock.Instant, _ body: @Sendable (HIDConnection, Prepared?) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        let interval = watch.now().duration(to: deadline)
        try DeviceError.checkCancellation()
        try DeviceError.require(interval > .zero, .deadline)
        let (presence, connection) = (try watch.presence(of: attachment), HIDConnection(attachment, watch: watch))
        let service = attachment.key.service
        try watch.registry.state.withLock { registry throws(DeviceError) in
            let holder = registry.openings[service]
            try registry.admit(service)
            try holder.map { $0.state.withLock(\.stopped) == nil ? DeviceError.busy : $0.draining }?.raise()
            registry.openings[service] = connection
        }
        return try await DeviceError.withCleanup { () async throws(DeviceError) in
            do throws(DeviceError) {
                return try await withTaskCancellationHandler { () async throws(DeviceError) in
                    try await body(connection, connection.acquire(presence, access, until: deadline))
                } onCancel: {
                    connection.stop(.cancelled)
                }
            } catch {
                connection.acknowledge(error.stage)
                throw error
            }
        } cleanup: { () async throws(DeviceError) in
            try await connection.finish(within: interval)
        }
    }
}
