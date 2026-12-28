internal import CustomDump
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct MachineLockTests {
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

    @Test func aCancelledHolderThatThrowsHasEnded() async throws {
        let lock = MachineLock(try TemporaryFolder.current.url.appending(component: "turn.lock"))
        let result = await Result {
            async let holder: Void = lock.withLock {
                let waiter = Task.immediate { try await lock.withLock { Issue.record("A cancelled waiter ran") } }
                waiter.cancel()
                await #expect(throws: CancellationError.self) { try await waiter.value }
                unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
                throw Refusal()
            }
            try await holder
        }
        #expect(throws: Refusal.self) { try result.get() }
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

    @Test func aSiblingWaitsForTheBorrowerAndRecoversAfterItsDeath() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        try await MachineLock(file).withLock {
            let first = Task {
                await #expect(processExitsWith: .exitCode(7)) { [file = file as URL] in
                    try await Watchdog(limit: .seconds(10)).run("The first child") {
                        try await MachineLock(file).withLock {
                            try Data().write(to: file.appendingPathExtension("entered"))
                            try await TemporaryFolder.waitForFile(at: file.appendingPathExtension("waiting"))
                            try Data().write(to: file.appendingPathExtension("leaving"))
                            _exit(7)
                        }
                    }
                }
            }
            await #expect(processExitsWith: .success) { [file = file as URL] in
                try await Watchdog(limit: .seconds(10)).run("The second child") {
                    try await TemporaryFolder.waitForFile(at: file.appendingPathExtension("entered"))
                    let recovered = file.appendingPathExtension("recovered")
                    let next = Task.immediate {
                        try await MachineLock(file).withLock(recover: { _ in try Data(contentsOf: file.appendingPathExtension("leaving")).write(to: recovered) }) {
                            _ = try Data(contentsOf: recovered)
                        }
                    }
                    try Data().write(to: file.appendingPathExtension("waiting"))
                    try await next.value
                }
            }
            _ = await first.value
        }
        try await MachineLock(file).withLock(recover: refuse) {}
    }
}
