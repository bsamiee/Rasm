internal import CDarwin.Backtrace
internal import Concurrency
internal import CoreFoundation
internal import Darwin
internal import Dispatch
internal import Foundation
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
    private let stackEnd: UInt

    @MainActor public init(_ configuration: Configuration = .init()) {
        self.configuration = configuration
        thread = unsafe pthread_mach_thread_np(pthread_self())
        stackEnd = unsafe UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
    }

    public func stalls(clock: some Clock<Duration> = SuspendingClock()) -> AsyncStream<Stall> {
        let work = MainThreadWork(clock: clock)
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeTimers, .beforeWaiting]
        nonisolated(unsafe) let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, .max) { _, activity in work.enter(activity) }
        unsafe CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return work.stalls(over: configuration.threshold, on: Self.queue, buffering: configuration.bufferedStalls, sampling: backtrace) { unsafe CFRunLoopObserverInvalidate(observer) }
    }

    private func backtrace() -> [StackFrame] {
        var addresses = [UInt](repeating: 0, count: max(0, configuration.maximumFrames))
        var buffer: MutableSpan<UInt>? = addresses.mutableSpan
        let count = thread_suspended_backtrace(thread, stackEnd, &buffer)
        return addresses.prefix(count).map(StackFrame.init(address:))
    }
}

final class MainThreadWork<Measure: Clock<Duration>>: Sendable {
    private struct State {
        var start: Measure.Instant?
        var changed: Measure.Instant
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
        let now = clock.now
        self.clock = clock
        state = Mutex(State(start: now, changed: now))
    }

    // --- [RUN_LOOP]

    func enter(_ activity: CFRunLoopActivity) {
        let now = clock.now
        let changed = state.withLock { held -> Deferred<Measure.Instant, Never>? in
            let start: Measure.Instant? =
                switch (activity, held.hasGoneRound) {
                case (.beforeWaiting, _): nil
                case (.beforeTimers, false): held.start ?? now
                case (_, _): now
                }
            held.hasGoneRound = activity == .beforeTimers
            switch held.start {
            case start: return nil
            case _:
                (held.start, held.changed) = (start, now)
                return held.change.take()
            }
        }
        changed?.resolve(now)
    }

    private func change(from start: Measure.Instant?) async -> Measure.Instant? {
        let (changed, next) = state.withLock { held in held.start == start ? (held.changed, held.nextChange()) : (held.changed, nil) }
        return switch await next?.outcome() {
        case .success(let instant)?: instant
        case nil: next == nil && !Task.isCancelled ? changed : nil
        }
    }

    // --- [STALLS]

    func stalls(
        over threshold: Duration, on executor: any TaskExecutor, buffering capacity: Int = MainThreadWatchdog.Configuration().bufferedStalls, sampling sample: @escaping @Sendable () -> [StackFrame],
        onTermination finish: @escaping @Sendable () -> Void = {}
    ) -> AsyncStream<MainThreadWatchdog.Stall> {
        let (stalls, found) = AsyncStream<MainThreadWatchdog.Stall>.makeStream(bufferingPolicy: .bufferingNewest(max(0, capacity)))
        let watching = Task(executorPreference: executor) { [self, clock] in
            await AsyncStream { await self.change(from: nil) }.prefix { start in
                switch await Result(catching: { try await clock.sleep(until: start.advanced(by: threshold), tolerance: threshold / 10) }) {
                case .success: true
                case .failure: false
                }
            }.filter { start in self.state.withLock { $0.start == start } }.forEach { start in
                found.yield(.init(phase: .blocked(sample()), duration: start.duration(to: clock.now)))
                switch await change(from: start) {
                case let end?: found.yield(.init(phase: .ended, duration: start.duration(to: end)))
                case nil: ()
                }
            }
            found.finish()
        }
        found.onTermination = { _ in
            watching.cancel()
            finish()
        }
        return stalls
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StackFrame {
    fileprivate init(address: UInt) {
        var info = unsafe Dl_info()
        _ = unsafe dladdr(UnsafeRawPointer(bitPattern: address), &info)
        let start = { (pointer: UnsafeMutableRawPointer?) in address - min(address, UInt(bitPattern: pointer)) }
        unsafe self.init(
            image: info.dli_fname.map { path in unsafe URL(filePath: String(cString: path)).lastPathComponent }, imageOffset: UInt64(start(info.dli_fbase)),
            symbol: info.dli_sname.map { name in unsafe String(cString: name) }, symbolLocation: info.dli_sname.map { _ in unsafe UInt64(start(info.dli_saddr)) })
    }
}
