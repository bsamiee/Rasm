internal import CustomDump
internal import Foundation
internal import Host
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Level: UInt64, DarwinNotification.State {
    case low = 1
    case high

    static let notification = DarwinNotification(name: "tests.\(UUID().uuidString)")
}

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

    @Test func followsAStateAndReportsAValueItDoesNotKnow() async throws {
        var writer = Level.notification
        try writer.set(state: 1)
        var levels = try Level.changes().makeAsyncIterator()
        let known = await levels.next(isolation: #isolation)
        expectNoDifference(known, .success(.low))
        try writer.set(state: 9)
        try writer.post()
        let unknown = await levels.next(isolation: #isolation)
        expectNoDifference(unknown, .failure(.unrecognized(.notification(writer.name), "9")))
        try writer.set(state: 2)
        try writer.post()
        let next = await levels.next(isolation: #isolation)
        expectNoDifference(next, .success(.high))
    }
}
