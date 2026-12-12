internal import Concurrency
@unsafe @preconcurrency package import CoreFoundation
package import Foundation

// --- [SERVICES] ------------------------------------------------------------------------

@safe package struct RunLoopSource: ~Copyable, Sendable {
    private let source: CFRunLoopSource
    private let runLoop: CFRunLoop
    private let mode: CFRunLoopMode
    private let port: CFMachPort?

    package init(source: CFRunLoopSource, runLoop: CFRunLoop, mode: CFRunLoopMode = .commonModes, port: CFMachPort? = nil) {
        (self.source, self.runLoop, self.mode, self.port) = (source, runLoop, mode, port)
        CFRunLoopAddSource(runLoop, source, mode)
        CFRunLoopWakeUp(runLoop)
    }

    deinit {
        _ = port.map(CFMachPortInvalidate)
        CFRunLoopRemoveSource(runLoop, source, mode)
        CFRunLoopWakeUp(runLoop)
    }
}

package final class DedicatedRunLoopThread: Sendable {
    // --- [LIFECYCLE]

    package let runLoop: CFRunLoop

    package init(name: String, qualityOfService: QualityOfService = .userInitiated) {
        runLoop = BlockingSlot<CFRunLoop>.wait { deliver in
            let thread = Thread {
                var context = unsafe CFRunLoopSourceContext()
                let keepAlive = RunLoopSource(source: unsafe CFRunLoopSourceCreate(nil, 0, &context), runLoop: CFRunLoopGetCurrent())
                deliver(CFRunLoopGetCurrent())
                withExtendedLifetime(keepAlive) { CFRunLoopRun() }
            }
            (thread.name, thread.qualityOfService) = (name, qualityOfService)
            thread.start()
        }
    }

    deinit { stop() }

    package func stop() { runLoop.perform { CFRunLoopStop(CFRunLoopGetCurrent()) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CFRunLoop {
    package func perform(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(self, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(self)
    }

    package func run<Value: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> Value) throws(Failure) -> Value {
        let outcome: Result<Value, Failure> =
            CFRunLoopGetCurrent() === self ? Result(catching: work) : BlockingSlot<Result<Value, Failure>>.wait { deliver in perform { deliver(Result(catching: work)) } }
        return try outcome.get()
    }
}
