import Testing

@testable import Host

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct SystemPressureTests {
    @Test(.timeLimit(.minutes(1)))
    func readsOnSubscribeWithTheAdvisoryRegistered() async throws {
        let first = try #require(try await SystemPressure.changes().first { _ in true })
        _ = try first.get()
    }
}
