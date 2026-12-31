internal import Concurrency
internal import CustomDump
internal import Foundation
internal import Synchronization
internal import Testing

@testable internal import TestSupport

// --- [FIXTURES] ------------------------------------------------------------------------

private func abandon(_ file: URL, epoch: String = "", sourceLocation: SourceLocation = #Testing::sourceLocation) async throws {
    _ = try await #require(processExitsWith: .exitCode(7), observing: [\.standardErrorContent], sourceLocation: sourceLocation) { [file, epoch] in
        try await Watchdog(limit: .seconds(10)).run("The holder") { try await MachineLock(file, epoch: epoch).withLock { _exit(7) } }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct MachineLockTests {
    private let file: URL
    private let lock: MachineLock
    private let refuse = { @Sendable (_: String) async throws in throw Refusal() }

    init() throws {
        file = try TemporaryFolder.current.url.appending(component: "turn.lock")
        lock = MachineLock(file)
    }

    // --- [OWNERS]

    @Test func holdersOfOneFileTakeTurns() async throws {
        let count = Mutex(0)
        try await withThrowingTaskGroup { group in
            (0..<64).forEach { _ in
                group.addTask { [lock, refuse] in
                    try await lock.withLock(recover: refuse) {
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
        try await abandon(file)
        let turns = Recorded<String>()
        let recover = { @Sendable (holder: String) async throws in
            #expect(holder.hasPrefix("A child process in process "))
            turns.append("recovered")
        }
        try await lock.withLock(recover: recover) { turns.append("ran") }
        try await lock.withLock(recover: recover) { turns.append("ran again") }
        expectNoDifference(turns.elements, ["recovered", "ran", "ran again"])
    }

    @Test func aRefusedRecoveryLeavesTheDeadOwnerForTheNextTurn() async throws {
        try await abandon(file)
        await #expect(throws: Refusal()) { try await lock.withLock(recover: refuse) { Issue.record("The body ran after recovery failed") } }
        try await confirmation { recovered in try await lock.withLock(recover: { _ in recovered() }) {} }
        try await lock.withLock(recover: refuse) {}
    }

    @Test func aCancelledWaiterEndsWhileTheOwnerStillHoldsTheLock() async throws {
        let ended = Deferred<Void, Never>()
        let waiter = try await lock.withLock {
            let waiting = Task.immediate { [lock] in
                defer { ended.resolve() }
                try await lock.withLock { Issue.record("A cancelled waiter ran") }
            }
            waiting.cancel()
            let stopped = await Task.withDeadline(in: .seconds(10)) { await ended.outcome() != nil }
            #expect(stopped == true)
            return waiting
        }
        await #expect(throws: CancellationError.self) { try await waiter.value }
        try await lock.withLock(recover: refuse) {}
    }

    @Test func aCancelledHolderThatThrowsHasEnded() async throws {
        let holder = Task<Void, any Error>.immediate { [lock] in
            try await lock.withLock {
                Task.cancelCurrent()
                throw Refusal()
            }
        }
        await #expect(throws: Refusal()) { try await holder.value }
        try await lock.withLock(recover: refuse) {}
    }

    @Test func aHolderThatDiedWhileWritingItsMarkIsRecoveredFrom() async throws {
        try Data(#"{"name":"A ca"#.utf8).write(to: file)
        await #expect(throws: Refusal()) { try await lock.withLock(recover: refuse) {} }
        try await confirmation { recovered in try await lock.withLock(recover: { _ in recovered() }) {} }
        try await lock.withLock(recover: refuse) {}
    }

    @Test func aHolderThatDiedInAnotherEpochHoldsNothing() async throws {
        try await abandon(file, epoch: "before the restart")
        try await MachineLock(file, epoch: "after the restart").withLock(recover: refuse) {}
    }

    // --- [BORROWERS]

    @Test func aParentThatFinishesDoesNotHideItsChildsDeath() async throws {
        try await lock.withLock { try await abandon(file) }
        await #expect(throws: Refusal()) { try await lock.withLock(recover: refuse) { Issue.record("The body ran after borrower recovery failed") } }
        try await confirmation { recovered in
            try await lock.withLock(recover: { holder in
                #expect(holder.hasPrefix("A child process in process "))
                recovered()
            }) {}
        }
        try await lock.withLock(recover: refuse) {}
    }

    @Test func aRefusedBorrowerRecoveryRemainsOutstanding() async throws {
        try await lock.withLock {
            try await abandon(file)
            await #expect(throws: Refusal()) { try await lock.recoverBorrower { throw Refusal() } }
            try await confirmation { recovered in try await lock.recoverBorrower { recovered() } }
        }
        try await lock.withLock(recover: refuse) {}
    }

    @Test func aParentCanRecoverSuccessiveBorrowersWithoutGivingUpItsTurn() async throws {
        func recoverOnce() async throws {
            try await abandon(file)
            try await confirmation { recovered in try await lock.recoverBorrower { recovered() } }
        }
        try await lock.withLock {
            try await recoverOnce()
            try await recoverOnce()
        }
        try await lock.withLock(recover: refuse) {}
    }

    @Test func aSiblingWaitsForTheBorrowerAndRecoversAfterItsDeath() async throws {
        let file = self.file
        try await lock.withLock {
            let first = Task {
                await #expect(processExitsWith: .exitCode(7), observing: [\.standardErrorContent]) { [file = file as URL] in
                    try await Watchdog(limit: .seconds(10)).run("The first child") {
                        try await MachineLock(file).withLock {
                            try Data(String(getpid()).utf8).write(to: file.appendingPathExtension("entered"), options: .atomic)
                            try await TemporaryFolder.waitForFile(at: file.appendingPathExtension("waiting"))
                            try Data().write(to: file.appendingPathExtension("leaving"), options: .withoutOverwriting)
                            _exit(7)
                        }
                    }
                }
            }
            await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) { [file = file as URL] in
                try await Watchdog(limit: .seconds(10)).run("The second child") {
                    try await TemporaryFolder.waitForFile(at: file.appendingPathExtension("entered"))
                    let recovered = file.appendingPathExtension("recovered")
                    let next = Task.immediate {
                        try await MachineLock(file).withLock(recover: { holder in
                            _ = try Data(contentsOf: file.appendingPathExtension("leaving"))
                            try Data(holder.utf8).write(to: recovered, options: .withoutOverwriting)
                        }) { try Data(contentsOf: recovered).write(to: file.appendingPathExtension("admitted"), options: .withoutOverwriting) }
                    }
                    try Data().write(to: file.appendingPathExtension("waiting"))
                    try await next.value
                }
            }
            _ = await first.value
            let process = try String(contentsOf: file.appendingPathExtension("entered"), encoding: .utf8)
            let previous = try String(contentsOf: file.appendingPathExtension("admitted"), encoding: .utf8)
            #expect(previous == "A child process in process \(process)")
        }
        try await lock.withLock(recover: refuse) {}
    }
}
