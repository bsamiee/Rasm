import CustomDump
import Foundation
import InMemoryLogging
import Logging
import Telemetry
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ThrottledLogHandlerTests {
    @Test
    func countsEachCauseByErrorOrMessageAndLeavesACauseTheWrappedHandlerRefusedUncounted() {
        let store = InMemoryLogHandler()
        let logger = Logger(label: String(reflecting: Self.self)) { _ in ThrottledLogHandler(store) }
        logger.debug("flush failed")
        logger.warning("flush failed", metadata: ["attempt": "1"])
        logger.warning("flush failed", metadata: ["attempt": "2"])
        logger.error("export failed", error: CancellationError())
        logger.error("export failed again", error: CancellationError())
        logger.error("export failed", error: URLError(.timedOut))
        expectNoDifference(
            store.entries.map { entry in "\(entry.level) \(entry.message)" },
            ["warning flush failed", "warning flush failed", "error export failed", "error export failed again", "error export failed"],
        )
        expectNoDifference(store.entries.map { entry in entry.error.map { error in (error as NSError).domain } }, [nil, nil, "Swift.CancellationError", "Swift.CancellationError", NSURLErrorDomain])
        expectNoDifference(store.entries.map { entry in entry.metadata["occurrences"]?.description }, [nil, "2", nil, "2", nil])
    }

    @Test
    func passesARepeatedCauseOnItsFirstSecondFourthAndEighthOccurrence() {
        let store = InMemoryLogHandler()
        let logger = Logger(label: String(reflecting: Self.self)) { _ in ThrottledLogHandler(store) }
        for _ in 1...9 { logger.error("export failed", error: URLError(.timedOut)) }
        expectNoDifference(store.entries.map { entry in entry.metadata["occurrences"]?.description }, [nil, "2", "4", "8"])
    }

    @Test
    func countsAnErrorApartFromOneOfTheSameDomainAndCodeWithAnotherUnderlyingCause() {
        let store = InMemoryLogHandler()
        let logger = Logger(label: String(reflecting: Self.self)) { _ in ThrottledLogHandler(store) }
        let timedOut = NSError(domain: "Export", code: 7, userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)])
        let unresolved = NSError(domain: "Export", code: 7, userInfo: [NSUnderlyingErrorKey: URLError(.cannotFindHost)])
        for error in [timedOut, unresolved, timedOut] { logger.error("export failed", error: error) }
        expectNoDifference(store.entries.map { entry in entry.metadata["occurrences"]?.description }, [nil, nil, "2"])
    }

    @Test
    func fingerprintsCausesUpToDepthTwoAndEvictsOldestEntriesAtCapacity() {
        let store = InMemoryLogHandler()
        let logger = Logger(label: String(reflecting: Self.self)) { _ in ThrottledLogHandler(store, capacity: 2) }

        let d3A = NSError(domain: "D3", code: 100)
        let d3B = NSError(domain: "D3", code: 200)
        let depth2A = NSError(domain: "D2", code: 1, userInfo: [NSUnderlyingErrorKey: d3A])
        let depth2B = NSError(domain: "D2", code: 1, userInfo: [NSUnderlyingErrorKey: d3B])
        let first = NSError(domain: "D0", code: 1, userInfo: [NSUnderlyingErrorKey: NSError(domain: "D1", code: 1, userInfo: [NSUnderlyingErrorKey: depth2A])])
        let sameDepth2 = NSError(domain: "D0", code: 1, userInfo: [NSUnderlyingErrorKey: NSError(domain: "D1", code: 1, userInfo: [NSUnderlyingErrorKey: depth2B])])
        logger.error("chain", error: first)
        logger.error("chain", error: sameDepth2)
        expectNoDifference(store.entries.map { entry in entry.metadata["occurrences"]?.description }, [nil, "2"])

        let distinctA = NSError(domain: "Distinct", code: 1)
        let distinctB = NSError(domain: "Distinct", code: 2)
        logger.error("distinct a", error: distinctA)
        logger.error("distinct b", error: distinctB)
        logger.error("chain after eviction", error: first)
        expectNoDifference(store.entries.last?.metadata["occurrences"]?.description, nil)
    }

    @Test
    func evictsLeastRecentlyUsedEntryRatherThanOldestInserted() {
        let store = InMemoryLogHandler()
        let logger = Logger(label: String(reflecting: Self.self)) { _ in ThrottledLogHandler(store, capacity: 2) }
        let alpha = NSError(domain: "LRU", code: 1)
        let beta = NSError(domain: "LRU", code: 2)
        let gamma = NSError(domain: "LRU", code: 3)

        logger.error("alpha 1", error: alpha)
        logger.error("beta 1", error: beta)
        logger.error("alpha 2", error: alpha)
        logger.error("gamma 1", error: gamma)
        logger.error("alpha 3", error: alpha)
        logger.error("alpha 4", error: alpha)
        logger.error("beta 2", error: beta)

        let summary = store.entries.map { entry in "\(entry.message):\(entry.metadata["occurrences"]?.description ?? "1")" }
        expectNoDifference(summary, ["alpha 1:1", "beta 1:1", "alpha 2:2", "gamma 1:1", "alpha 4:4", "beta 2:1"])
    }

    @Test
    func recordsConcurrentLogsWithoutDroppingPowerOfTwoEmissions() async {
        let store = InMemoryLogHandler()
        let logger = Logger(label: String(reflecting: Self.self)) { _ in ThrottledLogHandler(store, capacity: 16) }
        let shared = NSError(domain: "Concurrent", code: 42)
        await withDiscardingTaskGroup { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<8 {
                        logger.error("shared failure", error: shared)
                    }
                }
            }
        }
        let counts: [Int] = store.entries.compactMap { entry in Int(entry.metadata["occurrences"]?.description ?? "1") }.sorted()
        expectNoDifference(counts, [1, 2, 4, 8, 16, 32, 64])
    }
}
