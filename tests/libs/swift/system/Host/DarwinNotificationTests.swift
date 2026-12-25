internal import CustomDump
internal import Foundation
internal import Host
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DarwinNotificationTests {
    @Test func deliversAPostToEachNameObserved() async throws {
        let names = (0..<2).map { _ in "tests.\(UUID().uuidString)" }
        try await withThrowingTaskGroup { group in
            try names.forEach { name in
                let deliveries = try DarwinNotification.deliveries(of: Set(names))
                try DarwinNotification(name: name).post()
                group.addTask { #expect(await deliveries.first { _ in true } != nil) }
            }
            try await group.waitForAll()
        }
    }

    @Test func holdsTheStateItSetWhileItLives() throws {
        let reader = DarwinNotification(name: "tests.\(UUID().uuidString)")
        do {
            var writer = reader
            try writer.set(state: 7)
            expectNoDifference(try reader.state, 7)
            withExtendedLifetime(writer) {}
        }
        expectNoDifference(try reader.state, 0)
    }
}
