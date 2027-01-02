internal import CDarwin.Backtrace
internal import Concurrency
internal import CoreFoundation
internal import Darwin
internal import Dispatch
internal import MemberwiseInit
public import Processes
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct MainThreadWatchdog: Sendable {
    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public var threshold: Duration = .milliseconds(500)
        public var maximumFrames = 64
        public var bufferedStalls = 8
    }

    public struct Stall: Equatable, Sendable {
        public enum Phase: Equatable, Sendable {
            case blocked([StackFrame])
            case ended
        }

        public let phase: Phase
        public let duration: Duration
    }

    private static let queue = DispatchSerialQueue(label: String(reflecting: Self.self), qos: .userInitiated)

    private let configuration: Configuration
    private let thread: thread_act_t
    private let stack: Range<UInt>?

    @MainActor public init(_ configuration: Configuration = .init()) {
        let main = unsafe pthread_self()
        let thread = unsafe pthread_mach_thread_np(main)
        let end = unsafe UInt(bitPattern: pthread_get_stackaddr_np(main))
        let size = unsafe pthread_get_stacksize_np(main)
        self.init(configuration, thread: thread, stackEnd: end, stackSize: size)
    }

    init(_ configuration: Configuration, thread: thread_act_t, stackEnd: UInt?, stackSize: Int) {
        self.configuration = configuration
        self.thread = thread
        stack =
            switch (thread, stackEnd) {
            case (1 ..< .max, let end?) where configuration.maximumFrames > 0 && stackSize > 0 && end >= UInt(stackSize): end - UInt(stackSize)..<end
            case _: nil
            }
    }

    public func stalls(clock: some Clock<Duration> = SuspendingClock()) -> AsyncStream<Stall> {
        let work = MainThreadWork(clock: clock)
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeTimers, .beforeWaiting]
        nonisolated(unsafe) let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, .max) { _, activity in work.enter(activity) }
        unsafe CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return work.stalls(
            over: configuration.threshold, on: Self.queue, buffering: configuration.bufferedStalls,
            sampling: { backtrace(collect: { thread, start, end, addresses in thread_suspended_backtrace(thread, start, end, &addresses) }, symbolicate: StackFrame.init(address:)) },
            onTermination: { unsafe CFRunLoopObserverInvalidate(observer) })
    }

    func backtrace(collect: (thread_act_t, UInt, UInt, inout MutableSpan<UInt>?) -> Int, symbolicate: (UInt) -> StackFrame) -> [StackFrame] {
        stack.map { stack in
            var addresses = [UInt](repeating: 0, count: configuration.maximumFrames)
            var buffer: MutableSpan<UInt>? = addresses.mutableSpan
            let count = collect(thread, stack.lowerBound, stack.upperBound, &buffer)
            return addresses.prefix(count).map(symbolicate)
        } ?? []
    }
}

final class MainThreadWork<Measure: Clock<Duration>>: Sendable {
    private struct State {
        var start: Measure.Instant?
        var hasGoneRound = false
        var change: Deferred<Measure.Instant, Never>?

        mutating func nextChange() -> Deferred<Measure.Instant, Never> {
            let next = change ?? Deferred()
            change = next
            return next
        }
    }

    private let clock: Measure
    private let state: Mutex<State>

    init(clock: Measure) {
        self.clock = clock
        state = Mutex(State(start: clock.now))
    }

    func enter(_ activity: CFRunLoopActivity) {
        let now = clock.now
        let changed = state.withLock { held -> Deferred<Measure.Instant, Never>? in
            let hadGoneRound = held.hasGoneRound
            held.hasGoneRound = activity == .beforeTimers
            switch (activity, held.start) {
            case (.beforeTimers, _?) where !hadGoneRound: return nil
            case _:
                held.start = activity == .beforeWaiting ? nil : now
                return held.change.take()
            }
        }
        changed?.resolve(now)
    }

    func stalls(
        over threshold: Duration, on executor: any TaskExecutor, buffering capacity: Int = MainThreadWatchdog.Configuration().bufferedStalls, sampling sample: @escaping @Sendable () -> [StackFrame],
        onTermination finish: @escaping @Sendable () -> Void = {}
    ) -> AsyncStream<MainThreadWatchdog.Stall> {
        let (stalls, found) = AsyncStream<MainThreadWatchdog.Stall>.makeStream(bufferingPolicy: .bufferingNewest(max(0, capacity)))
        let watching = Task(executorPreference: executor) { [self, clock] in
            defer {
                finish()
                found.finish()
            }
            let turns = AsyncStream(unfolding: { self.state.withLock { held in (held.start, held.nextChange()) } })
            try await turns.compactMap { start, change -> (Measure.Instant, Duration, Deferred<Measure.Instant, Never>)? in
                switch start {
                case let start? where threshold > .zero:
                    try await clock.sleep(until: start.advanced(by: threshold), tolerance: threshold / 10)
                    return self.elapsed(since: start, until: change).map { (start, $0, change) }
                case .some, nil:
                    _ = try await change.value()
                    return nil
                }
            }.forEach { start, elapsed, change in
                found.yield(.init(phase: .blocked(sample()), duration: elapsed))
                let end = try await change.value()
                found.yield(.init(phase: .ended, duration: start.duration(to: end)))
            }
        }
        found.onTermination = { _ in watching.cancel() }
        return stalls
    }

    private func elapsed(since start: Measure.Instant, until change: Deferred<Measure.Instant, Never>) -> Duration? {
        let elapsed = start.duration(to: clock.now)
        return state.withLock { held in held.change === change ? elapsed : nil }
    }
}
