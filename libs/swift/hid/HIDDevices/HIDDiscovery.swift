public import CoreHID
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
            var replies: [HIDConnection.Reservation] = []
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
            var isDiscarding = false
        }

        let registry: Registry
        let now: @Sendable () -> ContinuousClock.Instant
        let sleep: @Sendable (ContinuousClock.Instant) async throws(CancellationError) -> Void
        let state: Mutex<State>
        private let changes: AsyncStream<Change>.Continuation

        init<C: Clock>(registry: Registry, clock: C, stop: @escaping @Sendable () -> Void, changes: AsyncStream<Change>.Continuation) where C.Instant == ContinuousClock.Instant {
            (self.registry, self.changes, now) = (registry, changes, { clock.now })
            sleep = { limit async throws(CancellationError) in do { try await clock.sleep(until: limit, tolerance: nil) } catch { throw CancellationError() } }
            state = Mutex(State(stop: stop))
            changes.onTermination = { [weak self] _ in self?.finish() }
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
            let found = state.withLock { state -> Result<Attachment, DeviceError>? in
                switch (state.revision, state.present[attachment.key], state.retired.contains(attachment.key)) {
                case (let revision?, nil, false):
                    (state.revision, state.present[attachment.key]) = (revision + 1, Presence(attachment: attachment, open: open))
                    return .success(attachment)
                case (.some, nil, true): return .failure(.inputLost)
                default: return nil
                }
            }
            switch found {
            case .success?: changes.yield(.matched(attachment))
            case .failure(let error)?: finish(error)
            case nil: ()
            }
            return try? found?.get()
        }

        func remove(deviceID: UInt64, object: UInt64? = nil, by opening: HIDConnection? = nil) {
            let key = Key(deviceID: deviceID, object: object)
            let removed = state.withLock { state -> Presence? in
                let isCurrent = opening.map { $0.attachment.id == state.present[key]?.attachment.id } ?? true
                state.retired = isCurrent && opening != nil ? state.retired.union([key]) : opening == nil ? state.retired.subtracting([key]) : state.retired
                let removed = isCurrent ? state.present.removeValue(forKey: key) : nil
                state.revision? += removed == nil ? 0 : 1
                return removed
            }
            connection(for: removed)?.stop(.closed)
            [removed].compactMap(\.self).forEach { changes.yield(.removed($0.attachment)) }
        }

        func finish(_ failure: (any Error)? = nil, discarding: Bool = false) {
            let (stop, present) = state.withLock { state in
                state.failure = state.revision == nil ? state.failure : failure
                (state.revision, state.isDiscarding) = (nil, state.isDiscarding || discarding)
                return (state.stop.take(), exchange(&state.present, with: [:]))
            }
            present.values.forEach { connection(for: $0)?.stop(.closed) }
            changes.finish()
            stop?()
        }

        fileprivate func conclusion(isExhausted: Bool) -> Result<Void, any Error>? {
            let (failure, isEnded) = state.withLock { state in
                let isEnded = isExhausted || state.isDiscarding
                return (isEnded ? state.failure.take() : nil, isEnded)
            }
            return failure.map(Result.failure) ?? (Task.isCancelled ? .failure(CancellationError()) : isEnded ? .success(()) : nil)
        }

        func presence(of attachment: Attachment) throws(DeviceError) -> Presence {
            try state.withLock { state throws(DeviceError) in
                let presence = try DeviceError.require(state.present[attachment.key].flatMap { $0.attachment.id == attachment.id ? $0 : nil }, or: .closed)
                try DeviceError.require(state.present.keys.count(where: { $0.service == attachment.key.service }) == 1, .busy)
                return presence
            }
        }

        private func connection(for presence: Presence?) -> HIDConnection? {
            presence.flatMap { presence in registry.state.withLock { $0.openings[presence.attachment.key.service] }.flatMap { $0.attachment.id == presence.attachment.id ? $0 : nil } }
        }
    }

    let watch: Watch
    private let changes: Reader<Change, any Error>

    package var revision: UInt64? { watch.state.withLock(\.revision) }

    init<C: Clock>(registry: Registry = .live, clock: C = ContinuousClock(), cancel: @escaping @Sendable () -> Void = {}) where C.Instant == ContinuousClock.Instant {
        let (changes, continuation) = AsyncStream<Change>.makeStream()
        let watch = Watch(registry: registry, clock: clock, stop: cancel, changes: continuation)
        (self.watch, self.changes) = (watch, Reader(changes, busy: DeviceError.busy, concluding: watch.conclusion))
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
                        watch.match(.device(reference), deviceID: reference.deviceID) { connection async throws(DeviceError) in try await connection.open(reference, from: manager) }
                    case .deviceRemoved(let reference): watch.remove(deviceID: reference.deviceID)
                    @unknown default: watch.finish(DeviceError.inputLost)
                    }
                }
                watch.finish()
            } catch { watch.finish(error) }
        }
        watch.install(producer.cancel)
    }

    public func makeAsyncIterator() -> some AsyncIteratorProtocol<Change, any Error> { changes.makeAsyncIterator() }

    public func cancel() { watch.finish(discarding: true) }

    // --- [EXCLUSION]

    public static func exclude(_ reference: HIDDeviceClient.DeviceReference) -> Exclusion { exclude(deviceID: reference.deviceID) }

    static func exclude(deviceID: UInt64, registry: Registry = .live) -> Exclusion {
        let opening = registry.state.withLock { state in
            state.exclusions[deviceID, default: 0] += 1
            return state.openings[Key(deviceID: deviceID, object: nil)]
        }
        opening?.stop(.excluded)
        return Exclusion {
            registry.state.withLock { state in state.exclusions[deviceID] = state.exclusions[deviceID].flatMap { $0 > 1 ? $0 - 1 : nil } }
        }
    }
}
