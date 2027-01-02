public import CasePaths
internal import Concurrency
private import CoreFoundation
public import CoreHID
internal import DequeModule
private import Encoding
public import Foundation
private import Host
private import IOKit
private import IOKit.hid
private import IOKit.hidsystem
internal import Synchronization
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDDeviceManager.Notification {
    public var presence: (reference: HIDDeviceClient.DeviceReference, isPresent: Bool)? {
        switch self {
        case .deviceMatched(let reference): (reference, true)
        case .deviceRemoved(let reference): (reference, false)
        @unknown default: nil
        }
    }
}

package final class DeviceWatch: Sendable {
    private let devices: HIDDiscovery
    private let applied = Atomic<UInt64>(0)
    private let observing = Atomic(true)
    private let advanced = Mutex(Deferred<Void, Never>())

    package init(_ devices: HIDDiscovery) { self.devices = devices }

    private var revision: UInt64? { observing.load(ordering: .acquiring) ? devices.revision : nil }

    package var isCurrent: Bool { applied.load(ordering: .acquiring) == revision }

    package func evidence() -> @Sendable () -> Bool { { [self, opening = applied.load(ordering: .acquiring)] in revision == opening } }

    package func caughtUp() async { while let pending = advanced.withLock({ observing.load(ordering: .acquiring) ? $0 : nil }), !isCurrent, await pending.outcome() != nil {} }

    private func finish() {
        observing.store(false, ordering: .releasing)
        advanced.withLock { $0 }.resolve()
    }

    package func follow(
        clock: some Clock<Duration>, policy: @escaping @Sendable () async -> DeviceRefreshPolicy, applying change: @escaping @Sendable (HIDDiscovery.Change) async -> Void,
        refreshing refresh: @escaping @Sendable () async -> Bool
    ) async throws(DeviceError) {
        defer { finish() }
        try await withTaskCancellationHandler { () async throws(DeviceError) in
            try await devices.follow(refreshing: policy, clock: clock) { [self] event in
                await change(event)
                advanced.withLock { pending in applied.wrappingAdd(1, ordering: .releasing).newValue == revision ? exchange(&pending, with: Deferred()) : nil }?.resolve()
            } until: { [self] in
                isCurrent ? await refresh() : true
            }
        } onCancel: {
            self.finish()
        }
    }
}

public final class HIDDiscovery: AsyncSequence, Sendable {
    public struct Attachment: Identifiable, Sendable {
        @CasePathable public enum Reference: Sendable {
            case device(HIDDeviceClient.DeviceReference)
            case reportCollection(ReportCollection)
        }

        public let id = Tagged<Attachment, UUID>(UUID())
        public let reference: Reference
        public let isProtected: Bool
        let key: Key

        public var registryID: UInt64 { key.deviceID }
    }

    @CasePathable public enum Change: Sendable {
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
        let isCollection: Bool
        let object: UInt64?

        var service: Self { Self(deviceID: deviceID, isCollection: isCollection, object: nil) }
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

        let admissions = Atomic<UInt64>(0)
        let state = Mutex(State())
    }

    final class Watch: Sendable {
        private struct State: Sendable {
            private(set) var present: [Key: Presence] = [:]
            private var services: [Key: Int] = [:]
            var retired: Set<Key> = []
            var stop: (@Sendable () -> Void)?
            var failure: DeviceError?
            var changes = Deque<Change>()
            var signal: Deferred<Void, Never>?

            func isShared(_ key: Key) -> Bool { services[key.service, default: 0] > 1 }

            mutating func insert(_ presence: Presence) {
                let key = presence.attachment.key
                present[key] = presence
                services[key.service, default: 0] += 1
            }

            mutating func remove(_ key: Key) -> Presence? {
                let removed = present.removeValue(forKey: key)
                let remaining = services[key.service, default: 0] - (removed == nil ? 0 : 1)
                services[key.service] = remaining > 0 ? remaining : nil
                return removed
            }

            mutating func removeAll() -> [Presence] {
                services.removeAll()
                return Array(exchange(&present, with: [:]).values)
            }
        }

        let registry: Registry
        let now: @Sendable () -> ContinuousClock.Instant
        let sleep: @Sendable (ContinuousClock.Instant) async throws(CancellationError) -> Void
        let services: @Sendable (Attachment) throws(DeviceError) -> Set<UInt64>
        private let state: Mutex<State>
        private let published = Atomic<UInt128>(0)

        fileprivate var revision: UInt64? { UInt64(exactly: published.load(ordering: .acquiring)) }

        init<C: Clock>(registry: Registry, clock: C, services: @escaping @Sendable (Attachment) throws(DeviceError) -> Set<UInt64>, stop: @escaping @Sendable () -> Void)
        where C.Instant == ContinuousClock.Instant {
            (self.registry, self.services, now) = (registry, services, { clock.now })
            sleep = { limit async throws(CancellationError) in do { try await clock.sleep(until: limit, tolerance: nil) } catch { throw CancellationError() } }
            state = Mutex(State(stop: stop))
        }

        func pause(for duration: Duration) async throws(DeviceError) { do { try await sleep(now().advanced(by: duration)) } catch { throw .cancelled } }

        func install(_ stop: @escaping @Sendable () -> Void) {
            state.withLock { state -> (@Sendable () -> Void)? in
                state.stop = revision == nil ? nil : stop
                return state.stop == nil ? stop : nil
            }?()
        }

        private func publish(_ change: Change, in state: inout State) -> Deferred<Void, Never>? {
            state.changes.append(change)
            published.add(1, ordering: .releasing)
            return state.signal.take()
        }

        @discardableResult func match(
            _ reference: Attachment.Reference, deviceID: UInt64, object: UInt64? = nil, isProtected: Bool = false,
            open: @escaping @Sendable (HIDConnection) async throws(DeviceError) -> HIDConnection.Client
        ) -> Attachment? {
            let key = Key(deviceID: deviceID, object: object)
            do throws(DeviceError) {
                let match = try state.withLock { state throws(DeviceError) -> (attachment: Attachment, signal: Deferred<Void, Never>?)? in
                    switch (revision, state.present[key]) {
                    case (.some, nil):
                        try DeviceError.require(deviceID != 0 && !state.retired.contains(key), .inputLost)
                        let attachment = Attachment(reference: reference, isProtected: isProtected, key: key)
                        state.insert(Presence(attachment: attachment, open: open))
                        return (attachment, publish(.matched(attachment), in: &state))
                    default: return nil
                    }
                }
                match?.signal?.resolve()
                return match?.attachment
            } catch {
                finish(error)
                return nil
            }
        }

        func remove(deviceID: UInt64, object: UInt64? = nil, by opening: HIDConnection? = nil) {
            let key = Key(deviceID: deviceID, object: object)
            let (removed, connection, signal) = registry.state.withLock { registry in
                let current = registry.openings[key.service]
                let (removed, signal) = state.withLock { state -> (Presence?, Deferred<Void, Never>?) in
                    let matches = opening.map { $0 === current && $0.attachment.id == state.present[key]?.attachment.id } ?? true
                    let removed = matches ? state.remove(key) : nil
                    state.retired = opening == nil ? state.retired.subtracting([key]) : removed == nil ? state.retired : state.retired.union([key])
                    return (removed, removed.flatMap { publish(.removed($0.attachment), in: &state) })
                }
                return (removed, current?.attachment.id == removed?.attachment.id ? current : nil, signal)
            }
            connection?.stop(.closed)
            signal?.resolve()
            extendLifetime(removed)
        }

        func finish(_ failure: DeviceError? = nil, discarding: Bool = false) {
            let (stop, present, signal) = state.withLock { state in
                state.failure = revision == nil ? state.failure : failure
                state.retired.removeAll()
                state.changes = discarding ? [] : state.changes
                let present = state.removeAll()
                published.store(.max, ordering: .releasing)
                return (state.stop.take(), present, state.signal.take())
            }
            present.forEach { presence in
                let connection = registry.state.withLock { $0.openings[presence.attachment.key.service] }
                connection.flatMap { $0.attachment.id == presence.attachment.id ? $0 : nil }?.stop(.closed)
            }
            signal?.resolve()
            stop?()
        }

        func presence(of attachment: Attachment, exclusive: Bool = true) throws(DeviceError) -> Presence {
            try state.withLock { state throws(DeviceError) in
                let presence = try DeviceError.require(state.present[attachment.key].flatMap { $0.attachment.id == attachment.id ? $0 : nil }, or: .closed)
                try DeviceError.require(!exclusive || !attachment.key.isCollection || !state.isShared(attachment.key), .busy)
                return presence
            }
        }

        fileprivate func read() -> Reader<Change, DeviceError>.Read { state.withLock { .init(&$0.changes, ended: revision == nil, failure: &$0.failure, signal: &$0.signal) } }
    }

    let watch: Watch
    private let changes: Reader<Change, DeviceError>

    init<C: Clock>(
        registry: Registry = .live, clock: C = ContinuousClock(),
        services: @escaping @Sendable (Attachment) throws(DeviceError) -> Set<UInt64> = { attachment throws(DeviceError) in try Watch.publishedServices(for: attachment) },
        cancel: @escaping @Sendable () -> Void = {}
    ) where C.Instant == ContinuousClock.Instant {
        let watch = Watch(registry: registry, clock: clock, services: services, stop: cancel)
        self.watch = watch
        changes = Reader(busy: .busy, read: watch.read) { cancelled in watch.finish(cancelled ? .cancelled : nil, discarding: true) }
    }

    public convenience init(matching criteria: [HIDDeviceManager.DeviceMatchingCriteria]) async {
        self.init()
        do {
            try Task.checkCancellation()
            let manager = HIDDeviceManager()
            let notifications = await manager.monitorNotifications(matchingCriteria: criteria)
            try Task.checkCancellation()
            let producer = Task { [watch] in
                defer { extendLifetime(manager) }
                do {
                    var notices = notifications.makeAsyncIterator()
                    while let notice = try await notices.next(isolation: nil) {
                        try Task.checkCancellation()
                        switch notice.presence {
                        case (let reference, true)?:
                            let usages = HIDUsage.declared(RegistryEntry(matching: reference.deviceID, conformingTo: kIOHIDDeviceKey)?[kIOHIDDeviceUsagePairsKey])
                            watch.match(.device(reference), deviceID: reference.deviceID, isProtected: usages.contains(where: \.isProtected)) { [manager] connection async throws(DeviceError) in
                                defer { extendLifetime(manager) }
                                return try await DeviceError.require(HIDDeviceClient(deviceReference: reference), or: .openFailed).opened(for: connection)
                            }
                        case (let reference, false)?: watch.remove(deviceID: reference.deviceID)
                        case nil: return watch.finish(.inputLost)
                        }
                    }
                    watch.finish()
                } catch { watch.finish(DeviceError(classifying: error)) }
            }
            watch.install(producer.cancel)
            try Task.checkCancellation()
        } catch { watch.finish(DeviceError(classifying: error), discarding: true) }
    }

    package var revision: UInt64? { watch.revision }

    public func serviceIDs(for attachment: Attachment) throws(DeviceError) -> Set<UInt64> { try watch.serviceIDs(for: attachment) }

    public func makeAsyncIterator() -> some AsyncIteratorProtocol<Change, DeviceError> { changes.makeAsyncIterator() }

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

extension HIDDiscovery.Key { fileprivate init(deviceID: UInt64, object: UInt64?) { self.init(deviceID: deviceID, isCollection: object != nil, object: object) } }

extension IOHIDEventSystemClient {
    package func services(matching accepts: (IOHIDServiceClient) -> Bool = { _ in true }) -> [(id: UInt64?, service: IOHIDServiceClient)]? {
        (IOHIDEventSystemClientCopyServices(self) as? [IOHIDServiceClient])?.accepted(by: accepts) { service in RegistryEntry.integer(IOHIDServiceClientGetRegistryID(service)) }
    }
}

extension Sequence {
    func accepted(by accepts: (Element) -> Bool, reading id: (Element) -> UInt64?) -> [(id: UInt64?, service: Element)] {
        filter(accepts).map { service in (id: id(service).flatMap { $0 == 0 ? nil : $0 }, service: service) }
    }
}

extension HIDDiscovery.Watch {
    static func publishedServices(for attachment: HIDDiscovery.Attachment) throws(DeviceError) -> Set<UInt64> {
        let device = try DeviceError.require(RegistryEntry(matching: attachment.registryID, conformingTo: kIOHIDDeviceKey), or: .closed)
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        defer { extendLifetime(client) }
        let ids = Result { () throws(DeviceError) in
            let services = try DeviceError.require(client.services(), or: .inputLost)
            let candidates = Dictionary(grouping: services, by: \.id)
            let matches = try device.entries(IOOptionBits(kIORegistryIterateRecursively), or: { _ in DeviceError.inputLost }) { child throws(DeviceError) -> UInt64? in
                let id = try DeviceError.require(child.id, or: .inputLost)
                let candidate = candidates[id]?.count == 1 && !child.conforms(to: kIOHIDDeviceKey)
                let owned =
                    candidate
                    ? try child.parents(from: [id], or: DeviceError.inputLost) { parent, parentID -> Bool? in
                        parent.conforms(to: kIOHIDDeviceKey) ? parentID == attachment.registryID : nil
                    } merging: { owners in
                        !owners.isEmpty && owners.allSatisfy(\.self)
                    } : false
                return owned ? id : nil
            }
            return Set(matches.compactMap(\.self))
        }
        try DeviceError.require(device.isAttached, .closed)
        return try ids.get()
    }

    func serviceIDs(for attachment: HIDDiscovery.Attachment) throws(DeviceError) -> Set<UInt64> {
        try DeviceError.checkCancellation()
        _ = try presence(of: attachment, exclusive: false)
        let ids = Result { () throws(DeviceError) in try services(attachment) }
        _ = try presence(of: attachment, exclusive: false)
        try DeviceError.checkCancellation()
        return try ids.get()
    }
}
