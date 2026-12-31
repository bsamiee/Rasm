internal import CustomDump
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let (first, reused) = (ProcessInstance(pid: 42, started: 100), ProcessInstance(pid: 42, started: 200))

private let neighbors: [(earlier: Result<ProcessInstance?, ApplicationError>, later: Result<ProcessInstance?, ApplicationError>, repeats: Bool)] = [
    (.success(first), .success(first), true), (.success(nil), .success(nil), true), (.success(first), .success(reused), false), (.success(first), .success(nil), false),
    (.failure(.refused), .failure(.refused), false), (.success(first), .failure(.refused), false), (.failure(.refused), .success(first), false)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct RunningApplicationTests {

    // --- [OBSERVATION]

    @Test(arguments: neighbors) func onlyTheSameLifetimeReadTwiceIsARepeat(earlier: Result<ProcessInstance?, ApplicationError>, later: Result<ProcessInstance?, ApplicationError>, repeats: Bool) {
        #expect(RunningApplication.sameProcess(earlier, later) == repeats)
    }

    @Test @MainActor func aRegistrationEndsOnceItsReaderLeavesOrNobodyReads() async {
        func registered(ending invalidated: Confirmation) -> AsyncStream<Int> {
            RunningApplication.observations(buffering: .unbounded) { output in
                output.yield(1)
                return { invalidated() }
            }
        }
        await confirmation { invalidated in _ = registered(ending: invalidated) }
        await confirmation { invalidated in
            let first = await registered(ending: invalidated).first { @Sendable _ in true }
            #expect(first == 1)
        }
    }

    // --- [RELAUNCH]

    @Test func workOverAnApplicationNobodyRunsReopensNothing() async throws {
        let (value, reopened, failure) = try await RunningApplication.relaunching(bundleIdentifier: "com.example.nobody", within: .seconds(5)) { "done" }
        expectNoDifference(value, "done")
        expectNoDifference(reopened, [])
        expectNoDifference(failure, nil)
    }

    @Test func aCancelledRelaunchNeverStartsItsWork() async {
        await confirmation(expectedCount: 0) { worked in
            let left = Task {
                Task.cancelCurrent()
                return try await RunningApplication.relaunching(bundleIdentifier: "com.example.nobody", within: .seconds(5)) { worked() }
            }
            await #expect(throws: ApplicationError.cancelled) { try await left.value }
        }
    }
}
