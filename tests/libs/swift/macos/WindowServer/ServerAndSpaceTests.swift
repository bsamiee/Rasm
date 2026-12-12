internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Errors
internal import Foundation
internal import Synchronization
internal import System
internal import Testing
internal import TestSupport
internal import WindowLayout

@testable internal import WindowServer

// --- [DOUBLES] -------------------------------------------------------------------------

private final class TestServerTransport: Sendable {
    struct State: Sendable {
        var nextConnectionID: Int32 = 100
        var releasedConnections: [Int32] = []
        var alphaUpdates: [(windowID: CGWindowID, alpha: Float, connectionID: Int32)] = []
        var transactionBatches: [[WindowTransactionOperation]] = []
        var notificationBatches: [[CGWindowID]] = []
        var exposeShieldVisible = false
        var handlers: [UInt: @Sendable (WindowServerEvent) -> Void] = [:]
        var nextToken: UInt = 1
    }

    let state = Mutex(State())

    func makeTransport(windows: [WindowRecord] = [], displays: [ManagedDisplayRecord] = []) -> ServerTransport {
        ServerTransport(
            mainConnectionID: { 1 },
            openConnection: { [self] () throws(DomainError<WindowServerReason>) -> Int32 in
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
            isExposeShieldVisible: { [self] _ in state.withLock { current in current.exposeShieldVisible } }, authenticateEvent: { _, _, _ in true },
            windows: { _, ids, _ in windows.filter { record in ids.isEmpty || ids.contains(record.id) } }, managedDisplays: { _ in displays })
    }
}

private final class TestSpaceState: Sendable {
    struct State: Sendable {
        var createStatus = CGError.success
        var moveStatus = CGError.success
        var createdSpaces: [UInt64] = []
        var destroyedSpaces: [UInt64] = []
        var movedCalls: [(windowID: CGWindowID, spaceID: UInt64)] = []
        var restoredFrames: [CGWindowID: CGRect] = [:]
        var switchedSpaces: [(displayUUID: UUID, spaceID: UInt64)] = []
        var visibilityUpdates: [(spaceIDs: [UInt64], visible: Bool)] = []
    }

    let state = Mutex(State())

    func makeUnmanagedClient() -> UnmanagedSpaceClient {
        UnmanagedSpaceClient(
            create: { [self] _ throws(DomainError<WindowServerReason>) in
                try state.withLock { current throws(DomainError<WindowServerReason>) in
                    try DomainError<WindowServerReason>.check(current.createStatus, subject: "SLSSpaceCreate")
                    let id = UInt64(900 + current.createdSpaces.count)
                    current.createdSpaces.append(id)
                    return id
                }
            }, destroy: { [self] spaceID in state.withLock { current in current.destroyedSpaces.append(spaceID) } },
            move: { [self] windowID, spaceID throws(DomainError<WindowServerReason>) in
                try state.withLock { current throws(DomainError<WindowServerReason>) in
                    try DomainError<WindowServerReason>.check(current.moveStatus, subject: "SLSSpaceAddWindowsAndRemoveFromSpaces")
                    current.movedCalls.append((windowID, spaceID))
                }
            }, restoreFrame: { [self] windowID, frame in state.withLock { current in current.restoredFrames[windowID] = frame } }, now: { .testEpoch })
    }

    func makeSwitchTransport(displays: [ManagedDisplayRecord]) -> ServerTransport {
        ServerTransport(
            managedDisplays: { _ in displays },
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

@Suite struct ServerAndSpaceTests {
    @Test func opensTripleConnectionsCoalescesWindowNotificationsAndTracksMissionControl() throws {
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport())
        expectNoDifference(connection.sharedConnectionID, 1)
        expectNoDifference(connection.queryConnectionID, 100)
        expectNoDifference(connection.eventConnectionID, 101)

        try connection.performTransaction([.alpha(55, 0.75)])
        let alphaUpdates = double.state.withLock(\.alphaUpdates)
        expectNoDifference(alphaUpdates.count, 1)
        expectNoDifference(alphaUpdates.first?.connectionID, 1)

        connection.addObservedWindows([10, 20, 10])
        connection.addObservedWindows([20, 30])
        try connection.flushScheduledWindowNotifications()
        connection.removeObservedWindows([20])
        try connection.flushScheduledWindowNotifications()
        let batches = double.state.withLock(\.notificationBatches)
        expectNoDifference(Array(batches.suffix(2)), [[10, 20, 30], [10, 30]])

        double.state.withLock { current in current.exposeShieldVisible = true }
        expectNoDifference(connection.isMissionControlActive, true)
        connection.recordNotificationState(.missionControlChanged(active: false))
        expectNoDifference(connection.isMissionControlActive, false)
    }

    @Test func filtersCatalogWindowsAndDedupesDisplayTopologySnapshots() async throws {
        let displayUUID = UUID()
        let windows = [
            WindowRecord(id: 1, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), level: 0, spaceIDs: [1]),
            WindowRecord(id: 2, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 12, height: 12), level: 0, spaceIDs: [1]),
            WindowRecord(id: 3, ownerPID: 10, bounds: CGRect(x: 50, y: 50, width: 400, height: 300), level: 0, tags: [.minimized], spaceIDs: [1])
        ]
        let displays = [ManagedDisplayRecord(displayUUID: displayUUID, spaces: [SpaceRecord(id: 1, attributes: [.orderedIn]), SpaceRecord(id: 2)])]
        let connection = try ServerConnection(transport: TestServerTransport().makeTransport(windows: windows, displays: displays))

        expectNoDifference(connection.windows(matching: .standard, on: 1).map(\.id), [1])
        expectNoDifference(connection.currentSpacesByDisplay()[displayUUID], 1)
        expectNoDifference(connection.window(at: CGPoint(x: 100, y: 100))?.id, 1)

        let (triggers, trigger) = AsyncStream<Void>.makeStream()

        let counter = Mutex(0)
        let topology = DisplayTopology.changes({ triggers }) {
            let count = counter.withLock { c -> Int in
                c += 1
                return c
            }
            let area = Display.WorkArea(
                displayFrame: DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), uuid: displayUUID, usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876)),
                frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
            return DisplayTopology(workAreas: [area], spacesByDisplay: [displayUUID: count >= 3 ? 2 : 1], activeDisplayID: 1)
        }

        async let emitted = topology.prefix(2).reduce(into: [DisplayTopology]()) { items, snapshot in items.append(snapshot) }
        trigger.yield(())
        trigger.yield(())
        trigger.finish()

        let recorded = try await emitted
        expectNoDifference(recorded.count, 2)
        expectNoDifference(recorded.first?.spacesByDisplay[displayUUID], 1)
        expectNoDifference(recorded.last?.spacesByDisplay[displayUUID], 2)
    }

    @Test(.temporaryDirectory) func unmanagedSpaceRegistryParksFallsBackRetainsFailedJournalAndSwitchesSpaces() throws {
        let dir = try #require(TemporaryDirectory.current)
        let spaceDouble = TestSpaceState()
        let journalURL = dir.appending(component: "spaces-journal.json")
        let stateDirectory = FilePath(dir.path(percentEncoded: false))

        let registry = UnmanagedSpaceRegistry(client: spaceDouble.makeUnmanagedClient(), policy: .automatic(level: 400), stateDirectory: stateDirectory)
        let frame = CGRect(x: 100, y: 120, width: 640, height: 480)
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let parked = try registry.park(windowID: 77, originalFrame: frame, displayBounds: display, currentSpaceID: 5)
        expectNoDifference(parked.placement, .space(id: 900, restore: 5))
        expectNoDifference(FileManager.default.fileExists(atPath: journalURL.path(percentEncoded: false)), true)

        spaceDouble.state.withLock { current in current.moveStatus = .cannotComplete }
        let failingRelaunch = UnmanagedSpaceRegistry(client: spaceDouble.makeUnmanagedClient(), stateDirectory: stateDirectory)
        let failedRecovery = try failingRelaunch.recoverPendingJournal()
        expectNoDifference(failedRecovery.isEmpty, true)
        expectNoDifference(FileManager.default.fileExists(atPath: journalURL.path(percentEncoded: false)), true)

        spaceDouble.state.withLock { current in current.moveStatus = .success }
        let relaunched = UnmanagedSpaceRegistry(client: spaceDouble.makeUnmanagedClient(), stateDirectory: stateDirectory)
        let recovered = try relaunched.recoverPendingJournal()
        expectNoDifference(recovered.map(\.id), [77])
        expectNoDifference(spaceDouble.state.withLock(\.movedCalls).last?.spaceID, 5)
        expectNoDifference(spaceDouble.state.withLock(\.movedCalls).map(\.spaceID), [900, 5])
        expectNoDifference(spaceDouble.state.withLock(\.destroyedSpaces), [900])

        spaceDouble.state.withLock { current in current.createStatus = .notImplemented }
        let fallback = try relaunched.park(windowID: 88, originalFrame: frame, displayBounds: display)
        expectNoDifference(fallback.placement, .offscreen(frame: CGRect(x: 1919, y: 1079, width: 640, height: 480)))
        try relaunched.shutdown()
        expectNoDifference(spaceDouble.state.withLock(\.restoredFrames)[88], frame)

        let displayUUID = UUID()
        let switcher = try ServerConnection(
            transport: spaceDouble.makeSwitchTransport(displays: [ManagedDisplayRecord(displayUUID: displayUUID, spaces: [SpaceRecord(id: 201, attributes: [.orderedIn]), SpaceRecord(id: 202)])]))
        try switcher.switchSpace(to: .space(2))
        let switched = spaceDouble.state.withLock(\.switchedSpaces)
        expectNoDifference(switched.count, 1)
        expectNoDifference(switched.first?.displayUUID, displayUUID)
        expectNoDifference(switched.first?.spaceID, 202)

        try switcher.setSpacesVisible(true, spaceIDs: [201, 202])
        let visibility = spaceDouble.state.withLock(\.visibilityUpdates)
        expectNoDifference(visibility.count, 1)
        expectNoDifference(visibility.first?.spaceIDs, [201, 202])
        expectNoDifference(visibility.first?.visible, true)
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
        expectNoDifference(connection.windows(matching: .strict).map(\.id), [1])
        expectNoDifference(windows[0].resolvedCornerRadii.topLeading, BezelRadii.standardWindowCorner)
    }

    @Test func readsDraggingFrameAndRoundTripsCursorShapeWireFormat() async throws {
        let cursorController = CursorController(
            cursorLocation: { CGPoint(x: 320, y: 240) },
            current: { draggingFrame in DesktopCursor(location: CGPoint(x: 320, y: 240), scale: 2, seed: 17, shape: .system(name: "pointingHand"), draggingFrame: draggingFrame) }, warp: { _ in })

        expectNoDifference(cursorController.cursorLocation(), CGPoint(x: 320, y: 240))

        let draggingWindow = WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), level: DesktopCursor.draggingWindowLevel, alpha: 1)
        let cursor = await cursorController.currentCursor(windows: [draggingWindow])
        expectNoDifference(cursor?.draggingFrame, CGRect(x: 100, y: 200, width: 64, height: 48))
        expectNoDifference(cursor?.shape, .system(name: "pointingHand"))

        let customShape = DesktopCursor.Shape.custom(digest: "abcd", hotSpot: CGPoint(x: 4, y: 4), size: CGSize(width: 24, height: 24))
        let encoded = try JSONEncoder().encode(customShape)
        let decoded = try JSONDecoder().decode(DesktopCursor.Shape.self, from: encoded)
        expectNoDifference(decoded, customShape)
    }
}
