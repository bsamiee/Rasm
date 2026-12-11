internal import Clocks
internal import CustomDump
internal import Darwin
internal import Foundation
internal import Synchronization
internal import Testing
internal import TestSupport

@testable internal import WindowServer

// --- [DOUBLES] -------------------------------------------------------------------------

private final class ControlledHeartbeatProbe: Sendable {
    private let delay: Mutex<Duration>
    private let clock: TestClock<Duration>

    init(clock: TestClock<Duration>, delay: Duration = .zero) {
        self.clock = clock
        self.delay = Mutex(delay)
    }

    func setDelay(_ newDelay: Duration) {
        delay.withLock { current in current = newDelay }
    }

    func pingMainThread() async -> Bool {
        let sleepDuration = delay.withLock { current in current }
        if sleepDuration > .zero {
            do {
                try await clock.sleep(for: sleepDuration)
            } catch {
                return false
            }
        }
        return true
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite
struct MainThreadWatchdogTests {
    @Test
    func stripsPointerAuthenticationBitsToCanonical47BitUserAddress() {
        let tagged: UInt64 = 0x8003_8001_2345_6789
        let stripped = MainThreadWatchdog.stripPointerAuthentication(tagged)
        expectNoDifference(stripped, 0x0000_0001_2345_6789)
    }

    @Test
    func emitsStallSampleWhenMainThreadPingExceedsThreshold() async {
        let clock = TestClock()
        let probe = ControlledHeartbeatProbe(clock: clock, delay: .milliseconds(600))
        let frames = [StackFrame(address: 0x1234, symbol: "main", image: "WindowServer", offset: 4)]
        let watchdog = MainThreadWatchdog(
            policy: WatchdogPolicy(checkInterval: .milliseconds(100), stallThreshold: .milliseconds(500)),
            probe: probe.pingMainThread,
            sampler: { _ in frames },
        )

        let stream = watchdog.samples(clock: clock)
        let received = Mutex<[MainThreadStallSample]>([])
        let consumer = Task {
            for await sample in stream {
                received.withLock { items in items.append(sample) }
                break
            }
        }

        await clock.advance(by: .milliseconds(100))
        await clock.advance(by: .milliseconds(600))
        await consumer.value

        let samples = received.withLock { $0 }
        expectNoDifference(
            samples,
            [MainThreadStallSample(observedLatency: .milliseconds(600), threshold: .milliseconds(500), frames: frames)],
        )
        watchdog.stop()
    }

    @Test
    func honorsSubTenMillisecondIntervalsAndStopsEmittingOnceRecovered() async {
        let clock = TestClock()
        let probe = ControlledHeartbeatProbe(clock: clock, delay: .milliseconds(6))
        let watchdog = MainThreadWatchdog(
            policy: WatchdogPolicy(checkInterval: .milliseconds(4), stallThreshold: .milliseconds(5)),
            probe: probe.pingMainThread,
        )
        let collected = Mutex<[MainThreadStallSample]>([])
        let consumer = Task {
            for await sample in watchdog.samples(clock: clock) {
                collected.withLock { items in items.append(sample) }
                if collected.withLock(\.count) == 1 {
                    break
                }
            }
        }
        await clock.advance(by: .milliseconds(4))
        await clock.advance(by: .milliseconds(6))
        await consumer.value

        expectNoDifference(
            collected.withLock { $0 },
            [MainThreadStallSample(observedLatency: .milliseconds(6), threshold: .milliseconds(5))],
        )
        watchdog.stop()
    }

    @Test
    func sampleThreadCapturesRealFramesForBackgroundThreadAndIgnoresNullPort() {
        expectNoDifference(MainThreadWatchdog.sampleThread(0), [])

        let ready = NSCondition()
        let state = Mutex<(port: UInt32, done: Bool)>((0, false))
        let worker = Thread {
            let port = unsafe pthread_mach_thread_np(pthread_self())
            ready.lock()
            state.withLock { current in current.port = port }
            ready.signal()
            while !state.withLock(\.done) {
                ready.wait()
            }
            ready.unlock()
        }
        worker.start()

        ready.lock()
        while state.withLock({ (current: inout (port: UInt32, done: Bool)) -> Bool in current.port == 0 }) {
            ready.wait()
        }
        let port = state.withLock(\.port)
        ready.unlock()

        let frames = MainThreadWatchdog.sampleThread(port, maxFrames: 16)

        ready.lock()
        state.withLock { current in current.done = true }
        ready.signal()
        ready.unlock()

        #if arch(arm64)
            #expect(!frames.isEmpty)
            #expect(frames.allSatisfy { frame in frame.address != 0 })
        #endif
    }
}
