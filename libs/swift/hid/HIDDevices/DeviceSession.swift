private import AsyncAlgorithms
private import CasePaths
private import Concurrency
public import Encoding
private import MemberwiseInit
private import Synchronization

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

    var pauses: [Duration] { ([delay] + retries).map { pause in max(.zero, pause) } }

    func refresh(clock: some Clock<Duration>, until attempt: @Sendable () async -> Bool) async {
        _ = await pauses.async.first { pause in
            do { try await clock.sleep(for: pause) } catch { return true }
            return Task.isCancelled ? true : await attempt()
        }
    }
}

extension HIDDiscovery {
    @MemberwiseInit(.public) public struct SessionOptions: Sendable {
        public var refresh: DeviceRefreshPolicy = .init()
        public var request: Duration = .seconds(2)
        public var fallsBackToMetadata: Bool = true
        public var includesProtected: Bool = true
    }

    public struct Session<Prepared: Sendable>: Sendable {
        public let connection: HIDConnection
        public let prepared: Prepared?
        public let serviceIDs: Set<UInt64>
        fileprivate let refresh: DeviceRefreshPolicy

        public var attachment: Attachment { connection.attachment }
        public var services: Services { Services(watch: connection.watch, attachment: attachment, known: serviceIDs, pauses: refresh.pauses) }
    }

    public struct Services: AsyncSequence, Sendable {
        public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
            fileprivate let services: Services
            fileprivate var known: Set<UInt64>
            fileprivate var pauses: ArraySlice<Duration>

            public mutating func next(isolation _: isolated (any Actor)?) async throws(DeviceError) -> Set<UInt64>? {
                while let pause = pauses.popFirst() {
                    do throws(DeviceError) {
                        try await services.watch.pause(for: pause)
                        switch try services.watch.serviceIDs(for: services.attachment) {
                        case known: continue
                        case let current:
                            known = current
                            return current
                        }
                    } catch .inputLost where !pauses.isEmpty { continue } catch {
                        pauses = []
                        throw error
                    }
                }
                return nil
            }
        }

        fileprivate let watch: Watch
        fileprivate let attachment: Attachment
        fileprivate let known: Set<UInt64>
        fileprivate let pauses: [Duration]

        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(services: self, known: known, pauses: pauses[...]) }
    }

    private final class Child: Sendable {
        struct Running: Sendable {
            let began: ContinuousClock.Instant
            let release: @Sendable () async -> Void
        }

        let isLeaving = Deferred<Bool, Never>()
        let current = Mutex<Running?>(nil)
    }

    private struct Supervisor<Prepared: Sendable>: Sendable {
        let watch: Watch
        let options: SessionOptions
        let access: @Sendable (Attachment) -> HIDConnection.Access<Prepared>?
        let failed: @Sendable (Attachment, DeviceError) async -> Void
        let closing: @Sendable (Session<Prepared>) async -> Void
        let body: @Sendable (Session<Prepared>) async throws(DeviceError) -> Void

        func run(_ changes: AsyncStream<Change>) async {
            await withDiscardingTaskGroup { group in
                var present: [Attachment.ID: Child] = [:]
                let allowed = options.includesProtected
                await changes.filter { allowed || $0[case: \.matched]?.isProtected != true }.forEach { change in
                    switch change {
                    case .matched(let attachment):
                        let child = Child()
                        present[attachment.id] = child
                        group.addTask { await supervise(attachment, as: child) }
                    case .removed(let attachment): present.removeValue(forKey: attachment.id)?.isLeaving.resolve(false)
                    }
                }
                present.values.forEach { child in child.isLeaving.resolve(true) }
            }
        }

        private func supervise(_ attachment: Attachment, as child: Child) async {
            await Task.race(
                { await follow(attachment, as: child) },
                against: { () async -> Result<Void, Never>? in
                    switch await child.isLeaving.outcome() {
                    case nil: return nil
                    case .success(let isLeaving)?:
                        let release = isLeaving ? child.current.withLock { $0?.release } : nil
                        await release?()
                        return .success(())
                    }
                })
        }

        private func follow(_ attachment: Attachment, as child: Child) async {
            let pauses = options.refresh.pauses
            let schedule = pauses.reduce(.zero, +)
            var remaining = pauses[...]
            do throws(DeviceError) {
                while let (failure, lifetime) = await open(attachment, as: child) {
                    remaining = lifetime > schedule ? pauses[...] : remaining
                    try await watch.pause(for: DeviceError.require(failure.isTransient ? remaining.popFirst() : nil, or: failure))
                }
            } catch .cancelled { return } catch { await failed(attachment, error) }
        }

        private func open(_ attachment: Attachment, as child: Child) async -> (failure: DeviceError, lifetime: Duration)? {
            let deadline = watch.now().advanced(by: options.request)
            let failure = await DeviceError.failure { () async throws(DeviceError) in
                try await HIDConnection.open(attachment, in: watch, access: access(attachment), until: deadline, fallsBackToMetadata: options.fallsBackToMetadata) {
                    connection, prepared async throws(DeviceError) in
                    let services: Set<UInt64> =
                        switch Result(catching: { () throws(DeviceError) in try watch.serviceIDs(for: attachment) }) {
                        case .success(let ids): ids
                        case .failure(.inputLost): []
                        case .failure(let error): throw error
                        }
                    let session = Session(connection: connection, prepared: prepared, serviceIDs: services, refresh: options.refresh)
                    child.current.withLock { current in current = Child.Running(began: watch.now(), release: { await closing(session) }) }
                    try await body(session)
                }
            }
            let began = child.current.withLock { $0.take()?.began }
            return failure?.unexpected.map { failure in (failure, began?.duration(to: watch.now()) ?? .zero) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDDiscovery {
    public func withConnections<Prepared: Sendable>(
        access: @escaping @Sendable (Attachment) -> HIDConnection.Access<Prepared>?, options: SessionOptions = .init(), onFailure: @escaping @Sendable (Attachment, DeviceError) async -> Void,
        beforeClosing: @escaping @Sendable (Session<Prepared>) async -> Void = { _ in }, _ body: @escaping @Sendable (Session<Prepared>) async throws(DeviceError) -> Void
    ) async throws(DeviceError) {
        let supervisor = Supervisor(watch: watch, options: options, access: access, failed: onFailure, closing: beforeClosing, body: body)
        let (changes, sink) = AsyncStream<Change>.makeStream()
        try await withTaskCancellationHandler { () async throws(DeviceError) in
            try await withTaskCancellationShield { () async throws(DeviceError) in
                async let reading = DeviceError.failure { () async throws(DeviceError) in
                    defer { sink.finish() }
                    try await forEach { change async throws(DeviceError) in sink.yield(change) }
                }
                await supervisor.run(changes)
                cancel()
                try await reading?.raise()
            }
        } onCancel: {
            sink.finish()
        }
        try DeviceError.checkCancellation()
    }

    public func follow(
        refreshing policy: @escaping @Sendable () async -> DeviceRefreshPolicy, clock: some Clock<Duration> = ContinuousClock(), applying apply: @escaping @Sendable (Change) async -> Void,
        until refresh: @escaping @Sendable () async -> Bool
    ) async throws(DeviceError) { try await map { change in await apply(change) }.forEachLatest { _ in await policy().refresh(clock: clock, until: refresh) } }
}
