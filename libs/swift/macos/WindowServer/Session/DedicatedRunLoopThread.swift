internal import Concurrency
@unsafe @preconcurrency public import CoreFoundation
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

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
        switch port {
        case let port?: CFMachPortInvalidate(port)
        case nil: ()
        }
        CFRunLoopRemoveSource(runLoop, source, mode)
        CFRunLoopWakeUp(runLoop)
    }
}

public final class DedicatedRunLoopThread: Sendable {
    public static let accessibilityObservers = DedicatedRunLoopThread(name: "WindowServer.ax.observers", qualityOfService: .userInitiated)
    public static let eventTaps = DedicatedRunLoopThread(name: "WindowServer.eventtap", qualityOfService: .userInteractive)
    public static let notifications = DedicatedRunLoopThread(name: "WindowServer.notifications", qualityOfService: .userInitiated)

    public let runLoop: CFRunLoop

    public init(name: String, qualityOfService: QualityOfService = .userInitiated) {
        let started = Deferred<CFRunLoop, Never>()
        let thread = Thread {
            var context = unsafe CFRunLoopSourceContext()
            let keepAlive = RunLoopSource(source: unsafe CFRunLoopSourceCreate(nil, 0, &context), runLoop: CFRunLoopGetCurrent())
            started.resolve(CFRunLoopGetCurrent())
            withExtendedLifetime(keepAlive) { CFRunLoopRun() }
        }
        (thread.name, thread.qualityOfService) = (name, qualityOfService)
        thread.start()
        runLoop = started.wait().get()
    }

    deinit { stop() }

    public func stop() { runLoop.perform { CFRunLoopStop(CFRunLoopGetCurrent()) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CFRunLoop {
    public func perform(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(self, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(self)
    }

    public func run<Value: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> Value) throws(Failure) -> Value {
        let finished = Deferred<Value, Failure>()
        let run: @Sendable () -> Void = { finished.resolve(with: Result(catching: work)) }
        CFRunLoopGetCurrent() === self ? run() : perform(run)
        return try finished.wait().get()
    }
}
