internal import Concurrency
internal import Foundation
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Hang: CaseIterable, Codable {
    case endlessLoop
    case blockedPool
    case blockedMainThread

    func start() async {
        switch self {
        case .endlessLoop: sequence(first: 0) { round in round &+ 1 }.forEach { _ in }
        case .blockedPool: await withTaskGroup { group in (0..<2 * ProcessInfo.processInfo.activeProcessorCount).forEach { _ in group.addTask { block() } } }
        case .blockedMainThread: await MainActor.run { block() }
        }
    }
}

private func block() { DispatchSemaphore(value: 0).wait() }

private func expectOverdue(_ work: String, sourceLocation: SourceLocation = #Testing::sourceLocation, _ body: (SourceLocation) async -> ExitTest.Result?) async {
    let report = "\(work) spent 0.2 seconds at the head of the queue without completing, "
    await withKnownIssue {
        let result = await body(sourceLocation)
        let diagnostic = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(diagnostic.contains("\(sourceLocation.fileID):\(sourceLocation.line):\(sourceLocation.column): \(report)"))
    } matching: { issue in
        switch issue.kind {
        case .unconditional: issue.sourceLocation == sourceLocation && issue.comments.contains { $0.rawValue.hasPrefix(report) && $0.rawValue.hasSuffix(" since entry") }
        default: false
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct WatchdogTests {
    @Test(arguments: Hang.allCases) private func endsAProcessThatCannotEndItself(hang: Hang) async {
        await expectOverdue("A hang") { location in
            await #expect(processExitsWith: .exitCode(EXIT_FAILURE), observing: [\.standardErrorContent]) { [hang, location = location as SourceLocation] in
                alarm(10)
                await Watchdog(limit: .milliseconds(200)).run("A hang", sourceLocation: location) { await hang.start() }
            }
        }
    }

    @Test func namesTheWorkThatHangsAndNotTheWorkThatEnded() async {
        await expectOverdue("The second") { location in
            await #expect(processExitsWith: .exitCode(EXIT_FAILURE), observing: [\.standardErrorContent]) { [location = location as SourceLocation] in
                alarm(10)
                let watchdog = Watchdog(limit: .milliseconds(200))
                let (starts, start) = AsyncStream<Void>.makeStream()
                let second = await watchdog.run("The first") {
                    let pending = Task {
                        await watchdog.run("The second", sourceLocation: location) {
                            start.yield()
                            _ = await Result(catching: Task.waitForCancellation)
                        }
                    }
                    _ = await starts.first { _ in true }
                    return pending
                }
                await second.value
            }
        }
    }

    @Test func aProcessThatExitsBeforeItsWorkIsDoneHasFailed() async { await #expect(processExitsWith: .exitCode(EXIT_FAILURE)) { await Watchdog(limit: .seconds(60)).run { exit(EXIT_SUCCESS) } } }

    @Test func aProcessStuckInItsOwnExitIsEnded() async {
        await #expect(processExitsWith: .signal(SIGALRM)) {
            atexit { block() }
            await Watchdog(limit: .seconds(60)).run {}
        }
    }
}
