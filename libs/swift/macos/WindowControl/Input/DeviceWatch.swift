internal import AsyncAlgorithms
internal import Concurrency
public import Encoding
internal import HIDDevices
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct DeviceRefreshPolicy: Codable, Equatable, Sendable {
    @Seconds public var delay: Duration
    private var retryDelays: [Seconds<Duration>]

    public var retries: [Duration] {
        get { retryDelays.map(\.wrappedValue) }
        set { retryDelays = newValue.map(Seconds.init(wrappedValue:)) }
    }

    public init(delay: Duration = .milliseconds(250), retries: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]) {
        self.delay = delay
        retryDelays = retries.map(Seconds.init(wrappedValue:))
    }
}

final class DeviceWatch: Sendable {
    private struct Progress: Sendable {
        var applied: UInt64? = 0
        var advanced = Deferred<Void, Never>()
    }

    private let devices: HIDDiscovery
    private let progress = Mutex(Progress())

    init(_ devices: HIDDiscovery) { self.devices = devices }

    var isCurrent: Bool { current != nil }
    private var current: UInt64? { progress.withLock { progress in progress.applied.flatMap { applied in devices.revision == applied ? applied : nil } } }

    func evidence() -> @Sendable () -> Bool {
        let opening = current
        return { [self] in opening != nil && current == opening }
    }

    func caughtUp() async {
        let pending = progress.withLock { progress in progress.applied == nil || devices.revision == progress.applied ? nil : progress.advanced }
        switch await pending?.outcome() {
        case .success?: await caughtUp()
        case nil: ()
        }
    }

    func follow(
        clock: some Clock<Duration>, policy: @escaping @Sendable () async -> DeviceRefreshPolicy, applying change: @Sendable (HIDDiscovery.Change) async -> Void,
        refreshing refresh: @escaping @Sendable () async -> Bool
    ) async throws(any Error) {
        let (updates, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        async let _: Void = updates.map { _ in await policy() }.flatMapLatest { policy in
            let isCurrent = self.evidence()
            return ([policy.delay] + policy.retries).async.prefix { pause in
                do { try await clock.sleep(for: max(.zero, pause)) } catch { return false }
                return isCurrent() && !Task.isCancelled ? await !refresh() : false
            }
        }.forEach { _ in }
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

    private func advance(ending: Bool = false) {
        progress.withLock { progress in
            progress.applied = ending ? nil : progress.applied.map { applied in applied &+ 1 }
            return exchange(&progress.advanced, with: Deferred())
        }.resolve()
    }
}
