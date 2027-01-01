internal import AsyncAlgorithms
internal import Concurrency
public import Encoding
internal import HIDDevices
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct DeviceRefreshPolicy: Codable, Equatable, Sendable {
    @Seconds public var delay: Duration
    private var retryDelays: [Seconds<Duration>] = []

    public var retries: [Duration] {
        get { retryDelays.map(\.wrappedValue) }
        set { retryDelays = newValue.map(Seconds.init(wrappedValue:)) }
    }

    public init(delay: Duration = .milliseconds(250), retries: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]) {
        self.delay = delay
        self.retries = retries
    }

    fileprivate func refresh(clock: some Clock<Duration>, whileCurrent isCurrent: @Sendable () -> Bool, using attempt: @Sendable () async -> Bool) async {
        _ = await chain(CollectionOfOne(_delay).async, retryDelays.async).first { pause in
            do { try await clock.sleep(for: max(.zero, pause.wrappedValue)) } catch { return true }
            return !Task.isCancelled && isCurrent() ? await attempt() : true
        }
    }
}

final class DeviceWatch: Sendable {
    private let devices: HIDDiscovery
    private let applied = Atomic<UInt64>(0)
    private let observing = Atomic(true)
    private let advanced = Mutex(Deferred<Void, Never>())

    init(_ devices: HIDDiscovery) { self.devices = devices }

    private var revision: UInt64? { observing.load(ordering: .acquiring) ? devices.revision : nil }

    var isCurrent: Bool { applied.load(ordering: .acquiring) == revision }

    func evidence() -> @Sendable () -> Bool { { [self, opening = applied.load(ordering: .acquiring)] in revision == opening } }

    func caughtUp() async { while let pending = advanced.withLock({ observing.load(ordering: .acquiring) ? $0 : nil }), !isCurrent, await pending.outcome() != nil {} }

    private func finish() {
        observing.store(false, ordering: .releasing)
        advanced.withLock { $0 }.resolve()
    }

    func follow(
        clock: some Clock<Duration>, policy: @escaping @Sendable () async -> DeviceRefreshPolicy, applying change: @Sendable (HIDDiscovery.Change) async -> Void,
        refreshing refresh: @escaping @Sendable () async -> Bool
    ) async throws(any Error) {
        let first = advanced.withLock { $0 }
        async let _: Void = { [self] in
            var progress = await first.outcome()
            while case .success? = progress, let (pending, current) = advanced.withLock({ revision == nil ? nil : ($0, evidence()) }) {
                async let _: Void = policy().refresh(clock: clock, whileCurrent: current, using: refresh)
                progress = await pending.outcome()
            }
        }()
        defer { finish() }
        try await withTaskCancellationHandler {
            var changes = devices.makeAsyncIterator()
            while let event = try await changes.next(isolation: nil) {
                await change(event)
                advanced.withLock { pending in applied.wrappingAdd(1, ordering: .releasing).newValue == revision ? exchange(&pending, with: Deferred()) : nil }?.resolve()
            }
        } onCancel: {
            self.finish()
        }
    }
}
