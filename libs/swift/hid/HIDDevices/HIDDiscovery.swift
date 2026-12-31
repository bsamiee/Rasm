internal import Concurrency
public import CoreHID
internal import DequeModule
private import Encoding
public import Foundation
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public final class HIDDiscovery: AsyncSequence, Sendable {
    public struct Attachment: Identifiable, Sendable {
        public enum Reference: Sendable {
            case device(HIDDeviceClient.DeviceReference)
            case reportCollection(ReportCollection)
        }

        public let id = Tagged<Attachment, UUID>(UUID())
        public let reference: Reference
        let key: Key
    }

    public enum Change: Sendable {
        case matched(Attachment)
        case removed(Attachment)
    }

    public final class Exclusion: Sendable {
        private let release: Mutex<(@Sendable () -> Void)?>

        fileprivate init(_ release: @escaping @Sendable () -> Void) { self.release = Mutex(release) }

        deinit { cancel() }

        public func cancel() { release.withLock { $0.take() }?() }
    }

    struct Key: Hashable, Sendable {
        let deviceID: UInt64
        let object: UInt64?

        var isCollection: Bool { object != nil }
        var service: Self { Self(deviceID: deviceID, object: object.map { _ in 0 }) }
    }

    struct Presence: Sendable {
        let attachment: Attachment
        let open: @Sendable (HIDConnection) async throws(DeviceError) -> HIDConnection.Client
    }

    final class Registry: Sendable {
        struct State: Sendable {
            var openings: [Key: HIDConnection] = [:]
            var exclusions: [UInt64: Int] = [:]
            var replies: [HIDConnection.Route: [UUID: HIDConnection.Reservation]] = [:]

            func admit(_ service: Key) throws(DeviceError) { try DeviceError.require(service.isCollection || exclusions[service.deviceID] == nil, .excluded) }
        }

        static let live = Registry()

        let state = Mutex(State())
    }

    final class Watch: Sendable {
        struct State: Sendable {
            var revision: UInt64? = 0
            var present: [Key: Presence] = [:]
            var retired: Set<Key> = []
            var stop: (@Sendable () -> Void)?
            var failure: (any Error)?
            var changes = Deque<Change>()
            var signal: Deferred<Void, Never>?

            mutating func publish(_ change: Change) -> Deferred<Void, Never>? {
                revision? += 1
                changes.append(change)
                return signal.take()
            }
        }

        let registry: Registry
        let now: @Sendable () -> ContinuousClock.Instant
        let sleep: @Sendable (ContinuousClock.Instant) async throws(CancellationError) -> Void
        let state: Mutex<State>

        init<C: Clock>(registry: Registry, clock: C, stop: @escaping @Sendable () -> Void) where C.Instant == ContinuousClock.Instant {
            (self.registry, now) = (registry, { clock.now })
            sleep = { limit async throws(CancellationError) in do { try await clock.sleep(until: limit, tolerance: nil) } catch { throw CancellationError() } }
            state = Mutex(State(stop: stop))
        }

        func install(_ stop: @escaping @Sendable () -> Void) {
            let late = state.withLock { state in
                state.stop = state.revision == nil ? nil : stop
                return state.revision == nil ? stop : nil
            }
            late?()
        }

        @discardableResult func match(
            _ reference: Attachment.Reference, deviceID: UInt64, object: UInt64? = nil, open: @escaping @Sendable (HIDConnection) async throws(DeviceError) -> HIDConnection.Client
        ) -> Attachment? {
            let attachment = Attachment(reference: reference, key: Key(deviceID: deviceID, object: object))
            let found = state.withLock { state -> Result<Deferred<Void, Never>?, DeviceError>? in
                switch (state.revision, state.present[attachment.key], state.retired.contains(attachment.key)) {
                case (.some, nil, false):
                    state.present[attachment.key] = Presence(attachment: attachment, open: open)
                    return .success(state.publish(.matched(attachment)))
                case (.some, nil, true): return .failure(.inputLost)
                default: return nil
                }
            }
            switch found {
            case .success(let signal)?:
                signal?.resolve()
                return attachment
            case .failure(let error)?:
                finish(error)
                return nil
            case nil: return nil
            }
        }

        func remove(deviceID: UInt64, object: UInt64? = nil, by opening: HIDConnection? = nil) {
            let key = Key(deviceID: deviceID, object: object)
            let (removed, connection, signal) = registry.state.withLock { registry in
                let current = registry.openings[key.service]
                let (removed, signal) = state.withLock { state -> (Presence?, Deferred<Void, Never>?) in
                    let matches = opening.map { $0 === current && $0.attachment.id == state.present[key]?.attachment.id } ?? true
                    let removed = matches ? state.present.removeValue(forKey: key) : nil
                    switch (opening, removed) {
                    case (nil, _): state.retired.remove(key)
                    case (.some, .some): state.retired.insert(key)
                    default: ()
                    }
                    return (removed, removed.flatMap { state.publish(.removed($0.attachment)) })
                }
                return (removed, current?.attachment.id == removed?.attachment.id ? current : nil, signal)
            }
            connection?.stop(.closed)
            signal?.resolve()
            extendLifetime(removed)
        }

        func finish(_ failure: (any Error)? = nil, discarding: Bool = false) {
            let (stop, present, signal) = state.withLock { state in
                state.failure = state.revision == nil ? state.failure : failure
                state.revision = nil
                state.changes = discarding ? [] : state.changes
                return (state.stop.take(), exchange(&state.present, with: [:]), state.signal.take())
            }
            present.values.forEach { connection(for: $0)?.stop(.closed) }
            signal?.resolve()
            stop?()
        }

        func presence(of attachment: Attachment) throws(DeviceError) -> Presence {
            try state.withLock { state throws(DeviceError) in
                let presence = try DeviceError.require(state.present[attachment.key].flatMap { $0.attachment.id == attachment.id ? $0 : nil }, or: .closed)
                try DeviceError.require(!attachment.key.isCollection || !state.present.keys.contains { $0 != attachment.key && $0.service == attachment.key.service }, .busy)
                return presence
            }
        }

        fileprivate func read() -> Reader<Change, any Error>.Read {
            state.withLock { state in
                switch (state.changes.popFirst(), state.revision) {
                case (let change?, _): return .ready(.success(change))
                case (nil, nil): return .ready(state.failure.take().map(Result.failure) ?? .success(nil))
                case (nil, .some):
                    let signal = Deferred<Void, Never>()
                    state.signal = signal
                    return .waiting(signal)
                }
            }
        }

        private func connection(for presence: Presence?) -> HIDConnection? {
            presence.flatMap { presence in registry.state.withLock { $0.openings[presence.attachment.key.service] }.flatMap { $0.attachment.id == presence.attachment.id ? $0 : nil } }
        }
    }

    let watch: Watch
    private let changes: Reader<Change, any Error>

    init<C: Clock>(registry: Registry = .live, clock: C = ContinuousClock(), cancel: @escaping @Sendable () -> Void = {}) where C.Instant == ContinuousClock.Instant {
        let watch = Watch(registry: registry, clock: clock, stop: cancel)
        self.watch = watch
        changes = Reader(busy: DeviceError.busy, read: watch.read) { cancelled in watch.finish(cancelled ? CancellationError() : nil, discarding: true) }
    }

    public convenience init(matching criteria: [HIDDeviceManager.DeviceMatchingCriteria]) async {
        let manager = HIDDeviceManager()
        let notifications = await manager.monitorNotifications(matchingCriteria: criteria)
        self.init()
        let producer = Task { [watch] in
            defer { extendLifetime(manager) }
            do {
                var notices = notifications.makeAsyncIterator()
                while let notice = try await notices.next(isolation: nil) {
                    switch notice {
                    case .deviceMatched(let reference):
                        watch.match(.device(reference), deviceID: reference.deviceID) { [manager] connection async throws(DeviceError) in
                            defer { extendLifetime(manager) }
                            return try await connection.open(reference)
                        }
                    case .deviceRemoved(let reference): watch.remove(deviceID: reference.deviceID)
                    @unknown default: watch.finish(DeviceError.inputLost)
                    }
                }
                watch.finish()
            } catch { watch.finish(error) }
        }
        watch.install(producer.cancel)
    }

    package var revision: UInt64? { watch.state.withLock(\.revision) }

    public func makeAsyncIterator() -> some AsyncIteratorProtocol<Change, any Error> { changes.makeAsyncIterator() }

    public func cancel() { watch.finish(discarding: true) }

    public static func exclude(_ reference: HIDDeviceClient.DeviceReference) -> Exclusion { exclude(deviceID: reference.deviceID) }

    static func exclude(deviceID: UInt64, registry: Registry = .live) -> Exclusion {
        let opening = registry.state.withLock { state in
            state.exclusions[deviceID, default: 0] += 1
            return state.openings[Key(deviceID: deviceID, object: nil)]
        }
        opening?.stop(.excluded)
        return Exclusion { registry.state.withLock { state in state.exclusions[deviceID] = state.exclusions[deviceID].flatMap { $0 > 1 ? $0 - 1 : nil } } }
    }
}
