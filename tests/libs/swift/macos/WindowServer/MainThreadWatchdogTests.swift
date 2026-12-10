import Clocks
import CustomDump
import Foundation
import Synchronization
import Testing
import TestSupport

@testable import WindowServer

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
        let watchdog = MainThreadWatchdog(
            policy: WatchdogPolicy(checkInterval: .milliseconds(100), stallThreshold: .milliseconds(500)),
            probe: probe.pingMainThread,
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
            [MainThreadStallSample(observedLatency: .milliseconds(600), threshold: .milliseconds(500))],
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
}
