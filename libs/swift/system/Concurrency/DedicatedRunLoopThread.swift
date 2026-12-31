@unsafe @preconcurrency public import CoreFoundation
private import Dispatch
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public final class DedicatedRunLoopThread: Sendable {
    private let ready = Deferred<CFRunLoop, Never>()
    private let submissions: DispatchQueue

    public init(name: String, qualityOfService: QualityOfService = .userInitiated, stackSize: Int? = nil) {
        submissions = DispatchQueue(label: name)
        let thread = Thread { [ready] in
            let runLoop: CFRunLoop = CFRunLoopGetCurrent()
            var context = unsafe CFRunLoopSourceContext()
            unsafe context.perform = { _ in }
            let keepAlive = RunLoopSource(source: unsafe CFRunLoopSourceCreate(nil, 0, &context), runLoop: runLoop)
            ready.resolve(runLoop)
            withExtendedLifetime(keepAlive) { CFRunLoopRun() }
        }
        (thread.name, thread.qualityOfService, thread.stackSize) = (name, qualityOfService, stackSize ?? thread.stackSize)
        thread.start()
    }

    deinit { perform { CFRunLoopStop(CFRunLoopGetCurrent()) } }

    public var runLoop: CFRunLoop { ready.wait().get() }

    package func perform(_ work: @escaping @Sendable () -> Void) { submissions.async { [ready] in ready.wait().get().perform(work) } }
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

    package func run<Value: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> Value) throws(Failure) -> Value {
        let result = Deferred<Value, Failure>()
        let submit: (@escaping @Sendable () -> Void) -> Void = CFRunLoopGetCurrent() === self ? { $0() } : perform
        submit { result.resolve(with: Result(catching: work)) }
        return try result.wait().get()
    }
}
