internal import CustomDump
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct MachineLockTests {
    private struct Refusal: Error {}

    private let refuse = { @Sendable (_: String) async throws in throw Refusal() }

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
        expectNoDifference(count.withLock(\.self), 64)
    }

    @Test func aHolderThatDiedMakesTheNextOneRecoverFirst() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        let lock = MachineLock(file)
        let (steps, step) = AsyncStream<String>.makeStream()
        let recover = { @Sendable (holder: String) async throws in _ = step.yield("recovered from \(holder.prefix(15))") }
        await #expect(processExitsWith: .exitCode(7)) { [file = file as URL] in try await MachineLock(file).withLock { _exit(7) } }
        await #expect(throws: Refusal.self) { try await lock.withLock(recover: refuse) { step.yield("ran unrecovered") } }
        try await lock.withLock(recover: recover) { step.yield("ran") }
        try await lock.withLock(recover: recover) { step.yield("ran again") }
        step.finish()
        #expect(await steps.reduce(into: []) { names, name in names.append(name) } == ["recovered from A child process", "ran", "ran again"])
    }

    @Test func aHolderThatThrowsHasEnded() async throws {
        let lock = MachineLock(try TemporaryFolder.current.url.appending(component: "turn.lock"))
        await #expect(throws: Refusal.self) { try await lock.withLock { throw Refusal() } }
        try await lock.withLock(recover: refuse) {}
    }

    @Test func aHolderThatDiedWhileWritingItsMarkIsRecoveredFrom() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        try Data(#"{"name":"A ca"#.utf8).write(to: file)
        await #expect(throws: Refusal.self) { try await MachineLock(file).withLock(recover: refuse) {} }
    }

    @Test func aHolderThatDiedInAnotherEpochHoldsNothing() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        await #expect(processExitsWith: .exitCode(7)) { [file = file as URL] in try await MachineLock(file, epoch: "before the restart").withLock { _exit(7) } }
        try await MachineLock(file, epoch: "after the restart").withLock(recover: refuse) {}
    }

    @Test func aParentThatFinishesDoesNotHideItsChildsDeath() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        let lock = MachineLock(file)
        try await lock.withLock { await #expect(processExitsWith: .exitCode(7)) { [file = file as URL] in try await MachineLock(file).withLock { _exit(7) } } }
        await #expect(throws: Refusal.self) { try await lock.withLock(recover: refuse) {} }
    }

    @Test func aHolderLendsItsTurnToEachOfItsChildrenThoughOneDied() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        try await MachineLock(file).withLock {
            await #expect(processExitsWith: .success) { [file = file as URL] in try await Watchdog(limit: .seconds(10)).run("The first child") { try await MachineLock(file).withLock {} } }
            await #expect(processExitsWith: .exitCode(7)) { [file = file as URL] in
                try await Watchdog(limit: .seconds(10)).run("The second child") { try await MachineLock(file).withLock { _exit(7) } }
            }
            await #expect(processExitsWith: .success) { [file = file as URL] in try await Watchdog(limit: .seconds(10)).run("The third child") { try await MachineLock(file).withLock {} } }
        }
        try await MachineLock(file).withLock(recover: refuse) {}
    }
}
