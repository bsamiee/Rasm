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
    package protocol VirtualDevice: Actor {
        nonisolated var deviceID: UInt64 { get }
        nonisolated func exclude() -> @Sendable () -> Void
        func activate(delegate: any HIDVirtualDeviceDelegate)
        func dispatchInputReport(data: Data, timestamp: SuspendingClock.Instant) async throws(any Error)
    }

    public struct Access<Prepared: Sendable>: Sendable {
        fileprivate let isSeized: Bool
        fileprivate let select: @Sendable (Descriptor, [Element]) throws(DeviceError) -> (selection: Selection, prepared: Prepared)

        public static func observing(_ select: @escaping @Sendable (Descriptor, [Element]) throws(DeviceError) -> (selection: Selection, prepared: Prepared)) -> Self {
            Self(isSeized: false, select: select)
        }

        public static func seized(_ select: @escaping @Sendable (Descriptor, [Element]) throws(DeviceError) -> (selection: Selection, prepared: Prepared)) -> Self {
            Self(isSeized: true, select: select)
        }
    }

    @MemberwiseInit(.public) public struct Selection: Sendable {
        @Init(default: 512) public let capacity: Int
        @Init(default: []) public let reportIDs: [ClosedRange<HIDReportID>]
        @Init(default: []) public let elements: [Element.ID]
        @Init(default: false) public let includesUnnumbered: Bool

        func contains(_ id: HIDReportID?) -> Bool { id.map { id in reportIDs.contains { $0.contains(id) } } ?? includesUnnumbered }

        fileprivate func resolved(for client: Client, isCollection: Bool) throws(DeviceError) -> Self {
            try DeviceError.require(isCollection ? elements.isEmpty : !includesUnnumbered, .unsupportedRoute)
            try DeviceError.require(reportIDs.allSatisfy { HIDReportID.allReports.contains($0.lowerBound) }, .unsupportedReport)
            let isKnown = elements.isEmpty || Set(elements).isSubset(of: client.elements.lazy.filter { $0.type == .input }.map(\.id))
            let selected = !elements.isEmpty || client.descriptor.inputIDs.contains(where: contains)
            try DeviceError.require(capacity > 0 && capacity <= Int.max / MemoryLayout<Event>.stride && isKnown && selected, .unsupportedReport)
            return self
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
        var capture = Capture()
        var lastWrite: Write?

        func accepts(_ target: Target) -> Bool { target == endpoint || session?.accepts(target) == true }
        func observes(_ id: UInt8) -> Bool { stopped == nil && capture.isClaimed && HIDReportID(rawValue: id).map { capture.selection?.contains($0) == true } == true }
    }

    public let id = Tagged<HIDConnection, UUID>(UUID())
    public let attachment: HIDDiscovery.Attachment
    let watch: HIDDiscovery.Watch
    let state: Mutex<State>
    let queue: RequestQueue
    let notices = Broadcast<Event>()
    let buffered = Atomic<Int>(0)
    let ordinal = Atomic<UInt64>(0)
    private let closed = Deferred<Void, DeviceError>()
    private let openingDeadline: ContinuousClock.Instant

    private init(_ attachment: HIDDiscovery.Attachment, watch: HIDDiscovery.Watch, until deadline: ContinuousClock.Instant) {
        (self.attachment, self.watch, queue, openingDeadline) = (attachment, watch, RequestQueue(watch), deadline)
        state = Mutex(State(endpoint: Target(endpoint: id)))
    }

    public var descriptor: Descriptor { state.withLock(\.descriptor) }
    public var elements: [Element] { state.withLock(\.elements) }
    public var lastAccessChange: Event? { state.withLock(\.capture.lastAccessChange) }
    public var target: Target { state.withLock(\.endpoint) }
    package var acceptsInput: Bool { DeviceError.failure(of: confirm) == nil && state.withLock { $0.capture.selection != nil } }

    func confirm() throws(DeviceError) {
        try watch.registry.state.withLock { registry throws(DeviceError) in
            try confirm(in: registry)
            try state.withLock { state throws(DeviceError) in
                try (state.stopped ?? state.suspended)?.raise()
                try DeviceError.checkCancellation()
                try DeviceError.require(state.opening == nil || watch.now() < openingDeadline, .deadline)
            }
        }
    }

    func confirm(in registry: borrowing HIDDiscovery.Registry.State) throws(DeviceError) {
        try registry.admit(attachment.key)
        try DeviceError.require(registry.openings[attachment.key.service] === self, .closed)
        _ = try watch.presence(of: attachment)
    }

    // --- [ACQUISITION]

    static func open<Prepared: Sendable, Value: Sendable>(
        _ attachment: HIDDiscovery.Attachment, in watch: HIDDiscovery.Watch, access: Access<Prepared>?, until deadline: ContinuousClock.Instant, fallsBackToMetadata: Bool = false,
        _ body: @Sendable (HIDConnection, Prepared?) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try DeviceError.checkCancellation()
        try DeviceError.require(watch.now() < deadline, .deadline)
        let connection = HIDConnection(attachment, watch: watch, until: deadline)
        let presence = try await connection.claim()
        return try await DeviceError.withCleanup { () async throws(DeviceError) in
            do throws(DeviceError) {
                return try await withTaskCancellationHandler { () async throws(DeviceError) in
                    try await body(connection, connection.acquire(presence, access, fallsBackToMetadata: fallsBackToMetadata))
                } onCancel: {
                    connection.stop(.cancelled)
                }
            } catch {
                connection.acknowledge(error)
                throw error
            }
        } cleanup: { () async throws(DeviceError) in
            try await connection.finish()
        }
    }

    private func claim() async throws(DeviceError) -> HIDDiscovery.Presence {
        let service = attachment.key.service
        let (presence, closing) = try watch.registry.state.withLock { registry throws(DeviceError) -> (HIDDiscovery.Presence, Deferred<Void, DeviceError>?) in
            let presence = try watch.presence(of: attachment)
            let holder = registry.openings[service]
            try registry.admit(service)
            try DeviceError.require(holder.map { $0.state.withLock(\.stopped) != nil } != false, .busy)
            registry.openings[service] = holder ?? self
            return (presence, holder?.closed)
        }
        switch closing {
        case nil: return presence
        case let closing?:
            try await Task.race(
                { () async throws(DeviceError) in _ = await closing.outcome() },
                against: { [watch, openingDeadline] () async -> Result<Void, DeviceError>? in
                    do { try await watch.sleep(openingDeadline) } catch { return nil }
                    return .failure(.deadline)
                })
            try DeviceError.checkCancellation()
            return try await claim()
        }
    }

    private func acquire<Prepared: Sendable>(_ presence: HIDDiscovery.Presence, _ access: Access<Prepared>?, fallsBackToMetadata: Bool) async throws(DeviceError) -> Prepared? {
        let ready = Deferred<Prepared?, DeviceError>()
        try state.withLock { state throws(DeviceError) in
            try state.stopped?.raise()
            state.presence = presence
            state.opening = Task {
                let outcome = await Result { () async throws(DeviceError) in try await prepare(presence, access, fallsBackToMetadata: fallsBackToMetadata) }
                self.state.withLock { $0.opening = nil }
                ready.resolve(with: outcome)
            }
        }
        let prepared = try await queue.bounded(ready, until: openingDeadline, checking: confirm)
        try confirm()
        try DeviceError.require(watch.now() < openingDeadline, .deadline)
        return prepared
    }

    private func prepare<Prepared: Sendable>(_ presence: HIDDiscovery.Presence, _ access: Access<Prepared>?, fallsBackToMetadata: Bool) async throws(DeviceError) -> Prepared? {
        try DeviceError.require(access?.isSeized != true || !attachment.key.isCollection, .unsupportedRoute)
        try confirm()
        let client = try await presence.open(self)
        state.withLock { state in
            (state.descriptor, state.elements, state.transport, state.close) = (client.descriptor, client.elements, client.transport, client.close)
            state.session = Self.session(for: client.descriptor)
        }
        try confirm()
        let chosen = try choose(access, from: client, fallsBackToMetadata: fallsBackToMetadata)
        let buffer = Deque<Event>(minimumCapacity: chosen?.selection.capacity ?? 0)
        try state.withLock { state throws(DeviceError) in
            try state.stopped?.raise()
            (state.capture.selection, state.capture.buffer) = (chosen?.selection, buffer)
        }
        let seize = chosen != nil && access?.isSeized == true ? client.seize : nil
        try await seize?(confirm)
        try await client.monitor(chosen?.selection, confirm)
        return chosen?.prepared
    }

    private func choose<Prepared: Sendable>(_ access: Access<Prepared>?, from client: Client, fallsBackToMetadata: Bool) throws(DeviceError) -> (selection: Selection, prepared: Prepared)? {
        do throws(DeviceError) {
            return try access.map { access throws(DeviceError) in
                let chosen = try access.select(client.descriptor, client.elements)
                return (try chosen.selection.resolved(for: client, isCollection: attachment.key.isCollection), chosen.prepared)
            }
        } catch .unsupportedReport where fallsBackToMetadata { return nil }
    }

    // --- [RELEASE]

    func removed() { watch.remove(deviceID: attachment.key.deviceID, object: attachment.key.object, by: self) }

    func stop(_ cause: DeviceError?, closing: Bool = false) {
        let now = watch.now()
        state.withLock { stop(&$0, cause, closing: closing, at: now) }?()
    }

    func stop(_ state: inout State, _ cause: DeviceError?, closing: Bool = false, at now: ContinuousClock.Instant) -> (@Sendable () -> Void)? {
        state.stopped == nil || closing || cause?.revokesAccess == true ? end(&state, cause, closing: closing, at: now) : nil
    }

    private func end(_ state: inout State, _ cause: DeviceError?, closing: Bool, at now: ContinuousClock.Instant) -> @Sendable () -> Void {
        let (reason, isFirst, revoked) = (cause ?? .closed, state.stopped == nil, cause?.revokesAccess == true)
        let releasing: (@Sendable () -> Void)? = isFirst ? beginRelease : nil
        let (buffer, signal, opening) = (Swift.exchange(&state.capture.buffer, with: []), state.capture.signal.take(), state.opening)
        let restoration = state.hidpp?.claims.release(nil, error: cause, closing: closing, now: now)
        state.interruption = isFirst ? cause : state.interruption
        state.stopped = state.stopped ?? reason
        state.suspended = revoked ? state.suspended ?? reason : state.suspended
        let interrupt = queue.interrupt(reason) { revoked || !$0.isRestoring }
        return { [self] in
            interrupt()
            signal?.resolve()
            extendLifetime(buffer)
            opening?.cancel()
            restoration?.start(on: self)
            releasing?()
        }
    }

    private func beginRelease() {
        notices.finish()
        Task { await release() }
    }

    private func release() async {
        await state.withLock(\.opening)?.value
        await state.withLock { $0.hidpp?.claims.restorations ?? [] }.async.forEach { await $0.wait().get() }
        await queue.drain()
        let (close, transport, lastWrite) = state.withLock { state in
            state.capture.discardReceipts()
            return (state.close.take(), state.transport.take(), state.lastWrite)
        }
        let refusal = await Result { () async throws(DeviceError) -> Void in
            defer { extendLifetime(transport) }
            try await close?()
        }.mapError { cause in lastWrite.map { .cleanup(lastWrite: $0, cause: cause) } ?? cause }
        let (manager, cleanup) = state.withLock { ($0.presence.take(), $0.hidpp?.claims.transfer()) }
        extendLifetime(manager)
        watch.registry.state.withLock { $0.openings[attachment.key.service] = nil }
        let failure = DeviceError([cleanup, refusal.failure])
        closed.resolve(with: failure.map(Result.failure) ?? .success(()))
    }

    private func finish() async throws(DeviceError) {
        stop(nil, closing: true)
        let (interruption, unclaimed) = state.withLock { state in (state.interruption.take(), state.presence == nil ? state.hidpp?.claims.transfer() : nil) }
        try DeviceError([interruption, unclaimed, await closed.wait().failure])?.raise()
    }

    private func acknowledge(_ error: DeviceError) {
        state.withLock { state in state.interruption = state.interruption.flatMap { reason in error.errors.contains { $0.stage == reason } ? nil : reason } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDVirtualDevice: HIDConnection.VirtualDevice {
    package nonisolated var deviceID: UInt64 { deviceReference.deviceID }
    package nonisolated func exclude() -> @Sendable () -> Void { HIDDiscovery.exclude(deviceReference).cancel }
}

extension HIDDiscovery {
    public func withConnection<Value: Sendable>(
        to attachment: Attachment, until deadline: ContinuousClock.Instant, _ body: @Sendable (HIDConnection) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try await HIDConnection.open(attachment, in: watch, access: HIDConnection.Access<Never>?.none, until: deadline) { connection, _ async throws(DeviceError) in try await body(connection) }
    }

    public func withConnection<Prepared: Sendable, Value: Sendable>(
        to attachment: Attachment, access: HIDConnection.Access<Prepared>, until deadline: ContinuousClock.Instant, _ body: @Sendable (HIDConnection, Prepared) async throws(DeviceError) -> Value
    ) async throws(DeviceError) -> Value {
        try await HIDConnection.open(attachment, in: watch, access: access, until: deadline) { connection, prepared async throws(DeviceError) in
            try await body(connection, DeviceError.require(prepared, or: .closed))
        }
    }
}
