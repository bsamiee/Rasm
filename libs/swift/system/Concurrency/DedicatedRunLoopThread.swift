@unsafe @preconcurrency public import CoreFoundation
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public final class DedicatedRunLoopThread: Sendable {
    public let runLoop: CFRunLoop

    public init(name: String, qualityOfService: QualityOfService = .userInitiated) {
        let ready = Deferred<CFRunLoop, Never>()
        let thread = Thread {
            let runLoop: CFRunLoop = CFRunLoopGetCurrent()
            var context = unsafe CFRunLoopSourceContext()
            unsafe context.perform = { _ in }
            let keepAlive = RunLoopSource(source: unsafe CFRunLoopSourceCreate(nil, 0, &context), runLoop: runLoop)
            ready.resolve(runLoop)
            withExtendedLifetime(keepAlive) { CFRunLoopRun() }
        }
        (thread.name, thread.qualityOfService) = (name, qualityOfService)
        thread.start()
        runLoop = ready.wait().get()
    }

    deinit { runLoop.perform { CFRunLoopStop(CFRunLoopGetCurrent()) } }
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
        switch CFRunLoopGetCurrent() === self {
        case true: return try work()
        case false:
            let result = Deferred<Value, Failure>()
            perform { result.resolve(with: Result(catching: work)) }
            return try result.wait().get()
        }
    }
}
