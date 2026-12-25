internal import Foundation
internal import TestSupport
internal import Testing

// --- [VALUES] --------------------------------------------------------------------------

private enum Hang: CaseIterable, Codable {
    case endlessLoop
    case blockedPool
    case blockedMainThread

    func start() async {
        switch self {
        case .endlessLoop: sequence(first: 0) { round in round &+ 1 }.forEach { _ in }
        case .blockedPool: await withTaskGroup { group in (0..<2 * ProcessInfo.processInfo.activeProcessorCount).forEach { _ in group.addTask { DispatchSemaphore(value: 0).wait() } } }
        case .blockedMainThread: await MainActor.run { DispatchSemaphore(value: 0).wait() }
        }
    }
}

private func expectOverdue(_ work: String, _ body: () async -> Void) async {
    await withKnownIssue {
        await body()
    } matching: { issue in
        issue.comments.contains { comment in comment.rawValue.hasPrefix(work) }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct WatchdogTests {
    @Test(arguments: Hang.allCases) private func endsAProcessThatCannotEndItself(hang: Hang) async {
        await expectOverdue("A hang ran past its limit of 0.2 seconds") {
            await #expect(processExitsWith: .exitCode(EXIT_FAILURE)) { [hang] in await Watchdog(limit: .milliseconds(200)).run("A hang") { await hang.start() } }
        }
    }

    @Test func namesTheWorkThatHangsAndNotTheWorkThatEnded() async {
        await expectOverdue("The second ran past") {
            await #expect(processExitsWith: .exitCode(EXIT_FAILURE)) {
                let watchdog = Watchdog(limit: .milliseconds(200))
                await watchdog.run("The first") {}
                await watchdog.run("The second") { await Hang.endlessLoop.start() }
            }
        }
    }

    @Test func aProcessThatExitsBeforeItsWorkIsDoneHasFailed() async { await #expect(processExitsWith: .exitCode(EXIT_FAILURE)) { await Watchdog(limit: .seconds(60)).run { exit(EXIT_SUCCESS) } } }

    @Test func aProcessStuckInItsOwnExitIsEnded() async {
        await #expect(processExitsWith: .signal(SIGALRM)) {
            atexit { DispatchSemaphore(value: 0).wait() }
            await Watchdog(limit: .seconds(60)).run {}
        }
    }
}
