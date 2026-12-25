internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct MachineLockTests {
    private struct Refusal: Error {}

    private let refuse = { @Sendable () async throws in throw Refusal() }

    @Test func holdersOfOneFileTakeTurns() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        let count = Mutex(0)
        try await withThrowingTaskGroup { group in
            (0..<64).forEach { _ in
                group.addTask {
                    try await MachineLock(file).withLock {
                        let seen = count.withLock(\.self)
                        await Task.yield()
                        count.withLock { count in count = seen + 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(count.withLock(\.self) == 64)
    }

    @Test func aHolderThatDiedMakesTheNextOneRecoverFirst() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        let lock = MachineLock(file)
        let (steps, step) = AsyncStream<String>.makeStream()
        let recover = { @Sendable () async throws in _ = step.yield("recovered") }
        await #expect(processExitsWith: .exitCode(7)) { [file = file as URL] in try await MachineLock(file).withLock { _exit(7) } }
        await #expect(throws: Refusal.self) { try await lock.withLock(recover: refuse) { step.yield("ran unrecovered") } }
        try await lock.withLock(recover: recover) { step.yield("ran") }
        try await lock.withLock(recover: recover) { step.yield("ran again") }
        step.finish()
        #expect(await steps.reduce(into: []) { names, name in names.append(name) } == ["recovered", "ran", "ran again"])
    }

    @Test func aParentThatFinishesDoesNotHideItsChildsDeath() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        let lock = MachineLock(file)
        try await lock.withLock { await #expect(processExitsWith: .exitCode(7)) { [file = file as URL] in try await MachineLock(file).withParentLock { _exit(7) } } }
        await #expect(throws: Refusal.self) { try await lock.withLock(recover: refuse) {} }
    }
}
