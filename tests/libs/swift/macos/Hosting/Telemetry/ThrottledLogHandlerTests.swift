internal import CustomDump
internal import Foundation
internal import Hosting
internal import InMemoryLogging
internal import Logging
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func chain(_ codes: [Int]) -> NSError {
    let nested = codes.reversed().enumerated().reduce(nil as NSError?) { cause, link in
        NSError(domain: "Link \(link.offset)", code: link.element, userInfo: cause.map { cause in [NSUnderlyingErrorKey: cause] } ?? [:])
    }
    return nested ?? NSError(domain: "Empty", code: 0)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ThrottledLogHandlerTests {
    private let store = InMemoryLogHandler()

    private var occurrences: [String?] { store.entries.map { entry in entry.metadata["occurrences"]?.description } }

    private func logger(capacity: Int = 16) -> Logger { Logger(label: "Throttled") { [store] _ in ThrottledLogHandler(store, capacity: capacity) } }

    @Test func countsEachCauseByErrorOrMessageAndLeavesACauseTheWrappedHandlerRefusedUncounted() {
        let logger = logger()
        logger.debug("flush failed")
        logger.warning("flush failed", metadata: ["attempt": "1"])
        logger.warning("flush failed", metadata: ["attempt": "2"])
        logger.error("export failed", error: CancellationError())
        logger.error("export failed again", error: CancellationError())
        logger.error("export failed", error: URLError(.timedOut))
        expectNoDifference(store.entries.map(\.message), ["flush failed", "flush failed", "export failed", "export failed again", "export failed"])
        expectNoDifference(occurrences, [nil, "2", nil, "2", nil])
    }

    @Test(arguments: [([2, 1, 1, 1], nil), ([1, 2, 1, 1], nil), ([1, 1, 2, 1], nil), ([1, 1, 1, 2], "2")]) func tellsErrorsApartDownToTheirSecondCause(codes: [Int], count: String?) {
        let logger = logger()
        [[1, 1, 1, 1], codes].forEach { codes in logger.error("export failed", error: chain(codes)) }
        expectNoDifference(occurrences, [nil, count])
    }

    @Test func aRepeatHeldBackStillKeepsItsCauseFromBeingForgotten() {
        let logger = logger(capacity: 2)
        [1, 2, 1, 2, 1, 3, 1, 2].forEach { code in logger.error("cause \(code)", error: NSError(domain: "Recent", code: code)) }
        expectNoDifference(store.entries.map(\.message), ["cause 1", "cause 2", "cause 1", "cause 2", "cause 3", "cause 1", "cause 2"])
        expectNoDifference(occurrences, [nil, nil, "2", "2", nil, "4", nil])
    }

    @Test func passesEveryPowerOfTwoOfConcurrentReportsOnce() async {
        let logger = logger()
        await withDiscardingTaskGroup { group in (0..<8).forEach { _ in group.addTask { (0..<8).forEach { _ in logger.error("shared failure", error: NSError(domain: "Concurrent", code: 42)) } } } }
        expectNoDifference(occurrences.map { count in count.flatMap { count in Int(count) } ?? 1 }.sorted(), [1, 2, 4, 8, 16, 32, 64])
    }
}
