internal import AsyncAlgorithms
internal import Concurrency
internal import HIDDevices
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class DeviceWatch: Sendable {
    private struct Progress: Sendable {
        var applied: UInt64? = 0
        var advanced = Deferred<Void, Never>()
    }

    private let devices: HIDDiscovery
    private let progress = Mutex(Progress())

    init(_ devices: HIDDiscovery) { self.devices = devices }

    private var current: UInt64? { progress.withLock { progress in progress.applied.flatMap { applied in devices.revision == applied ? applied : nil } } }

    var isCurrent: Bool { current != nil }

    func evidence() -> @Sendable () -> Bool {
        let opening = current
        return { [self] in opening != nil && current == opening }
    }

    func caughtUp() async {
        let pending = progress.withLock { progress in progress.applied == nil || devices.revision == progress.applied ? nil : progress.advanced }
        switch await pending?.outcome() {
        case .success?: await caughtUp()
        case nil: return
        }
    }

    // --- [CHANGES]

    func follow(
        clock: some Clock<Duration>, applying change: @Sendable (HIDDiscovery.Change) async -> Void, refreshing refresh: @escaping @Sendable () async -> Bool
    ) async throws(any Error) {
        let (updates, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        async let _: Void = updates.debounce(for: .milliseconds(250), clock: clock).forEach { _ in await self.settle(clock: clock, refresh) }
        defer {
            signal.finish()
            advance(ending: true)
        }
        try await devices.forEach { event async throws(any Error) in
            await change(event)
            advance()
            signal.yield()
        }
    }

    private func settle(clock: some Clock<Duration>, _ refresh: @Sendable () async -> Bool) async {
        let isCurrent = evidence()
        _ = await [Duration.zero, .seconds(1), .seconds(2), .seconds(4)].async.first { pause in
            do { try await clock.sleep(for: pause) } catch { return true }
            return isCurrent() ? await refresh() : true
        }
    }

    private func advance(ending: Bool = false) {
        progress.withLock { progress in
            progress.applied = ending ? nil : progress.applied.map { applied in applied &+ 1 }
            return exchange(&progress.advanced, with: Deferred())
        }.resolve()
    }
}
