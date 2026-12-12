internal import Concurrency
@unsafe @preconcurrency public import CoreFoundation
public import Foundation
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class DedicatedRunLoopThread: Sendable {
    // --- [PROPERTIES]

    public let runLoop: CFRunLoop
    private let stopped = Mutex(false)

    // --- [INITIALIZATION]

    public init?(name: String, qualityOfService: QualityOfService = .userInitiated) {
        let started = BlockingSlot<CFRunLoop?>()
        let thread = Thread {
            guard let currentLoop = CFRunLoopGetCurrent() else {
                started.deliver(nil)
                return
            }
            var sourceContext = unsafe CFRunLoopSourceContext()
            let keepAlive = unsafe CFRunLoopSourceCreate(nil, 0, &sourceContext).map { source in RunLoopSource(source: source, runLoop: currentLoop) }
            started.deliver(currentLoop)
            withExtendedLifetime(keepAlive) { CFRunLoopRun() }
        }
        thread.name = name
        thread.qualityOfService = qualityOfService
        thread.start()
        guard let startedLoop = started.wait() else { return nil }
        runLoop = startedLoop
    }

    deinit { stop() }

    // --- [OPERATIONS]

    public func perform(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(runLoop)
    }

    public func stop() {
        let shouldStop = stopped.withLock { alreadyStopped -> Bool in
            guard !alreadyStopped else { return false }
            alreadyStopped = true
            return true
        }
        guard shouldStop else { return }
        let loop = runLoop
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(loop) }
        CFRunLoopWakeUp(runLoop)
    }
}
