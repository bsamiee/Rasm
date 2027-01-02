internal import AccessibilityControl
internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import Synchronization
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private let payloads: [(kind: WindowServerNotification, payload: [UInt8], event: WindowServerEvent?)] = [
    (.secureInputEnabled, [], .secureInputChanged(enabled: true)), (.secureInputDisabled, [], .secureInputChanged(enabled: false)), (.activeSpaceChanged, [], .activeSpaceChanged),
    (.windowMoved, [77, 0, 0], nil), (.windowMoved, [77, 0, 0, 0], .window(77, .moved)), (.windowAddedToSpace, [9, 0, 0, 0, 0, 0, 0, 0, 77, 0, 0], nil),
    (.windowAddedToSpace, [9, 0, 0, 0, 0, 0, 0, 0, 77, 0, 0, 0], .window(77, .addedToSpace(9))), (.frontmostApplicationChanged, Array(repeating: 7, count: 12) + [50, 0, 0], nil),
    (.frontmostApplicationChanged, Array(repeating: 7, count: 12) + [50, 0, 0, 0], .frontmostApplicationChanged(pid: 50))
]

private final class Server: Sendable {
    struct Submission: Sendable {
        let connection: Int32
        let operations: [WindowTransactionOperation]
        let isSynchronous: Bool
    }

    struct State: Sendable {
        var nextConnection: Int32 = 100
        var released: [Int32] = []
        var submissions: [Submission] = []
        var watches: [[CGWindowID]] = []
        var refused: [CGWindowID] = []
        var subscribers: [UUID: @Sendable (WindowServerNotification, WindowServerEvent?) -> Void] = [:]
        var showsMissionControl = false
        var missionControlReads = 0
    }

    let state = Mutex(State())

    var transport: ServerTransport {
        ServerTransport(
            openConnection: { [self] in
                state.withLock { held in
                    defer { held.nextConnection += 1 }
                    return held.nextConnection
                }
            }, releaseConnection: { [self] id in state.withLock { $0.released.append(id) } },
            applyTransaction: { [self] operations, connection, isSynchronous in
                state.withLock { $0.submissions.append(Submission(connection: connection, operations: operations, isSynchronous: isSynchronous)) }
            },
            requestWindowNotifications: { [self] windows, _ throws(WindowServerError) in
                let isRefused = state.withLock { held in
                    held.watches.append(windows)
                    return windows == held.refused
                }
                try WindowServerError.require(!isRefused, .refused)
            },
            subscribeNotifications: { [self] _, _, deliver in
                let id = UUID()
                state.withLock { $0.subscribers[id] = deliver }
                return { [self] in
                    state.withLock { $0.subscribers[id] = nil }
                    return nil
                }
            }, isExposeShieldVisible: { [self] _ in readMissionControl() })
    }

    func readMissionControl() -> Bool {
        state.withLock { held in
            held.missionControlReads += 1
            return held.showsMissionControl
        }
    }

    func emit(_ event: WindowServerEvent?, as kind: WindowServerNotification = .windowMoved) { state.withLock { Array($0.subscribers.values) }.forEach { deliver in deliver(kind, event) } }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ServerConnectionTests {
    @Test func onlyEnabledGlobalFiltersSharingAnEventOverlap() throws(any Error) {
        func tap(_ owner: pid_t, _ mask: CGEventMask, at stage: CGEventTapLocation = .cghidEventTap) -> CGEventTapInformation {
            var tap = CGEventTapInformation()
            (tap.enabled, tap.tappingProcess, tap.eventsOfInterest, tap.tapPoint) = (true, owner, mask, stage)
            return tap
        }
        var (disabled, passive, scoped) = (tap(3, 1), tap(4, 1), tap(5, 1))
        (disabled.enabled, passive.options, scoped.processBeingTapped) = (false, .listenOnly, 1)
        let taps = [tap(1, 1), tap(1, 2), tap(2, 2, at: .cgSessionEventTap), tap(2, 1), disabled, passive, scoped, tap(6, 4)]
        let found = try EventTap.overlapping(processID: 1) { taps }
        expectNoDifference(found?.mapValues { $0.map(\.eventsOfInterest) }, [2: [2, 1]])
        let targeted = try EventTap.overlapping(processID: 1, locations: [.cghidEventTap], options: [.defaultTap, .listenOnly], includeProcessSpecific: true) { taps }
        expectNoDifference(Set(try #require(targeted).keys), [2, 4, 5])
        #expect(try EventTap.overlapping(processID: 4) { taps } == nil)
    }

    private let server = Server()

    // --- [CONNECTIONS]

    @Test func aClosedConnectionRetiresOnlyTheClientItCreated() async throws {
        let client = AccessibilityClient()
        defer { await client.finish() }
        let owned = try ServerConnection(transport: server.transport)
        let borrowed = try ServerConnection(transport: server.transport, client: client)
        #expect(borrowed.accessibility === client)
        #expect(owned.accessibility.systemWide != client.systemWide)
        await owned.finish()
        expectNoDifference(server.state.withLock(\.released).sorted(), [100, 101, 102])
        #expect(throws: WindowServerError.notOpen) { try owned.withCaptureConnection { id in id } }
        let closed = #expect(throws: AccessibilityError.self) { try owned.accessibility.requireOpen() }
        expectNoDifference(closed, .cancelled)
        await borrowed.finish()
        expectNoDifference(server.state.withLock(\.released).sorted(), [100, 101, 102, 103, 104, 105])
        try client.requireOpen()
    }

    // --- [TRANSACTIONS]

    @Test(arguments: [true, false]) func aTransactionSubmitsOnceWhatItsFinishedScopesStaged(isKept: Bool) throws {
        let connection = try ServerConnection(transport: server.transport)
        let (move, fade, raise) = (WindowTransactionOperation.move(10, to: .zero), WindowTransactionOperation.alpha(10, 0.5), WindowTransactionOperation.level(10, 3))
        try connection.withTransaction { () throws(WindowServerError) in
            try connection.performTransaction([move])
            let refusal = WindowServerError.failure { () throws(WindowServerError) in
                try connection.withTransaction(synchronous: true) { () throws(WindowServerError) in
                    try connection.performTransaction([fade])
                    try WindowServerError.require(isKept, .refused)
                }
            }
            expectNoDifference(refusal, isKept ? nil : .refused)
            try connection.performTransaction([raise])
        }
        let expected = Server.Submission(connection: connection.sharedConnectionID, operations: isKept ? [move, fade, raise] : [move, raise], isSynchronous: isKept)
        expectNoDifference(diff(server.state.withLock(\.submissions), [expected]), nil)
    }

    @Test func aTaskThatOutlivesItsTransactionCannotWrite() async throws {
        let connection = try ServerConnection(transport: server.transport)
        let release = Deferred<Void, Never>()
        let late = try connection.withTransaction {
            Task {
                _ = await release.wait()
                return WindowServerError.failure { () throws(WindowServerError) in try connection.performTransaction([.level(10, 3)]) }
            }
        }
        release.resolve()
        let refusal = await late.value
        expectNoDifference(refusal, .notOpen)
        expectNoDifference(server.state.withLock(\.submissions).count, 0)
    }

    // --- [SUBSCRIPTIONS]

    @Test func eachSubscriptionKeepsItsWindowsUntilItEnds() throws {
        server.state.withLock { $0.refused = [10, 40] }
        let connection = try ServerConnection(transport: server.transport)
        let first = try connection.notifications(for: [.windowMoved], windows: [10])
        let second = try connection.notifications(for: [.windowResized], windows: [20])
        func watched() -> [Set<CGWindowID>?] { [first.watchedWindows, second.watchedWindows] }
        expectNoDifference(watched(), [[10], [20]])
        #expect(throws: WindowServerError.refused) { try second.watch([40]) }
        expectNoDifference(watched(), [nil, nil])
        try first.watch([10])
        try first.watch([10])
        expectNoDifference(watched(), [[10], [20]])
        second.cancel()
        #expect(throws: WindowServerError.notOpen) { try second.watch([20]) }
        expectNoDifference(watched(), [[10], nil])
        try first.watch([])
        expectNoDifference(watched(), [[], nil])
        first.cancel()
        expectNoDifference(server.state.withLock(\.watches), [[10], [10, 20], [10, 40], [10, 20], [10], []])
    }

    @Test func aSubscriptionStopsOnceWhetherCancelledOrDropped() async throws {
        let stops = Recorded<Void>()
        var transport = server.transport
        transport.subscribeNotifications = { _, _, _ in
            {
                stops.append(())
                return nil
            }
        }
        let connection = try ServerConnection(transport: transport)
        let cancelled = try connection.notifications(for: [.windowMoved])
        cancelled.cancel()
        cancelled.cancel()
        _ = try connection.notifications(for: [.windowMoved])
        await connection.finish()
        expectNoDifference(stops.elements.count, 2)
    }

    @Test func aRefusedSubscriptionReportsItsCauseThenEachFailedCleanup() throws {
        let answers = Mutex<ArraySlice<WindowServerError?>>([nil, .refused, .absent])
        var transport = server.transport
        transport.requestWindowNotifications = { _, _ throws(WindowServerError) in try answers.withLock { $0.popFirst() ?? nil }?.raise() }
        transport.subscribeNotifications = { _, _, _ in { .unanswered } }
        let connection = try ServerConnection(transport: transport)
        let kept = try connection.notifications(for: [.windowMoved], windows: [10])
        defer { kept.cancel() }
        let refusal = #expect(throws: WindowServerError.self) { try connection.notifications(for: [.windowResized], windows: [20]) }
        expectNoDifference(refusal?.errors, [.refused, .absent, .unanswered])
    }

    @Test func aRefusedRegistrationRevokesItsHandlerThenRemovesWhatItInstalled() {
        let removals = Recorded<WindowServerNotification?>()
        let refusal = #expect(throws: WindowServerError.self) {
            try WindowServerNotification.install(
                [.windowCreated, .windowMoved, .windowResized], register: { kind in kind == .windowCreated ? .illegalArgument : .success },
                remove: { kind in
                    removals.append(kind)
                    return kind == .windowMoved ? .failure : .noneAvailable
                }, cancel: { removals.append(nil) })
        }
        expectNoDifference(refusal?.errors, [CGError.illegalArgument, .failure, .noneAvailable].map { code in WindowServerError(code) })
        expectNoDifference(removals.elements, [nil, .windowMoved, .windowResized])
    }

    // --- [EVENTS]

    @Test(arguments: payloads) func readsAnEventOnlyFromAWholePayload(kind: WindowServerNotification, payload: [UInt8], event: WindowServerEvent?) {
        expectNoDifference(WindowServerEvent.decoded(kind, payload.span.bytes), event)
    }

    @Test(arguments: [(true, NSEvent.EventSubtype.applicationActivated), (false, .applicationDeactivated)]) func appKitReadsTheActivationAWindowIsSent(
        isActive: Bool, subtype: NSEvent.EventSubtype
    ) throws {
        let read = try #require(NSEvent(cgEvent: ProcessSerial.windowActivation(windowID: 77, receiver: 50, active: isActive)))
        expectNoDifference(read.type, .appKitDefined)
        expectNoDifference(read.subtype, subtype)
        expectNoDifference(read.windowNumber, 77)
    }

    // --- [MISSION_CONTROL]

    @Test func windowEventsReadMissionControlOnlyOnceSomebodyAsks() async throws {
        let connection = try ServerConnection(transport: server.transport)
        let changes = try connection.notifications(for: [.missionControlStateChanged], windows: [1])
        var events = changes.makeAsyncIterator()
        let windows: ClosedRange<CGWindowID> = 1...100
        windows.forEach { id in server.emit(.window(id, .created)) }
        try await windows.async.forEach { _ in _ = try await events.requireNext() }
        expectNoDifference(server.state.withLock(\.missionControlReads), 0)

        server.state.withLock { $0.showsMissionControl = true }
        expectNoDifference([connection.isMissionControlActive, connection.isMissionControlActive], [true, true])
        server.state.withLock { $0.showsMissionControl = false }
        server.emit(.window(1, .moved))
        _ = try await events.requireNext()
        expectNoDifference(connection.isMissionControlActive, true)
        expectNoDifference(server.state.withLock(\.missionControlReads), 1)
        server.emit(.activeSpaceChanged)
        _ = try await events.requireNext()
        expectNoDifference(connection.isMissionControlActive, false)
        server.state.withLock { $0.showsMissionControl = true }
        server.emit(nil, as: .missionControlStateChanged)
        _ = try await events.requireNext()
        expectNoDifference(connection.isMissionControlActive, true)
        expectNoDifference(server.state.withLock(\.missionControlReads), 3)
        server.state.withLock { $0.showsMissionControl = false }
        changes.cancel()
        expectNoDifference(connection.isMissionControlActive, false)
    }

    @Test(arguments: [[], [.windowMoved]] as [Set<WindowServerNotification>]) func asksAgainForMissionControlWhenNobodyHearsOfItsChanges(kinds: Set<WindowServerNotification>) throws {
        let connection = try ServerConnection(transport: server.transport)
        let changes = try connection.notifications(for: kinds)
        defer { changes.cancel() }
        let answers = [true, false].map { isVisible in
            server.state.withLock { $0.showsMissionControl = isVisible }
            return connection.isMissionControlActive
        }
        expectNoDifference(answers, [true, false])
    }

    @Test func anAnswerReadWhileAListenerLeavesIsNotKept() throws {
        let leaving = Mutex<ServerConnection.Notifications?>(nil)
        var transport = server.transport
        transport.isExposeShieldVisible = { [server] _ in
            leaving.withLock { $0.take() }?.cancel()
            return server.readMissionControl()
        }
        let connection = try ServerConnection(transport: transport)
        let kept = try connection.notifications(for: [.missionControlStateChanged])
        defer { kept.cancel() }
        let left = try connection.notifications(for: [.missionControlStateChanged])
        leaving.withLock { $0 = left }
        server.state.withLock { $0.showsMissionControl = true }
        expectNoDifference(connection.isMissionControlActive, true)
        server.state.withLock { $0.showsMissionControl = false }
        expectNoDifference([connection.isMissionControlActive, connection.isMissionControlActive], [false, false])
        expectNoDifference(server.state.withLock(\.missionControlReads), 2)
    }
}
