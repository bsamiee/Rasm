internal import AccessibilityControl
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
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private final class TestServerTransport: Sendable {
    struct State: Sendable {
        var nextConnectionID: Int32 = 100
        var releasedConnections: [Int32] = []
        var transactions: [(connection: Int32, operations: [WindowTransactionOperation])] = []
        var notificationBatches: [[CGWindowID]] = []
        var exposeShieldVisible = false
        var exposeShieldReads = 0
    }

    let state = Mutex(State())

    func makeTransport(windows: IdentifiedArrayOf<WindowRecord> = [], displays: [ManagedDisplayRecord] = []) -> ServerTransport {
        ServerTransport(
            openConnection: { [self] in
                state.withLock { current in
                    let assigned = current.nextConnectionID
                    current.nextConnectionID += 1
                    return assigned
                }
            }, releaseConnection: { [self] connectionID in state.withLock { current in current.releasedConnections.append(connectionID) } },
            applyTransaction: { [self] operations, connection, _ in state.withLock { $0.transactions.append((connection, operations)) } },
            requestWindowNotifications: { [self] windowIDs, _ in state.withLock { $0.notificationBatches.append(windowIDs) } },
            processDisplayName: { pid, _ in ([10: "Terminal", 20: "PIPAgent", 30: "Finder", 42: "Terminal"] as [pid_t: String])[pid] },
            isExposeShieldVisible: { [self] _ in
                state.withLock { current in
                    current.exposeShieldReads += 1
                    return current.exposeShieldVisible
                }
            },
            windows: { _, selection, _, _ in
                switch selection {
                case .all: windows.elements
                case .onscreen: windows.elements.filter(\.isOrderedIn)
                case .ids(let ids): ids.compactMap { windows[id: $0] }
                case .above, .below: nil
                }
            }, managedDisplays: { _ in displays })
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
                    try SpaceChange.checkSubmission(current.moveStatus)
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
                    return .success
                }
            },
            setSpacesVisible: { [self] _, spaceIDs, visible in
                state.withLock { current in
                    current.visibilityUpdates.append((spaceIDs, visible))
                    return .success
                }
            })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ServerAndSpaceTests {
    private static let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private static let window = display.insetBy(dx: 100, dy: 100)

    // --- [CONNECTIONS]

    @Test func closingTheConnectionRetiresOnlyTheClientItCreated() async throws {
        let double = TestServerTransport()
        let client = AccessibilityClient()
        defer { await client.finish() }
        let transport = double.makeTransport()
        let owned = try ServerConnection(transport: transport)
        let handles = try [#require(owned.queryConnectionID), #require(owned.eventConnectionID), owned.withCaptureConnection { $0 }]
        #expect(Set(handles + [owned.sharedConnectionID]).count == 4)
        let boundary = double.state.withLock(\.nextConnectionID)
        let borrowed = try ServerConnection(transport: transport, client: client)
        let pid = ProcessInfo.processInfo.processIdentifier
        let application = try client.application(pid: pid)
        #expect(borrowed.accessibility === client)
        #expect(try owned.accessibility.application(pid: pid) != application)
        owned.close()
        #expect(owned.queryConnectionID == nil && owned.eventConnectionID == nil)
        #expect(throws: WindowServerError.notOpen) { try owned.withCaptureConnection { $0 } }
        await owned.finish()
        expectNoDifference(double.state.withLock(\.releasedConnections).sorted(), handles.sorted())
        expectNoDifference(try borrowed.windows(), [])
        borrowed.close()
        await borrowed.finish()
        let opened = boundary..<double.state.withLock(\.nextConnectionID)
        expectNoDifference(double.state.withLock(\.releasedConnections).sorted(), handles.sorted() + opened)
        #expect(throws: WindowServerError.notOpen) { try borrowed.windows() }
        let closed = try #require(throws: AccessibilityError.self) { try owned.accessibility.application(pid: pid) }
        #expect(closed.cause == .cancelled)
        #expect(try client.application(pid: pid) == application)
    }

    @Test func performsBatchedWindowTransactionsAndAppliesStrictCatalogFiltering() throws {
        let windows: IdentifiedArrayOf<WindowRecord> = [
            WindowRecord(id: 1, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), tags: [.document]),
            WindowRecord(id: 2, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 400, height: 300), parentID: 1, tags: [.document]),
            WindowRecord(id: 3, ownerPID: 20, bounds: CGRect(x: 0, y: 0, width: 300, height: 300), tags: [.floating]),
            WindowRecord(id: 4, ownerPID: 30, bounds: CGRect(x: 0, y: 0, width: 300, height: 300), tags: [])
        ]
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport(windows: windows))
        let operations: [WindowTransactionOperation] = [.alpha(10, 0.5), .order(10, placement: .above)]
        try connection.performTransaction(operations)
        #expect(diff(double.state.withLock(\.transactions), [(connection: connection.sharedConnectionID, operations: operations)]) == nil)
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

    // --- [WINDOW_QUERIES]

    @Test func eachSubscriptionKeepsItsWindowsUntilItEnds() throws {
        let double = TestServerTransport()
        var transport = double.makeTransport()
        let submit = transport.requestWindowNotifications
        transport.requestWindowNotifications = { windows, connection throws(WindowServerError) in
            try submit(windows, connection)
            switch windows {
            case [40]: throw .refused
            default: ()
            }
        }
        let connection = try ServerConnection(transport: transport)
        let moving = try connection.notifications(for: [.windowMoved], windows: [10, 20])
        let sizing = try connection.notifications(for: [.windowResized], windows: [20, 30])
        try moving.watch([10])
        try sizing.watch([10, 20, 30])
        moving.cancel()
        #expect(throws: WindowServerError.notOpen) { try moving.watch([20]) }
        try sizing.watch([10, 30])
        #expect(throws: WindowServerError.refused) { try sizing.watch([40]) }
        try sizing.watch([10, 30])
        sizing.cancel()
        expectNoDifference(double.state.withLock(\.notificationBatches), [[10, 20], [10, 20, 30], [10, 30], [40], [10, 30], []])
    }

    @Test(arguments: [NSAccessibility.Attribute.windows, .children]) func statusItemsKeepTheReferencesThatResolved(attribute: NSAccessibility.Attribute) throws {
        let item = AccessibilityClient().systemWide
        let snapshot = ElementSnapshot(id: item, observations: [.init(name: attribute, observation: .value(.list(values: [.element(id: item), .malformed])))], referenceFailures: [0: [.noSuchProcess]])
        let sample = try snapshot.menuElements
        expectNoDifference(sample.elements, [item])
        expectNoDifference(sample.failure, .noSuchProcess)
    }

    @Test func listsTheWindowsAPolicyAdmitsOnTheSpaceInFront() throws {
        let displayUUID = UUID()
        let windows: IdentifiedArrayOf<WindowRecord> = [
            WindowRecord(id: 1, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), isOrderedIn: true, spaceIDs: [1]),
            WindowRecord(id: 2, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 12, height: 12), level: 0, spaceIDs: [1]),
            WindowRecord(id: 3, ownerPID: 10, bounds: CGRect(x: 50, y: 50, width: 400, height: 300), level: 0, tags: [.minimized], spaceIDs: [1])
        ]
        let displays = [ManagedDisplayRecord(displayUUID: displayUUID, spaces: [SpaceRecord(id: 1), SpaceRecord(id: 2, attributes: [.orderedIn])], currentSpaceID: 1)]
        let connection = try ServerConnection(transport: TestServerTransport().makeTransport(windows: windows, displays: displays))

        expectNoDifference(try connection.windows().map(\.id), [1, 2, 3])
        expectNoDifference(try connection.windows(.ids([3, 1])).map(\.id), [3, 1])
        let admitted = try connection.windows(matching: .standard, on: 1)
        expectNoDifference(admitted.map(\.id), [1])
        expectNoDifference(connection.currentSpacesByDisplay()[displayUUID], 1)
        let struck = try connection.window(at: CGPoint(x: 100, y: 100))
        expectNoDifference(struck?.id, 1)
    }

    @Test func aServerThatGaveNoAnswerIsNoDesktopWithoutWindows() async throws {
        let silent = try ServerConnection(transport: ServerTransport())
        #expect(throws: WindowServerError.unanswered) { try silent.windows() }
        #expect(throws: WindowServerError.unanswered) { try silent.windows(matching: .standard) }
        #expect(throws: WindowServerError.unanswered) { try silent.window(id: 1) }
        await #expect(throws: WindowServerError.unanswered) { try await silent.statusItems() }
        expectNoDifference(try silent.windows(.ids([])), [])
        expectNoDifference(try silent.window(id: kCGNullWindowID), nil)
    }

    @Test(arguments: [WindowSelection.above(4), .below(4, includingReference: true)]) func selectsWindowsRelativeToTheReferenceOnTheRequestedSpace(selection: WindowSelection) throws {
        let requests = Mutex<[(selection: WindowSelection, excludingDesktop: Bool, fields: WindowRecord.Fields)]>([])
        let connection = try ServerConnection(
            transport: ServerTransport(
                windows: { _, request, excludingDesktop, fields in
                    requests.withLock { $0.append((request, excludingDesktop, fields)) }
                    return [WindowRecord(id: 1, ownerPID: 10, bounds: .zero, spaceIDs: [2]), WindowRecord(id: 3, ownerPID: 10, bounds: .zero)]
                }, windowSpaces: { _, _, _ in [1] }))
        expectNoDifference(try connection.windows(selection, excludingDesktopElements: true, on: 1, reading: [.title]).map(\.id), [3])
        #expect(diff(requests.withLock(\.self), [(selection: selection, excludingDesktop: true, fields: [.title, .spaces])]) == nil)
    }

    // --- [DESKTOP_OBSERVATIONS]

    @Test func newsOfMissionControlReplacesTheAnswerThatWasKnown() throws {
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport())
        let changes = try connection.notifications(for: [.missionControlStateChanged])
        double.state.withLock { current in current.exposeShieldVisible = true }
        expectNoDifference(connection.isMissionControlActive, true)
        let other = try connection.notifications(for: [.missionControlStateChanged])
        connection.recordNotificationState(.missionControlChanged(active: false))
        changes.cancel()
        expectNoDifference(connection.isMissionControlActive, false)
        other.cancel()
        expectNoDifference(connection.isMissionControlActive, true)
        expectNoDifference(double.state.withLock(\.exposeShieldReads), 2)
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

    // --- [PARKING]

    @Test(.temporaryFolder) func reparkWhileAnotherWindowStillUsesTheSpace() async throws {
        let client = TestSpaceState()
        let registry = try makeRegistry(for: client, windows: [77, 88])
        let first = try await registry.park(windowID: 77, displayBounds: Self.display)
        let second = try await registry.park(windowID: 88, displayBounds: Self.display)
        expectNoDifference(first.placement, second.placement)
        let restored = try await registry.unpark(windowID: 77)
        expectNoDifference(restored?.id, 77)
        expectNoDifference(client.state.withLock(\.memberships), [77: [5], 88: [900]])
        let repeated = try await registry.park(windowID: 77, displayBounds: Self.display)
        expectNoDifference(repeated.placement, first.placement)
        try await registry.shutdown()
        expectNoDifference(client.state.withLock(\.memberships), [77: [5], 88: [5]])
        expectNoDifference(client.state.withLock(\.destroyedSpaces), [900])
    }

    @Test(.temporaryFolder) func failedParkingReleasesTheEmptySpaceWithoutMovingTheOriginalWindow() async throws {
        let double = TestSpaceState()
        let registry = try makeRegistry(for: double)
        double.state.withLock { $0.moveStatus = .illegalArgument }
        await #expect(throws: WindowServerError(CGError.illegalArgument)) { try await registry.park(windowID: 77, displayBounds: Self.display) }
        try await registry.shutdown()
        expectNoDifference(double.state.withLock(\.memberships), [77: [5]])
        expectNoDifference(double.state.withLock(\.destroyedSpaces), [900])
    }

    private func makeRegistry(for double: TestSpaceState, windows: [CGWindowID] = [77], policy: ParkPolicy = .automatic()) throws -> UnmanagedSpaceRegistry {
        let frames = Dictionary(uniqueKeysWithValues: windows.map { ($0, Self.window) })
        double.state.withLock { state in (state.frames, state.memberships) = (frames, frames.mapValues { _ in [5] }) }
        return try UnmanagedSpaceRegistry(client: double.makeUnmanagedClient(), policy: policy, stateDirectory: TemporaryFolder.current.path)
    }

    @Test(.temporaryFolder) func aWindowThatCannotComeBackStaysParkedUntilItCan() async throws {
        let double = TestSpaceState()
        let registry = try makeRegistry(for: double)
        _ = try await registry.park(windowID: 77, displayBounds: Self.display)
        double.state.withLock { $0.moveStatus = .illegalArgument }
        await #expect(throws: WindowServerError.recoveryPending([WindowServerError(CGError.illegalArgument)])) { try await registry.recoverPendingJournal() }
        expectNoDifference(double.state.withLock(\.memberships), [77: [900]])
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
        try? await earlier.shutdown()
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
        try? await earlier.shutdown()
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
        try await loggingOut(ended: false) { registry, _ in await #expect(throws: WindowServerError.recoveryPending([.refused])) { try await registry.recoverPendingJournal() } }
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

    // --- [SPACE_NAVIGATION]

    @Test func nativeSpaceSwitchRequiresAnUnambiguousDisplay() async throws {
        let spaceDouble = TestSpaceState()
        let displayUUID = UUID()
        let other = UUID()
        let switcher = try ServerConnection(
            transport: spaceDouble.makeSwitchTransport(displays: [
                ManagedDisplayRecord(displayUUID: other, spaces: [SpaceRecord(id: 101), SpaceRecord(id: 102)], currentSpaceID: 101),
                ManagedDisplayRecord(displayUUID: displayUUID, spaces: [SpaceRecord(id: 201), SpaceRecord(id: 202)], currentSpaceID: 201)
            ]))
        await #expect(throws: WindowServerError.refused) { try await switcher.switchSpace(to: .next, settlingWithin: .zero) }
        try await switcher.switchSpace(to: .next, settlingWithin: .zero, on: displayUUID)
        #expect(diff(spaceDouble.state.withLock(\.switchedSpaces), [(displayUUID: displayUUID, spaceID: 202)]) == nil)

        try switcher.submitSpaceVisibility(true, spaceIDs: [201, 202])
        #expect(diff(spaceDouble.state.withLock(\.visibilityUpdates), [(spaceIDs: [201, 202], visible: true)]) == nil)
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
