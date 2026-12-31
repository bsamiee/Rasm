@unsafe @preconcurrency public import CoreFoundation
private import Darwin
public import Foundation
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class DedicatedRunLoopThread: Sendable {
    package final class Startup: Sendable {
        private enum Phase { case open, closing, stopped }

        fileprivate let ready = Deferred<CFRunLoop, Never>()
        private let enqueue: @Sendable ((@Sendable () -> Void)?) -> Void

        package init(name: String, qualityOfService: QualityOfService = .userInitiated, stackSize: Int? = nil) {
            let pending = Mutex((work: SerialQueue<@Sendable () -> Void>(suspended: true), phase: Phase.open))
            @Sendable func finish() {
                pending.withLock { $0.phase = .stopped }
                let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, .max) { _, _ in CFRunLoopStop(CFRunLoopGetCurrent()) }
                CFRunLoopAddObserver(CFRunLoopGetCurrent(), observer, .commonModes)
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            @Sendable func schedule(on loop: CFRunLoop, starting: Bool) { sequence(state: starting) { owns in pending.withLock { $0.work.next(&owns) } }.forEach(loop.perform) }
            enqueue = { [ready] work in
                pending.withLock { held in
                    switch (held.phase, work) {
                    case (.open, let operation?): held.work.append(operation)
                    case (.open, nil):
                        held.phase = .closing
                        held.work.append(finish)
                    case (.closing, _), (.stopped, _): break
                    }
                }
                ready.result.map { loop in schedule(on: loop.get(), starting: false) }
            }
            let thread = Thread { [ready] in
                let loop: CFRunLoop = CFRunLoopGetCurrent()
                var context = unsafe CFRunLoopSourceContext()
                unsafe context.perform = { _ in }
                let source = RunLoopSource(source: unsafe CFRunLoopSourceCreate(nil, 0, &context), runLoop: loop)
                ready.resolve(loop)
                schedule(on: loop, starting: true)
                withExtendedLifetime(source) { while pending.withLock({ $0.phase != .stopped }) { CFRunLoopRun() } }
            }
            (thread.name, thread.qualityOfService) = (name, qualityOfService)
            stackSize.flatMap { size in
                let page = Int(getpagesize())
                return size > 0 && size <= Int.max - (page - 1) ? max(Int(PTHREAD_STACK_MIN), (size + page - 1) / page * page) : nil
            }.map { size in thread.stackSize = size }
            thread.start()
        }

        deinit { stop() }

        package func perform(_ work: @escaping @Sendable () -> Void) { enqueue(work) }
        package func stop() { enqueue(nil) }

    }

    private let startup: Startup
    public let runLoop: CFRunLoop

    @available(*, noasync) public init(name: String, qualityOfService: QualityOfService = .userInitiated, stackSize: Int? = nil) {
        startup = Startup(name: name, qualityOfService: qualityOfService, stackSize: stackSize)
        runLoop = startup.ready.wait().get()
    }

    public init(name: String, qualityOfService: QualityOfService = .userInitiated, stackSize: Int? = nil) async {
        startup = Startup(name: name, qualityOfService: qualityOfService, stackSize: stackSize)
        runLoop = await startup.ready.wait().get()
    }
}

@safe package struct RunLoopSource: ~Copyable, Sendable {
    private let source: CFRunLoopSource
    private let runLoop: CFRunLoop
    private let mode: CFRunLoopMode

    package init(source: CFRunLoopSource, runLoop: CFRunLoop, mode: CFRunLoopMode = .commonModes) {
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

extension CFRunLoop {
    package func perform(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(self, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(self)
    }

    @available(*, noasync) package func run<Value: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> Value) throws(Failure) -> Value {
        let result = Deferred<Value, Failure>()
        let submit: (@escaping @Sendable () -> Void) -> Void = CFRunLoopGetCurrent() === self ? { $0() } : perform
        submit { result.resolve(with: Result(catching: work)) }
        return try result.wait().get()
    }
}
