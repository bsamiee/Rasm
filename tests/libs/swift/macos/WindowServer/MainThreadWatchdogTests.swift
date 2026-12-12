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
    private let delay: Duration
    private let clock: TestClock<Duration>

    init(clock: TestClock<Duration>, delay: Duration) { (self.clock, self.delay) = (clock, delay) }

    func pingMainThread(_ answer: @escaping @Sendable () -> Void) {
        Task { [clock, delay] in
            try? await clock.sleep(for: delay)
            answer()
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite struct MainThreadWatchdogTests {
    @Test func stripsPointerAuthenticationBitsToCanonical47BitUserAddress() {
        let tagged: UInt64 = 0x8003_8001_2345_6789
        let stripped = MainThreadWatchdog.stripPointerAuthentication(tagged)
        expectNoDifference(stripped, 0x0000_0001_2345_6789)
    }

    @Test func emitsStallSampleWhenMainThreadPingExceedsThreshold() async {
        let clock = TestClock()
        let probe = ControlledHeartbeatProbe(clock: clock, delay: .milliseconds(600))
        let frames = [StackFrame(address: 0x1234, symbol: "main", image: "WindowServer", offset: 4)]
        let watchdog = MainThreadWatchdog(interval: .milliseconds(100), threshold: .milliseconds(500), ping: probe.pingMainThread, sampler: { _ in frames })
        let stream = watchdog.samples(clock: clock)
        let consumer = Task { await stream.first { _ in true } }

        await clock.advance(by: .milliseconds(100))
        await clock.advance(by: .milliseconds(600))
        let sample = await consumer.value

        expectNoDifference(sample, MainThreadStallSample(observedLatency: .milliseconds(500), threshold: .milliseconds(500), frames: frames))
    }

    @Test func honorsSubTenMillisecondIntervalsAndStopsEmittingOnceRecovered() async {
        let clock = TestClock()
        let probe = ControlledHeartbeatProbe(clock: clock, delay: .milliseconds(6))
        let watchdog = MainThreadWatchdog(interval: .milliseconds(4), threshold: .milliseconds(5), ping: probe.pingMainThread)
        let stream = watchdog.samples(clock: clock)
        let consumer = Task { await stream.first { _ in true } }

        await clock.advance(by: .milliseconds(4))
        await clock.advance(by: .milliseconds(6))
        let sample = await consumer.value

        expectNoDifference(sample, MainThreadStallSample(observedLatency: .milliseconds(6), threshold: .milliseconds(5), frames: []))
    }

    @Test func sampleThreadCapturesRealFramesForBackgroundThreadAndIgnoresNullPort() {
        expectNoDifference(MainThreadWatchdog.sampleThread(0), [])

        let (published, released) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let port = Mutex<UInt32>(0)
        let worker = Thread {
            port.withLock { current in current = unsafe pthread_mach_thread_np(pthread_self()) }
            published.signal()
            released.wait()
        }
        worker.start()
        published.wait()
        let frames = MainThreadWatchdog.sampleThread(port.withLock { current in current }, maxFrames: 16)
        released.signal()

        #if arch(arm64)
            #expect(!frames.isEmpty)
            #expect(frames.allSatisfy { frame in frame.address != 0 })
        #endif
    }
}
