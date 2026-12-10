import CasePathsCore
import Clocks
import CustomDump
import Diagnostics
import Foundation
import Processes
import Synchronization
import System
import Testing

@testable import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct LifetimeTests {
    @Test
    func emitsSignaledExitAndStopsWhenNoCrashReportArrives() async {
        let clock = TestClock()
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(
            exits: exits,
            terminated: terminated,
            subject: "worker",
            reportLookup: { nil },
            clock: clock,
        )
        let collected = Task {
            await lifetime.reduce(into: [InstanceState]()) { states, state in states.append(state) }
        }
        exitSink.yield(.success(.exited(.signaled(SIGTERM), detail: [])))
        exitSink.finish()
        await clock.advance(by: .seconds(5))
        let states = await collected.value
        let ends: [ProcessExit?] = states.map { state in state[case: \.exited]?.exit }
        expectNoDifference(ends, [.exited(.signaled(SIGTERM), detail: []), .exited(.signaled(SIGTERM), detail: [])])
    }

    @Test
    func attachesCrashReportWhenReportAppearsAfterInitialBackoff() async throws {
        let clock = TestClock()
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let polls = Mutex(0)
        let sampleURL = URL(filePath: "/tmp/crash-sample.ips")
        let report = CrashReport(
            url: sampleURL,
            kind: .crash,
            date: Date(timeIntervalSince1970: 1_700_000_000),
            pid: 501,
            launched: nil,
            name: "Worker",
            executable: nil,
            coalition: nil,
            bundleIdentifier: "com.example.worker",
            event: nil,
            exception: nil,
            termination: nil,
            applicationSpecificInformation: nil,
            virtualMemoryRegionInfo: nil,
            faultingThread: nil,
        )
        let lifetime = InstanceState.lifetime(
            exits: exits,
            terminated: terminated,
            subject: "worker",
            reportLookup: {
                let attempt = polls.withLock { count -> Int in
                    count += 1
                    return count
                }
                return attempt >= 2 ? .success(report) : nil
            },
            clock: clock,
        )
        let collected = Task {
            await lifetime.reduce(into: [InstanceState]()) { states, state in states.append(state) }
        }
        exitSink.yield(.success(.exited(.signaled(SIGABRT), detail: [])))
        exitSink.finish()
        await clock.advance(by: .milliseconds(300))
        let states = await collected.value
        let reports = states.compactMap { state in state[case: \.exited]?.report }
        let matched = try #require(reports.first)
        expectNoDifference(try matched.get(), report)
    }

    @Test
    func emitsFailedStateWhenExitWaitFails() async {
        let clock = TestClock()
        let (exits, exitSink) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, _) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(
            exits: exits,
            terminated: terminated,
            subject: "worker",
            reportLookup: { nil },
            clock: clock,
        )
        let collected = Task {
            await lifetime.reduce(into: [InstanceState]()) { states, state in states.append(state) }
        }
        exitSink.yield(.failure(.noSuchProcess))
        exitSink.finish()
        let states = await collected.value
        expectNoDifference(states, [.failed(failure: AutomationError(subject: "worker", reason: .system(.noSuchProcess)))])
    }

    @Test
    func fallsBackToUnobservedExitWhenTerminationArrivesBeforeExitCode() async {
        let clock = TestClock()
        let (exits, _) = AsyncStream<Result<ProcessExit, Errno>>.makeStream()
        let (terminated, termSink) = AsyncStream<Bool>.makeStream()
        let lifetime = InstanceState.lifetime(
            exits: exits,
            terminated: terminated,
            subject: "worker",
            reportLookup: { nil },
            clock: clock,
        )
        let collected = Task {
            await lifetime.reduce(into: [InstanceState]()) { states, state in states.append(state) }
        }
        termSink.yield(true)
        termSink.finish()
        await clock.advance(by: .seconds(5))
        let states = await collected.value
        let ends: [ProcessExit?] = states.map { state in state[case: \.exited]?.exit }
        expectNoDifference(ends, [.unobserved(nil), .unobserved(nil)])
    }
}
