internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Fixtures
internal import Foundation
internal import IdentifiedCollections
internal import Synchronization
internal import System
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TestServerTransport: Sendable {
    struct State: Sendable {
        var nextConnectionID: Int32 = 100
        var releasedConnections: [Int32] = []
        var alphaUpdates: [(windowID: CGWindowID, alpha: Float, connectionID: Int32)] = []
        var transactionBatches: [[WindowTransactionOperation]] = []
        var notificationBatches: [[CGWindowID]] = []
        var exposeShieldVisible = false
        var exposeShieldReads = 0
        var handlers: [UInt: @Sendable (WindowServerEvent) -> Void] = [:]
        var nextToken: UInt = 1
    }

    let state = Mutex(State())

    func makeTransport(windows: [WindowRecord] = [], displays: [ManagedDisplayRecord] = []) -> ServerTransport {
        ServerTransport(
            mainConnectionID: { 1 },
            openConnection: { [self] () throws(WindowServerError) -> Int32 in
                state.withLock { current in
                    let assigned = current.nextConnectionID
                    current.nextConnectionID += 1
                    return assigned
                }
            }, releaseConnection: { [self] connectionID in state.withLock { current in current.releasedConnections.append(connectionID) } },
            applyTransaction: { [self] operations, connectionID, _ in
                state.withLock { current in
                    current.transactionBatches.append(operations)
                    current.alphaUpdates += operations.compactMap { operation in
                        switch operation {
                        case .alpha(let window, let alpha): (window, alpha, connectionID)
                        case .transform, .order, .shape, .cornerRadius, .level: nil
                        }
                    }
                }
            }, requestWindowNotifications: { [self] windowIDs, _ in state.withLock { current in current.notificationBatches.append(windowIDs.sorted()) } },
            subscribeNotifications: { [self] _, _, _, handler in
                let token = state.withLock { current in
                    let token = current.nextToken
                    current.nextToken &+= 1
                    current.handlers[token] = handler
                    return token
                }
                return { [self] in _ = state.withLock { current in current.handlers.removeValue(forKey: token) } }
            }, processDisplayName: { pid, _ in ([10: "Terminal", 20: "PIPAgent", 30: "Finder", 42: "Terminal"] as [pid_t: String])[pid] },
            isExposeShieldVisible: { [self] _ in
                state.withLock { current in
                    current.exposeShieldReads += 1
                    return current.exposeShieldVisible
                }
            }, authenticateEvent: { _, _, _ in true }, windows: { _, ids, _ in windows.filter { record in ids.isEmpty || ids.contains(record.id) } }, managedDisplays: { _ in displays })
    }
}

private final class TestSpaceState: Sendable {
    struct State: Sendable {
        var createStatus = CGError.success
        var moveStatus = CGError.success
        var createdSpaces: [ParkedWindowEntry.ParkingSpace] = []
        var destroyedSpaces: [SpaceRecord.ID] = []
        var frames: [CGWindowID: CGRect] = [:]
        var memberships: [CGWindowID: [SpaceRecord.ID]] = [:]
        var switchedSpaces: [(displayUUID: UUID, spaceID: SpaceRecord.ID)] = []
        var visibilityUpdates: [(spaceIDs: [SpaceRecord.ID], visible: Bool)] = []
        var endedSessions: Set<Int32> = []
    }

    let state = Mutex(State())

    func makeUnmanagedClient(session: Int32 = 1) -> UnmanagedSpaceClient {
        UnmanagedSpaceClient(
            session: { session }, hasExited: { [self] process in state.withLock { $0.endedSessions.contains(process.session) } },
            window: { [self] windowID in
                state.withLock { current in current.frames[windowID].map { frame in .init(identity: .init(session: session, pid: 23, processStart: 456, connection: 42), frame: frame) } }
            }, membership: { [self] windowID, _ in state.withLock { $0.memberships[windowID] } },
            spaceExists: { [self] spaceID, _ in
                state.withLock { $0.memberships.values.contains { $0.contains(spaceID) } || ($0.createdSpaces.contains { $0.id == spaceID } && !$0.destroyedSpaces.contains(spaceID)) } || spaceID == 5
            }, owns: { [self] space in state.withLock { $0.createdSpaces.contains(space) && !$0.destroyedSpaces.contains(space.id) } },
            create: { [self] _ throws(WindowServerError) in
                try state.withLock { current throws(WindowServerError) in
                    try WindowServerError.check(current.createStatus)
                    let space = ParkedWindowEntry.ParkingSpace(id: SpaceRecord.ID(rawValue: UInt64(900 + current.createdSpaces.count)), token: UUID(), bridged: false)
                    current.createdSpaces.append(space)
                    return space
                }
            },
            destroy: { [self] space throws(WindowServerError) in
                try state.withLock { current throws(WindowServerError) in
                    switch (current.destroyedSpaces.contains(space.id), current.createdSpaces.contains(space), current.memberships.values.contains { $0.contains(space.id) }) {
                    case (true, _, _): ()
                    case (false, true, false): current.destroyedSpaces.append(space.id)
                    default: throw .refused
                    }
                }
            },
            move: { [self] windowID, spaceID, _ throws(WindowServerError) in
                try state.withLock { current throws(WindowServerError) in
                    try WindowServerError.check(current.moveStatus)
                    current.memberships[windowID] = [spaceID]
                }
            }, remove: { [self] windowID, spaceID, _ in state.withLock { $0.memberships[windowID]?.removeAll { $0 == spaceID } } },
            frame: { [self] windowID, _ in state.withLock { $0.frames[windowID] } },
            write: { [self] windowID, _, frame in
                state.withLock { $0.frames[windowID] = frame }
                return frame
            }, now: { .testEpoch })
    }

    func makeSwitchTransport(displays: [ManagedDisplayRecord]) -> ServerTransport {
        ServerTransport(
            managedDisplays: { [self] _ in
                state.withLock { current in
                    displays.map { display in
                        let switched = current.switchedSpaces.last { $0.displayUUID == display.displayUUID }?.spaceID
                        return ManagedDisplayRecord(displayUUID: display.displayUUID, spaces: display.spaces, currentSpaceID: switched ?? display.activation.current)
                    }
                }
            },
            setCurrentSpace: { [self] _, displayUUID, spaceID in
                state.withLock { current in
                    current.switchedSpaces.append((displayUUID, spaceID))
                    return true
                }
            },
            setSpacesVisible: { [self] _, spaceIDs, visible in
                state.withLock { current in
                    current.visibilityUpdates.append((spaceIDs, visible))
                    return true
                }
            })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ServerAndSpaceTests {
    private static let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private static let window = display.insetBy(dx: 100, dy: 100)

    // --- [CONNECTIONS]

    @Test func changesGoOutOnTheSharedConnectionAndEventsComeInOnOneOfTheirOwn() throws {
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport())
        try connection.performTransaction([.alpha(55, 0.75)])
        expectNoDifference(double.state.withLock(\.alphaUpdates).map(\.connectionID), [connection.sharedConnectionID])
        expectNoDifference(Set([connection.sharedConnectionID, connection.queryConnectionID, connection.eventConnectionID]).count, 3)
    }

    @Test func windowsAreAskedForOnceEachInOneBatch() throws {
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport())
        connection.updateNotifiedWindows { windows in windows.formUnion([10, 20, 10]) }
        connection.updateNotifiedWindows { windows in windows.formUnion([20, 30]) }
        try connection.flushScheduledWindowNotifications()
        connection.updateNotifiedWindows { windows in windows.subtract([20]) }
        try connection.flushScheduledWindowNotifications()
        expectNoDifference(double.state.withLock(\.notificationBatches).suffix(2), [[10, 20, 30], [10, 30]])
    }

    @Test func newsOfMissionControlReplacesTheAnswerThatWasKnown() throws {
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport())
        let changes = try connection.notifications(for: [.missionControlStateChanged])
        double.state.withLock { current in current.exposeShieldVisible = true }
        expectNoDifference(connection.isMissionControlActive, true)
        connection.recordNotificationState(.missionControlChanged(active: false))
        expectNoDifference(connection.isMissionControlActive, false)
        withExtendedLifetime(changes) {}
    }

    @Test func windowEventsListNoWindowsUntilSomebodyAsksForMissionControl() throws {
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport())
        let changes = try connection.notifications(for: [.missionControlStateChanged])
        (1...100).forEach { id in connection.recordNotificationState(.window(id, .created)) }
        expectNoDifference(double.state.withLock(\.exposeShieldReads), 0)

        double.state.withLock { current in current.exposeShieldVisible = true }
        expectNoDifference([connection.isMissionControlActive, connection.isMissionControlActive], [true, true])
        expectNoDifference(double.state.withLock(\.exposeShieldReads), 1)

        double.state.withLock { current in current.exposeShieldVisible = false }
        connection.recordNotificationState(.window(1, .moved))
        expectNoDifference(connection.isMissionControlActive, true)
        connection.recordNotificationState(.activeSpaceChanged)
        expectNoDifference(connection.isMissionControlActive, false)
        withExtendedLifetime(changes) {}
    }

    @Test(arguments: [[], [.windowMoved]] as [Set<WindowServerNotification>]) func asksAgainForMissionControlWhenNobodyHearsOfItsChanges(kinds: Set<WindowServerNotification>) throws {
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport())
        let changes = try connection.notifications(for: kinds)
        let answers = [true, false].map { visible in
            double.state.withLock { current in current.exposeShieldVisible = visible }
            return connection.isMissionControlActive
        }
        expectNoDifference(answers, [true, false])
        withExtendedLifetime(changes) {}
    }

    @Test func listsTheWindowsAPolicyAdmitsOnTheSpaceInFront() throws {
        let displayUUID = UUID()
        let windows = [
            WindowRecord(id: 1, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), isOrderedIn: true, spaceIDs: [1]),
            WindowRecord(id: 2, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 12, height: 12), level: 0, spaceIDs: [1]),
            WindowRecord(id: 3, ownerPID: 10, bounds: CGRect(x: 50, y: 50, width: 400, height: 300), level: 0, tags: [.minimized], spaceIDs: [1])
        ]
        let displays = [ManagedDisplayRecord(displayUUID: displayUUID, spaces: [SpaceRecord(id: 1), SpaceRecord(id: 2, attributes: [.orderedIn])], currentSpaceID: 1)]
        let connection = try ServerConnection(transport: TestServerTransport().makeTransport(windows: windows, displays: displays))

        let admitted = try connection.windows(matching: .standard, on: 1)
        expectNoDifference(admitted.map(\.id), [1])
        expectNoDifference(connection.currentSpacesByDisplay()[displayUUID], 1)
        let struck = try connection.window(at: CGPoint(x: 100, y: 100))
        expectNoDifference(struck?.id, 1)
    }

    @Test func aServerThatGaveNoAnswerIsNoDesktopWithoutWindows() throws {
        let silent = try ServerConnection(transport: ServerTransport(windows: { _, _, _ in nil }))
        #expect(throws: WindowServerError.unanswered) { try silent.windows() }
        #expect(throws: WindowServerError.unanswered) { try silent.windows(matching: .standard) }
        #expect(throws: WindowServerError.unanswered) { try silent.window(id: 1) }
    }

    @Test func askingForNoWindowsListsNoneInPlaceOfAll() throws {
        let desktop = [WindowRecord(id: 1, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 800, height: 600))]
        let connection = try ServerConnection(transport: TestServerTransport().makeTransport(windows: desktop))
        let (none, every, unnumbered) = try (connection.windows([]), connection.windows(), connection.window(id: kCGNullWindowID))
        expectNoDifference(none.map(\.id), [])
        expectNoDifference(every.map(\.id), [1])
        expectNoDifference(unnumbered, nil)
    }

    @Test func leavesOutATopologyEqualToTheOneBefore() async throws {
        let displayUUID = UUID()
        let (triggers, trigger) = AsyncStream<Void>.makeStream()

        let counter = Mutex(0)
        let topology = DisplayTopology.changes(on: triggers) {
            let count = counter.withLock { c -> Int in
                c += 1
                return c
            }
            let display = Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), uuid: displayUUID), usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876))
            return DisplayTopology(displays: [display], spacesByDisplay: [displayUUID: count >= 3 ? 2 : 1], activeDisplayID: 1)
        }

        async let emitted = Array(topology.prefix(2))
        trigger.yield(())
        trigger.yield(())
        trigger.finish()

        let recorded = await emitted
        expectNoDifference(recorded.count, 2)
        expectNoDifference(recorded.first?.spacesByDisplay[displayUUID], 1)
        expectNoDifference(recorded.last?.spacesByDisplay[displayUUID], 2)
    }

    @Test(.timeLimit(.minutes(1))) func menusThatChangeInsideTheFrontAppAreReadAgainWithoutAnEvent() async throws {
        let reads = Mutex(0)
        let (changes, continuation) = ThrowingStream<Void, WindowServerError>.makeStream()
        let updates = MenuBarClearanceMonitor.updates(on: changes, every: .seconds(3), clock: HeldClock()) {
            let read = reads.withLock { count in
                count += 1
                return Double(count)
            }
            return [MenuBarClearance(displayID: 1, menuBarHeight: 32, leftOccupiedMaxX: read, rightOccupiedMinX: 900)]
        }
        let seen = try await updates.prefix(2).reduce(into: []) { seen, areas in seen += areas.map(\.leftOccupiedMaxX) }
        continuation.finish()
        expectNoDifference(seen, [1, 2])
    }

    @Test func performsBatchedWindowTransactionsAndAppliesStrictCatalogFiltering() throws {
        let windows = [
            WindowRecord(id: 1, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), tags: [.document]),
            WindowRecord(id: 2, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 400, height: 300), parentID: 1, tags: [.document]),
            WindowRecord(id: 3, ownerPID: 20, bounds: CGRect(x: 0, y: 0, width: 300, height: 300), tags: [.floating]),
            WindowRecord(id: 4, ownerPID: 30, bounds: CGRect(x: 0, y: 0, width: 300, height: 300), tags: [])
        ]
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport(windows: windows))
        try connection.performTransaction([.alpha(10, 0.5), .order(10, placement: .above)])
        expectNoDifference(double.state.withLock(\.transactionBatches).count, 1)
        let admitted = try connection.windows(matching: .strict)
        expectNoDifference(admitted.map(\.id), [1])
    }

    @Test(arguments: [(true, NSEvent.EventSubtype.applicationActivated), (false, .applicationDeactivated)]) func appKitReadsTheActivationAWindowIsSent(
        isActive: Bool, subtype: NSEvent.EventSubtype
    ) throws {
        let sent = try ProcessSerial.windowActivation(windowID: 77, receiver: 50, active: isActive)
        let read = try #require(NSEvent(cgEvent: sent))
        expectNoDifference(read.type, .appKitDefined)
        expectNoDifference(read.subtype, subtype)
        expectNoDifference(read.windowNumber, 77)
    }

    // --- [SPACES]

    @Test(.temporaryFolder) func reparkWhileAnotherWindowStillUsesTheSpace() async throws {
        let directory = try TemporaryFolder.current.url
        let client = TestSpaceState()
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = display.insetBy(dx: 100, dy: 100)
        client.state.withLock { state in
            state.frames = [77: frame, 88: frame]
            state.memberships = [77: [5], 88: [5]]
        }
        let registry = UnmanagedSpaceRegistry(client: client.makeUnmanagedClient(), stateDirectory: FilePath(directory.path(percentEncoded: false)))
        let first = try await registry.park(windowID: 77, displayBounds: display)
        let second = try await registry.park(windowID: 88, displayBounds: display)
        expectNoDifference(first.placement, second.placement)
        let restored = try await registry.unpark(windowID: 77)
        expectNoDifference(restored?.id, 77)
        expectNoDifference(client.state.withLock(\.memberships), [77: [5], 88: [900]])
        let repeated = try await registry.park(windowID: 77, displayBounds: display)
        expectNoDifference(repeated.placement, first.placement)
        try await registry.shutdown()
        expectNoDifference(client.state.withLock(\.memberships), [77: [5], 88: [5]])
        expectNoDifference(client.state.withLock(\.destroyedSpaces), [900])
    }

    @Test(.temporaryFolder) func failedParkingReleasesTheEmptySpaceWithoutMovingTheOriginalWindow() async throws {
        let directory = try TemporaryFolder.current.url
        let client = TestSpaceState()
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        client.state.withLock { state in
            state.frames[77] = display.insetBy(dx: 100, dy: 100)
            state.memberships[77] = [5]
            state.moveStatus = .cannotComplete
        }
        let registry = UnmanagedSpaceRegistry(client: client.makeUnmanagedClient(), stateDirectory: FilePath(directory.path(percentEncoded: false)))
        await #expect(throws: WindowServerError.self) { try await registry.park(windowID: 77, displayBounds: display) }
        try await registry.shutdown()
        expectNoDifference(client.state.withLock(\.memberships), [77: [5]])
        expectNoDifference(client.state.withLock(\.destroyedSpaces), [900])
    }

    private func makeRegistry(for double: TestSpaceState, policy: ParkPolicy = .automatic()) throws -> UnmanagedSpaceRegistry {
        double.state.withLock { state in (state.frames, state.memberships) = ([77: Self.window], [77: [5]]) }
        return try UnmanagedSpaceRegistry(client: double.makeUnmanagedClient(), policy: policy, stateDirectory: TemporaryFolder.current.path)
    }

    @Test(.temporaryFolder) func aWindowThatCannotComeBackStaysParkedUntilItCan() async throws {
        let double = TestSpaceState()
        let registry = try makeRegistry(for: double)
        _ = try await registry.park(windowID: 77, displayBounds: Self.display)
        double.state.withLock { state in state.moveStatus = .cannotComplete }
        let refusal = await #expect(throws: WindowServerError.self) { try await registry.recoverPendingJournal() }
        #expect(refusal?.is(\.recoveryPending) == true)
        expectNoDifference(double.state.withLock(\.destroyedSpaces), [])
        double.state.withLock { state in state.moveStatus = .success }
        let recovered = try await registry.recoverPendingJournal()
        expectNoDifference(recovered.map(\.id), [77])
        expectNoDifference(double.state.withLock(\.memberships), [77: [5]])
        expectNoDifference(double.state.withLock(\.destroyedSpaces), [900])
    }

    @Test(.temporaryFolder) func aWindowNoSpaceCanHoldShowsThePointsAskedForUntilItReturns() async throws {
        let double = TestSpaceState()
        let registry = try makeRegistry(for: double, policy: .automatic(peek: 2))
        double.state.withLock { state in state.createStatus = .notImplemented }
        let parked = try await registry.park(windowID: 77, displayBounds: Self.display)
        let corner = CGRect(x: 1438, y: 898, width: 1240, height: 700)
        expectNoDifference(parked.placement, .offscreen(frame: corner))
        expectNoDifference(double.state.withLock(\.frames), [77: corner])
        try await registry.shutdown()
        expectNoDifference(double.state.withLock(\.frames), [77: Self.window])
    }

    @Test(.temporaryFolder) func aRelaunchBringsBackWhatTheLastRunParked() async throws {
        let double = TestSpaceState()
        let earlier = try makeRegistry(for: double)
        _ = try await earlier.park(windowID: 77, displayBounds: Self.display)
        let relaunched = try UnmanagedSpaceRegistry(client: double.makeUnmanagedClient(), stateDirectory: TemporaryFolder.current.path)
        let restored = try await relaunched.recoverPendingJournal()
        expectNoDifference(restored.map(\.id), [77])
        expectNoDifference(double.state.withLock(\.memberships), [77: [5]])
        expectNoDifference(double.state.withLock(\.destroyedSpaces), [900])
        withExtendedLifetime(earlier) {}
    }

    @Test(.temporaryFolder) func aJournalNobodyCanReadIsReportedOnceAndStopsNoLaterParking() async throws {
        let double = TestSpaceState()
        let registry = try makeRegistry(for: double)
        try Data(#"[{"id": 77, "placement": {"space": {"id": 900}}}]"#.utf8).write(to: TemporaryFolder.current.url.appending(component: "spaces-journal.json"))
        let refusal = await #expect(throws: WindowServerError.self) { try await registry.recoverPendingJournal() }
        #expect(refusal?.is(\.recoveryPending) == true)
        let parked = try await registry.park(windowID: 77, displayBounds: Self.display)
        expectNoDifference(parked.id, 77)
        try await registry.shutdown()
        expectNoDifference(double.state.withLock(\.memberships), [77: [5]])
    }

    private func loggingOut(ended: Bool = true, spaceSurvives: Bool = false, _ body: (UnmanagedSpaceRegistry, TestSpaceState) async throws -> Void) async throws {
        let directory = try TemporaryFolder.current.path
        let double = TestSpaceState()
        let earlier = try makeRegistry(for: double)
        _ = try await earlier.park(windowID: 77, displayBounds: Self.display)
        double.state.withLock { state in
            (state.memberships, state.endedSessions) = ([77: [5]], ended ? [1] : [])
            state.createdSpaces.removeAll { _ in !spaceSurvives }
        }
        try await body(UnmanagedSpaceRegistry(client: double.makeUnmanagedClient(session: 2), stateDirectory: directory), double)
        withExtendedLifetime(earlier) {}
    }

    @Test(.temporaryFolder, arguments: [(false, [SpaceRecord.ID]()), (true, [900])]) func aWindowParkedBeforeALogoutIsForgottenOnceItsProcessHasEnded(
        spaceSurvives: Bool, destroyed: [SpaceRecord.ID]
    ) async throws {
        try await loggingOut(spaceSurvives: spaceSurvives) { registry, double in
            let recovered = try await registry.recoverPendingJournal()
            expectNoDifference(recovered, [])
            expectNoDifference(double.state.withLock(\.destroyedSpaces), destroyed)
            try await registry.shutdown()
        }
    }

    @Test(.temporaryFolder) func aWindowOfAProcessThatStillRunsInAnotherLoginStaysPending() async throws {
        try await loggingOut(ended: false) { registry, _ in await #expect(throws: WindowServerError.self) { try await registry.recoverPendingJournal() } }
    }

    @Test(.temporaryFolder) func aNumberThatAnEndedProcessLeftParkedCanBeParkedAgain() async throws {
        try await loggingOut { registry, double in
            let parked = try await registry.park(windowID: 77, displayBounds: Self.display)
            let created = double.state.withLock(\.createdSpaces)
            let owned = try #require(created.first)
            expectNoDifference(parked.placement, .space(owned, restore: 5))
            try await registry.shutdown()
            expectNoDifference(double.state.withLock(\.memberships), [77: [5]])
        }
    }

    @Test func nativeSpaceSwitchRequiresAnUnambiguousDisplay() async throws {
        let spaceDouble = TestSpaceState()
        let displayUUID = UUID()
        let other = UUID()
        let switcher = try ServerConnection(
            transport: spaceDouble.makeSwitchTransport(displays: [
                ManagedDisplayRecord(displayUUID: other, spaces: [SpaceRecord(id: 101), SpaceRecord(id: 102)], currentSpaceID: 101),
                ManagedDisplayRecord(displayUUID: displayUUID, spaces: [SpaceRecord(id: 201), SpaceRecord(id: 202)], currentSpaceID: 201)
            ]))
        await #expect(throws: WindowServerError.self) { try await switcher.switchSpace(to: .next, settlingWithin: .zero) }
        try await switcher.switchSpace(to: .next, settlingWithin: .zero, on: displayUUID)
        let switched = spaceDouble.state.withLock(\.switchedSpaces)
        expectNoDifference(switched.count, 1)
        expectNoDifference(switched.first?.displayUUID, displayUUID)
        expectNoDifference(switched.first?.spaceID, 202)

        try switcher.submitSpaceVisibility(true, spaceIDs: [201, 202])
        let visibility = spaceDouble.state.withLock(\.visibilityUpdates)
        expectNoDifference(visibility.count, 1)
        expectNoDifference(visibility.first?.spaceIDs, [201, 202])
        expectNoDifference(visibility.first?.visible, true)
    }

    @Test func desktopNumbersExcludeFullScreenApplicationsButRelativeNavigationIncludesThem() async throws {
        let display = ManagedDisplayRecord(displayUUID: UUID(), spaces: [SpaceRecord(id: 1), SpaceRecord(id: 2, rawType: 4), SpaceRecord(id: 3)], currentSpaceID: 1)
        let client = TestSpaceState()
        let connection = try ServerConnection(transport: client.makeSwitchTransport(displays: [display]))
        let secondDesktop = try await connection.switchSpace(to: .space(2), settlingWithin: .zero)
        expectNoDifference(secondDesktop.spaceID, 3)
        let previous = try await connection.switchSpace(to: .previous, settlingWithin: .zero)
        expectNoDifference(previous.spaceID, 2)
        await #expect(throws: WindowServerError.refused) { try await connection.switchSpace(to: .space(3), settlingWithin: .zero) }
    }

    @Test(arguments: [(1, false), (2, true), (nil, false)] as [(SpaceRecord.ID?, Bool)]) func aDisplayIsInFullScreenWhileItsFullScreenSpaceIsInFront(current: SpaceRecord.ID?, isFullScreen: Bool) {
        let display = ManagedDisplayRecord(displayUUID: UUID(), spaces: [SpaceRecord(id: 1), SpaceRecord(id: 2, rawType: 4)], currentSpaceID: current)
        #expect(display.showsFullScreenSpace == isFullScreen)
    }
}
