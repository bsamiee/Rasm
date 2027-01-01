@unsafe @preconcurrency public import CoreFoundation
private import Darwin
public import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class DedicatedRunLoopThread: SerialExecutor {
    package final class Startup: Sendable {
        fileprivate let ready = Deferred<CFRunLoop, Never>()
        private let enqueue: @Sendable ((@Sendable () -> Void)?) -> Void

        package init(name: String, qualityOfService: QualityOfService = .userInitiated, stackSize: Int? = nil) {
            let pending = Mutex((work: SerialQueue<@Sendable () -> Void>(suspended: true), closing: false, observer: CFRunLoopObserver?.none))
            @Sendable func advance() {
                var owns = true
                pending.withLock { $0.work.next(&owns) }?()
            }
            @Sendable func finish() {
                let loop: CFRunLoop = CFRunLoopGetCurrent()
                let activities: CFRunLoopActivity = [.beforeSources, .beforeWaiting]
                let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, .max) { _, _ in CFRunLoopStop(CFRunLoopGetCurrent()) }
                CFRunLoopAddObserver(loop, observer, .commonModes)
                CFRunLoopStop(loop)
                pending.withLock { $0.observer = observer }
            }
            enqueue = { [ready] work in
                let operation = work ?? finish
                let schedule: @Sendable () -> Void = {
                    ready.result?.get().perform {
                        advance()
                        operation()
                    }
                }
                pending.withLock { held in
                    defer { held.closing = held.closing || work == nil }
                    return held.closing ? nil : held.work.begin(schedule)
                }?()
            }
            let thread = Thread { [ready] in
                let loop: CFRunLoop = CFRunLoopGetCurrent()
                var context = unsafe CFRunLoopSourceContext()
                unsafe context.perform = { _ in }
                let source = RunLoopSource(source: unsafe CFRunLoopSourceCreate(nil, 0, &context), runLoop: loop)
                ready.resolve(loop)
                advance()
                withExtendedLifetime(source) { while pending.withLock({ $0.observer == nil }) { autoreleasepool { CFRunLoopRun() } } }
                pending.withLock { CFRunLoopObserverInvalidate($0.observer.take()) }
            }
            (thread.name, thread.qualityOfService) = (name, qualityOfService)
            thread.stackSize =
                stackSize.flatMap { size in size > 0 && size <= NSRoundDownToMultipleOfPageSize(.max) ? NSRoundUpToMultipleOfPageSize(max(size, Int(PTHREAD_STACK_MIN))) : nil } ?? thread.stackSize
            thread.start()
        }

        deinit { stop() }

        package func perform(_ work: @escaping @Sendable () -> Void) { enqueue(work) }
        package func stop() { enqueue(nil) }
    }

    private let startup: Startup
    fileprivate let jobs = Mutex(SerialQueue<UnownedJob>())
    public let runLoop: CFRunLoop

    @available(*, noasync) public init(name: String, qualityOfService: QualityOfService = .userInitiated, stackSize: Int? = nil) {
        startup = Startup(name: name, qualityOfService: qualityOfService, stackSize: stackSize)
        runLoop = startup.ready.wait().get()
    }

    public init(name: String, qualityOfService: QualityOfService = .userInitiated, stackSize: Int? = nil) async {
        startup = Startup(name: name, qualityOfService: qualityOfService, stackSize: stackSize)
        runLoop = await startup.ready.wait().get()
    }

    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        jobs.withLock { $0.begin(job) }?.schedule(on: self)
    }

    public func isIsolatingCurrentContext() -> Bool? { runLoop.isCurrent }
    public func checkIsolated() { precondition(runLoop.isCurrent) }

    public func perform(_ work: @escaping @Sendable () -> Void) { runLoop.submit(work) { _ in extendLifetime(self) } }

    @available(*, noasync) public func run<Value: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> Value) throws(Failure) -> Value {
        defer { extendLifetime(self) }
        return try runLoop.run(work)
    }

    public func run<Value: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> Value) async throws(Failure) -> Value {
        defer { extendLifetime(self) }
        return try await runLoop.run(work)
    }
}

@safe public struct RunLoopSource: ~Copyable, Sendable {
    private let source: CFRunLoopSource
    private let runLoop: CFRunLoop
    private let mode: CFRunLoopMode

    public init(source: CFRunLoopSource, runLoop: CFRunLoop, mode: CFRunLoopMode = .commonModes) {
        (self.source, self.runLoop, self.mode) = (source, runLoop, mode)
        CFRunLoopAddSource(runLoop, source, mode)
        CFRunLoopWakeUp(runLoop)
    }

    deinit {
        CFRunLoopRemoveSource(runLoop, source, mode)
        CFRunLoopWakeUp(runLoop)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UnownedJob {
    fileprivate func schedule(on thread: DedicatedRunLoopThread) {
        thread.runLoop.submit(
            { unsafe runSynchronously(on: thread.asUnownedSerialExecutor()) },
            then: { _ in
                var owns = true
                thread.jobs.withLock { $0.next(&owns) }?.schedule(on: thread)
            })
    }
}

extension CFRunLoop {
    fileprivate var isCurrent: Bool { CFRunLoopGetCurrent() === self }

    fileprivate func submit<Value: Sendable, Failure: Error>(
        in mode: CFRunLoopMode = .commonModes, _ work: @escaping @Sendable () throws(Failure) -> Value, then complete: @escaping @Sendable (Result<Value, Failure>) -> Void
    ) {
        CFRunLoopPerformBlock(self, mode.rawValue) { complete(autoreleasepool { Result(catching: work) }) }
        CFRunLoopWakeUp(self)
    }

    public func perform(in mode: CFRunLoopMode = .commonModes, _ work: @escaping @Sendable () -> Void) { submit(in: mode, work) { _ in } }

    @available(*, noasync) public func run<Value: Sendable, Failure: Error>(in mode: CFRunLoopMode = .commonModes, _ work: @escaping @Sendable () throws(Failure) -> Value) throws(Failure) -> Value {
        func submitAndWait() throws(Failure) -> Value {
            let result = Deferred<Value, Failure>()
            submit(in: mode, work) { result.resolve(with: $0) }
            return try result.wait().get()
        }
        return try isCurrent ? autoreleasepool(invoking: work) : submitAndWait()
    }

    public func run<Value: Sendable, Failure: Error>(in mode: CFRunLoopMode = .commonModes, _ work: @escaping @Sendable () throws(Failure) -> Value) async throws(Failure) -> Value {
        isCurrent ? try autoreleasepool(invoking: work) : try await withCheckedThrowingContinuation { (next: CheckedContinuation<Value, Failure>) in submit(in: mode, work) { next.resume(with: $0) } }
    }
}
