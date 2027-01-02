internal import AsyncAlgorithms
internal import CustomDump
internal import Foundation
internal import Synchronization
internal import Testing
internal import libkern.OSThermalNotification
internal import notify

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private final class NotifyServer: Sendable {
    private struct State: Sendable {
        var issued: Int32 = 0
        var tokens: [Int32: (name: String, deliver: @Sendable () -> Void)] = [:]
        var values: [String: UInt64] = [:]
        var refusesReads = false
    }

    private let state = Mutex(State())
    private let refused: String?
    private let misreads: UInt64

    init(refusing refused: String? = nil, misreadingBy misreads: UInt64 = 0) { (self.refused, self.misreads) = (refused, misreads) }

    var openTokens: Int { state.withLock(\.tokens.count) }

    func refuseReads(_ refuses: Bool) { state.withLock { held in held.refusesReads = refuses } }

    var calls: DarwinNotification.Calls {
        DarwinNotification.Calls(
            user: { 501 }, check: { name, token in self.register(name, &token) {} }, dispatch: { name, token, deliver in self.register(name, &token, deliver) },
            state: { token, value in
                let (held, isRefused) = self.state.withLock { held in (held.tokens[token].flatMap { held.values[$0.name] } ?? 0, held.refusesReads) }
                value = held + self.misreads
                return UInt32(isRefused ? NOTIFY_STATUS_FAILED : NOTIFY_STATUS_OK)
            },
            publish: { token, value in
                self.state.withLock { held in held.values[held.tokens[token]?.name ?? ""] = value }
                return UInt32(NOTIFY_STATUS_OK)
            },
            post: { name in
                self.state.withLock { held in held.tokens.values.filter { $0.name == name } }.forEach { token in token.deliver() }
                return UInt32(NOTIFY_STATUS_OK)
            },
            cancel: { token in
                self.state.withLock { held in
                    let name = held.tokens.removeValue(forKey: token)?.name
                    held.values = held.values.filter { value in value.key != name || held.tokens.values.contains { $0.name == name } }
                }
                return UInt32(NOTIFY_STATUS_OK)
            })
    }

    func notification(_ name: String) -> DarwinNotification {
        var notification = DarwinNotification(name: name)
        notification.calls = calls
        return notification
    }

    private func register(_ name: String, _ token: inout Int32, _ deliver: @escaping @Sendable () -> Void) -> UInt32 {
        token = state.withLock { held in
            held.issued += 1
            held.tokens[held.issued] = name == refused ? nil : (name, deliver)
            return held.issued
        }
        return UInt32(name == refused ? NOTIFY_STATUS_FAILED : NOTIFY_STATUS_OK)
    }
}

private enum Level: UInt64, DarwinNotification.State {
    case low = 1
    case high

    static let notification = DarwinNotification(name: "tests.level")
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DarwinNotificationTests {

    // --- [DELIVERIES]

    @Test func deliversEachNameAndGivesItsTokensBack() async throws {
        let server = NotifyServer()
        do {
            let deliveries = try DarwinNotification.deliveries(of: ["tests.a", "tests.b"], bufferingPolicy: .unbounded, through: server.calls)
            try ["tests.a", "tests.b"].forEach { name in try server.notification(name).post() }
            let delivered = await deliveries.prefix(2).reduce(0) { count, _ in count + 1 }
            expectNoDifference(delivered, 2)
        }
        expectNoDifference(server.openTokens, 0)
    }

    @Test func aRefusedSecondNameGivesTheFirstTokenBack() {
        let server = NotifyServer(refusing: "tests.b")
        #expect(throws: HostError.notify(.notification("tests.b"), NotifyStatus(UInt32(NOTIFY_STATUS_FAILED)))) {
            try DarwinNotification.deliveries(of: ["tests.a", "tests.b"], bufferingPolicy: .unbounded, through: server.calls)
        }
        expectNoDifference(server.openTokens, 0)
    }

    // --- [NAMES]

    @Test(arguments: ["user.uid.50", "user.uid.50.topic", "com.apple.system.topic"]) func postsNoNameReservedForAnotherUser(name: String) throws {
        try NotifyServer().notification("user.uid.501.topic").post()
        #expect(throws: HostError.reserved(.notification(name), 501)) { try NotifyServer().notification(name).post() }
    }

    @Test func aNameHoldingNULReachesNoCall() {
        #expect(throws: HostError.notify(.notification("a\0b"), NotifyStatus(UInt32(NOTIFY_STATUS_INVALID_NAME)))) { try NotifyServer().notification("a\0b").post() }
    }

    // --- [STATE]

    @Test func aStateLastsAsLongAsItsPublisher() throws {
        let notification = NotifyServer().notification("tests.state")
        do {
            let publisher = try notification.publisher()
            try publisher.set(state: 7)
            expectNoDifference(try notification.state, 7)
        }
        expectNoDifference(try notification.state, 0)
    }

    @Test func aStateReadBackAsAnotherIsAFailure() throws {
        let publisher = try NotifyServer(misreadingBy: 1).notification("tests.state").publisher()
        #expect(throws: HostError.readBack(.notification("tests.state"), 8)) { try publisher.set(state: 7) }
    }

    @Test func followsAStateThroughALevelItDoesNotKnow() async throws {
        let notification = NotifyServer().notification(Level.notification.name)
        let publisher = try notification.publisher()
        try publisher.set(state: 1)
        var levels = try Level.changes(of: notification).makeAsyncIterator()
        let low = await levels.next(isolation: #isolation)
        try publisher.set(state: 9)
        try notification.post()
        let unknown = await levels.next(isolation: #isolation)
        try publisher.set(state: 2)
        try notification.post()
        let high = await levels.next(isolation: #isolation)
        expectNoDifference([low, unknown, high], [.success(.low), .failure(.unrecognized(.notification(notification.name), "9")), .success(.high)])
    }

    @Test func presenceRecoversAfterALevelItCannotReadAndARefusedReading() async throws {
        let server = NotifyServer()
        let notification = server.notification("tests.presence")
        let publisher = try notification.publisher()
        var presences = try UserActivity.Presence.changes(of: notification).makeAsyncIterator()
        let idle = await presences.next(isolation: #isolation)
        try publisher.set(state: 2)
        try notification.post()
        let unknown = await presences.next(isolation: #isolation)
        server.refuseReads(true)
        try notification.post()
        let refused = await presences.next(isolation: #isolation)
        server.refuseReads(false)
        try publisher.set(state: 1)
        try notification.post()
        let active = await presences.next(isolation: #isolation)
        let query = HostQuery.notification(notification.name)
        expectNoDifference([idle, unknown], [.success(.idle), .failure(.unrecognized(query, "2"))])
        expectNoDifference([refused, active], [.failure(.notify(query, NotifyStatus(UInt32(NOTIFY_STATUS_FAILED)))), .success(.active)])
    }

    @Test func thermalLevelsAreTheOnesTheKernelPublishes() {
        let native = [kOSThermalPressureLevelNominal, kOSThermalPressureLevelModerate, kOSThermalPressureLevelHeavy, kOSThermalPressureLevelTrapping, kOSThermalPressureLevelSleeping]
        expectNoDifference(native.map { level in ThermalPressure(rawValue: UInt64(level.rawValue)) }, [.nominal, .moderate, .heavy, .trapping, .sleeping])
    }
}
