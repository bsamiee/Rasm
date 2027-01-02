internal import Concurrency
internal import CoreFoundation
internal import Dispatch
internal import Encoding
internal import IOKit.hidsystem
internal import MacOSSPI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension PointerFilter {
    struct Hold {
        let filter: PointerFilter
        let subject: Subject
        let open: () throws(PointerError) -> Port
        private var lease = SettingHold<Snapshot, Change, Update, PointerError>()

        init(_ filter: PointerFilter, _ subject: Subject, through open: @escaping () throws(PointerError) -> Port) { (self.filter, self.subject, self.open) = (filter, subject, open) }

        mutating func receive(_ request: (Snapshot) throws(PointerError) -> Change?) throws(PointerError) -> HeldSettings<Snapshot> {
            let port = try open()
            let filter = filter
            return try lease.receive(
                port.snapshot(filter.serviceID, subject), request: request, intact: { $0.isIntact(in: $1) },
                restore: { update, next throws(PointerError) in
                    switch next {
                    case let next? where try !update.requiresRestore(before: next): return nil
                    default: return (nil, .success(try filter.restore(update, through: port).confirmed))
                    }
                }, apply: { change, current throws(PointerError) in try filter.apply(change, replacing: current, through: port) },
                combine: { held, update throws(PointerError) in try held.coalescing(update) }, confirm: { update, change throws(PointerError) in try update.confirm(change) })
        }
    }

    private final class SystemObserver: Sendable {
        private static let observers = CallbackRegistry<@Sendable () -> Void>()
        private static let keys = Set(Subject.allCases.flatMap(\.properties)).sorted()
        private static let notify: IOHIDEventSystemClientPropertyChangedCallback = { observer, _, _, _ in _ = unsafe SystemObserver.observers.withHandler(for: observer) { $0() } }

        private let registration: CallbackRegistry<@Sendable () -> Void>.Registration
        private let client: Mutex<IOHIDEventSystemClient?>

        init(_ changed: @escaping @Sendable () -> Void) {
            registration = Self.observers.register(changed)
            client = Mutex(IOHIDEventSystemClient.canObserveProperties() ? IOHIDEventSystemClient(allocator: kCFAllocatorDefault, type: .rateControlled, attributes: nil) : nil)
            client.withLock { client in unsafe client?.observe(Self.keys, calling: Self.notify, with: registration.context) }
        }

        deinit { client.withLock { client in unsafe client?.stopObserving(Self.keys, calling: Self.notify, with: registration.context) } }
    }

    // --- [HOLDING]

    @concurrent public func hold<Requests: AsyncSequence<@Sendable (Snapshot) throws(PointerError) -> Change?, Never> & Sendable>(
        _ subject: Subject, to requests: Requests, onReading report: @Sendable (Result<HeldSettings<Snapshot>, PointerError>) async -> Void
    ) async {
        var hold = Hold(self, subject) { () throws(PointerError) in try Session(serviceID).port }
        let systemChanges = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let observer = SystemObserver { continuation.yield(()) }
            continuation.onTermination = { _ in extendLifetime(observer) }
        }
        await requests.held(rechecking: systemChanges, releasing: { _ in nil }, applying: { request in await report(Result { () throws(PointerError) in try hold.receive(request) }) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IOHIDEventSystemClient {
    fileprivate func observe(_ keys: [String], calling notify: @escaping IOHIDEventSystemClientPropertyChangedCallback, with context: UnsafeMutableRawPointer?) {
        keys.forEach { key in unsafe registerPropertyChangedCallback(key as CFString, callback: notify, target: context, context: nil) }
        schedule(on: .global())
    }

    fileprivate func stopObserving(_ keys: [String], calling notify: @escaping IOHIDEventSystemClientPropertyChangedCallback, with context: UnsafeMutableRawPointer?) {
        unschedule(from: .global())
        keys.forEach { key in unsafe unregisterPropertyChangedCallback(key as CFString, callback: notify, target: context, context: nil) }
    }
}
