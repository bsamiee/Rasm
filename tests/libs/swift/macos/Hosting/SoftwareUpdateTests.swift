import Applications
import Hosting
import InMemoryLogging
import Logging
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct SoftwareUpdateTests {
    @MainActor @Test func logsTheRefusalOfAHostBundleStatingNoFeedAsAnErrorWithItsCause() async {
        let store = InMemoryLogHandler()
        let update = Task { try await SoftwareUpdate(logger: Logger(label: String(reflecting: Self.self)) { _ in store }).run() }
        update.cancel()
        _ = await update.result
        let refusals: [InMemoryLogHandler.Entry] = store.entries.filter { entry in entry.message == "Software update service could not start" }
        let reported: Bool = refusals.map(\.level) == [.error] && refusals.allSatisfy { entry in entry.error != nil }
        let comment: Comment = "SoftwareUpdate started over a test bundle with no SUFeedURL and logged \(store.entries.map { entry in "\(entry.level) \(entry.message)" })"
        #expect(reported, comment)
    }
}
