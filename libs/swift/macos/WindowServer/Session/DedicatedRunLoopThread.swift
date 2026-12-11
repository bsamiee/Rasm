@unsafe @preconcurrency public import CoreFoundation
public import Foundation
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class DedicatedRunLoopThread: Sendable {
    // --- [STARTUP]

    private final class StartupLatch: Sendable {
        private struct State: Sendable {
            var ready = false
            var loop: CFRunLoop?
        }

        private let condition = NSCondition()
        private let state = Mutex(State())

        func publish(_ runLoop: CFRunLoop?) {
            condition.lock()
            state.withLock { current in
                current.loop = runLoop
                current.ready = true
            }
            condition.signal()
            condition.unlock()
        }

        func wait() -> CFRunLoop? {
            condition.lock()
            while !state.withLock(\.ready) {
                condition.wait()
            }
            let resolved = state.withLock(\.loop)
            condition.unlock()
            return resolved
        }
    }

    // --- [PROPERTIES]

    public let runLoop: CFRunLoop
    private let stopped = Mutex(false)

    // --- [INITIALIZATION]

    public init?(name: String, qualityOfService: QualityOfService = .userInitiated) {
        let latch = StartupLatch()
        let thread = Thread {
            guard let currentLoop = CFRunLoopGetCurrent() else {
                latch.publish(nil)
                return
            }
            var sourceContext = unsafe CFRunLoopSourceContext()
            let keepAlive = unsafe CFRunLoopSourceCreate(nil, 0, &sourceContext).map { source in
                RunLoopSource(source: source, runLoop: currentLoop)
            }
            latch.publish(currentLoop)
            withExtendedLifetime(keepAlive) {
                CFRunLoopRun()
            }
        }
        thread.name = name
        thread.qualityOfService = qualityOfService
        thread.start()
        guard let startedLoop = latch.wait() else { return nil }
        runLoop = startedLoop
    }

    deinit {
        stop()
    }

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
