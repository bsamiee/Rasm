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

extension WindowCatalogSource {
    static func snapshot(_ windows: [WindowRecord], displays: [ManagedDisplayRecord] = []) -> Self {
        Self(
            windowsByID: { _, ids, _, _ in
                let wanted = Set(ids)
                return windows.filter { record in wanted.isEmpty || wanted.contains(record.id) }
            },
            managedDisplays: { _ in displays },
        )
    }
}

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
        var psnByPID: [pid_t: UInt64] = [42: 0x0042]
        var focusedCalls: [(psn: UInt64, windowID: CGWindowID?, options: UInt32)] = []
    }

    let state = Mutex(State())

    func makeTransport() -> ServerTransport {
        ServerTransport(
            mainConnectionID: { 1 },
            openConnection: { [self] () throws(DomainError<WindowServerReason>) -> Int32 in
                state.withLock { current in
                    let assigned = current.nextConnectionID
                    current.nextConnectionID += 1
                    return assigned
                }
            },
            releaseConnection: { [self] connectionID in
                state.withLock { current in
                    current.releasedConnections.append(connectionID)
                }
            },
            connectionVersion: { _ in (99, 7) },
            applyTransaction: { [self] operations, connectionID, _ in
                state.withLock { current in
                    current.transactionBatches.append(operations)
                    for case .alpha(let wid, let alpha) in operations {
                        current.alphaUpdates.append((wid, alpha, connectionID))
                    }
                }
            },
            requestWindowNotifications: { [self] windowIDs, _ in
                state.withLock { current in
                    current.notificationBatches.append(windowIDs.sorted())
                }
            },
            subscribeNotifications: { [self] _, _, _, handler in
                state.withLock { current in
                    let token = current.nextToken
                    current.nextToken &+= 1
                    current.handlers[token] = handler
                    return token
                }
            },
            unsubscribeNotifications: { [self] _, _, token in
                _ = state.withLock { current in
                    current.handlers.removeValue(forKey: token)
                }
            },
            focusFrontProcess: { [self] psn, windowID, options in
                state.withLock { current in
                    current.focusedCalls.append((psn, windowID, options))
                }
            },
            processSerialNumber: { [self] pid in
                state.withLock { current in current.psnByPID[pid] }
            },
            processDisplayName: { pid, _ in pid == 42 ? "Terminal" : nil },
            isExposeShieldVisible: { [self] _ in
                state.withLock { current in current.exposeShieldVisible }
            },
            authenticateEvent: { _, _, _ in true },
        )
    }
}

private final class TestSpaceState: Sendable {
    struct State: Sendable {
        var spacesAvailable = true
        var failMoveWindows = false
        var createdSpaces: [UInt64] = []
        var destroyedSpaces: [UInt64] = []
        var movedCalls: [(windowIDs: [CGWindowID], spaceID: UInt64, options: UInt32)] = []
        var restoredFrames: [CGWindowID: CGRect] = [:]
        var removedCalls: [(windowIDs: [CGWindowID], spaceIDs: [UInt64])] = []
        var switchedSpaces: [(displayUUID: String, spaceID: UInt64)] = []
        var visibilityUpdates: [(spaceIDs: [UInt64], visible: Bool)] = []
    }

    let state = Mutex(State())

    func makeUnmanagedClient() -> UnmanagedSpaceClient {
        UnmanagedSpaceClient(
            isSpacesAvailable: { [self] in
                state.withLock { current in current.spacesAvailable }
            },
            createUnmanagedSpace: { [self] _, _ in
                state.withLock { current in
                    guard current.spacesAvailable else { return nil }
                    let id = UInt64(900 + current.createdSpaces.count)
                    current.createdSpaces.append(id)
                    return id
                }
            },
            destroySpace: { [self] _, spaceID in
                state.withLock { current in
                    current.destroyedSpaces.append(spaceID)
                    return true
                }
            },
            removeWindows: { [self] _, windowIDs, spaceIDs in
                state.withLock { current in
                    current.removedCalls.append((windowIDs, spaceIDs))
                    return true
                }
            },
            addAndRemoveWindows: { [self] _, windowIDs, spaceID, options in
                state.withLock { current in
                    guard !current.failMoveWindows else { return false }
                    current.movedCalls.append((windowIDs, spaceID, options))
                    return true
                }
            },
            restoreFrame: { [self] windowID, frame in
                state.withLock { current in current.restoredFrames[windowID] = frame }
                return true
            },
        )
    }

    func makeSwitchClient(displays: [ManagedDisplayRecord]) -> SpaceSwitchClient {
        SpaceSwitchClient(
            managedDisplays: { displays },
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
            },
        )
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite
struct ServerAndSpaceTests {
    @Test
    func opensTripleConnectionsCoalescesWindowNotificationsAndTracksMissionControl() throws {
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport())
        expectNoDifference(connection.sharedConnectionID, 1)
        expectNoDifference(connection.transactionConnectionID, 1)
        expectNoDifference(connection.queryConnectionID, 100)
        expectNoDifference(connection.eventConnectionID, 101)

        try connection.setWindowAlpha(55, alpha: 0.75)
        let alphaUpdates = double.state.withLock(\.alphaUpdates)
        expectNoDifference(alphaUpdates.count, 1)
        expectNoDifference(alphaUpdates.first?.connectionID, 1)

        connection.scheduleWindowNotifications(for: [10, 20, 10])
        connection.scheduleWindowNotifications(for: [20, 30])
        try connection.flushScheduledWindowNotifications()
        connection.removeObservedWindows([20])
        try connection.flushScheduledWindowNotifications()
        let batches = double.state.withLock(\.notificationBatches)
        expectNoDifference(batches, [[10, 20, 30], [10, 30]])

        double.state.withLock { current in current.exposeShieldVisible = true }
        expectNoDifference(connection.isMissionControlActive, true)
        connection.recordNotificationState(.missionControlChanged(active: false))
        expectNoDifference(connection.isMissionControlActive, false)
    }

    @Test
    func filtersCatalogWindowsAndDedupesDisplayTopologySnapshots() async throws {
        let connection = try ServerConnection(transport: TestServerTransport().makeTransport())
        let displayUUID = UUID()
        let windows = [
            WindowRecord(id: 1, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), level: 0, spaceIDs: [1]),
            WindowRecord(id: 2, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 12, height: 12), level: 0, spaceIDs: [1]),
            WindowRecord(id: 3, ownerPID: 10, bounds: CGRect(x: 50, y: 50, width: 400, height: 300), level: 0, tags: [.minimized], spaceIDs: [1]),
        ]
        let displays = [ManagedDisplayRecord(displayUUID: displayUUID, spaces: [SpaceRecord(id: 1, attributes: [.orderedIn]), SpaceRecord(id: 2)])]
        let catalog = WindowCatalog(
            connection: connection,
            source: .snapshot(windows, displays: displays),
        )

        expectNoDifference(catalog.windows(on: 1).map(\.id), [1])
        expectNoDifference(catalog.activeSpace(for: displayUUID), 1)
        expectNoDifference(catalog.window(at: CGPoint(x: 100, y: 100))?.id, 1)

        let (displayStream, displayCont) = AsyncStream<Void>.makeStream()
        let (sessionStream, sessionCont) = AsyncStream<Void>.makeStream()
        let (spaceStream, spaceCont) = AsyncStream<WindowServerEvent>.makeStream()

        let counter = Mutex(0)
        let monitor = DisplayTopologyMonitor(
            displayChanges: { displayStream },
            sessionChanges: { sessionStream },
            spaceChanges: { spaceStream },
            readSnapshot: {
                let count = counter.withLock { c -> Int in
                    c += 1
                    return c
                }
                let area = Display.WorkArea(
                    id: 1,
                    bounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
                    usableBounds: CGRect(x: 0, y: 24, width: 1440, height: 876),
                    frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                    uuid: displayUUID,
                )
                return TopologySnapshot(workAreas: [area], spacesByDisplay: [displayUUID: count >= 3 ? 2 : 1], activeDisplayID: 1)
            },
        )

        let emitted = Mutex<[TopologySnapshot]>([])
        let reader = Task {
            for try await snapshot in monitor.snapshots() {
                let done = emitted.withLock { items -> Bool in
                    items.append(snapshot)
                    return items.count == 2
                }
                if done {
                    break
                }
            }
        }
        displayCont.yield(())
        spaceCont.yield(.activeSpaceChanged)
        displayCont.finish()
        sessionCont.finish()
        spaceCont.finish()
        try await reader.value

        let recorded = emitted.withLock { $0 }
        expectNoDifference(recorded.count, 2)
        expectNoDifference(recorded.first?.spacesByDisplay[displayUUID], 1)
        expectNoDifference(recorded.last?.spacesByDisplay[displayUUID], 2)
    }

    @Test
    func unmanagedSpaceRegistryParksFallsBackRetainsFailedJournalAndSwitchesSpaces() async throws {
        try await withTemporaryDirectory { dir in
            let connection = try ServerConnection(transport: TestServerTransport().makeTransport())
            let spaceDouble = TestSpaceState()
            let journalURL = dir.appending(component: "spaces-journal.json")
            let stateDirectory = FilePath(dir.path(percentEncoded: false))
            let clock = DeterministicClock()

            let registry = UnmanagedSpaceRegistry(
                connection: connection,
                client: spaceDouble.makeUnmanagedClient(),
                policy: ParkPolicy(strategy: .automatic(level: 400)),
                stateDirectory: stateDirectory,
                now: { clock.now },
            )
            let frame = CGRect(x: 100, y: 120, width: 640, height: 480)
            let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            let parked = try registry.park(windowID: 77, originalFrame: frame, displayBounds: display, currentSpaceID: 5)
            expectNoDifference(parked.destination, .unmanagedSpace(spaceID: 900))
            expectNoDifference(FileManager.default.fileExists(atPath: journalURL.path(percentEncoded: false)), true)

            spaceDouble.state.withLock { current in current.failMoveWindows = true }
            let failingRelaunch = UnmanagedSpaceRegistry(
                connection: connection,
                client: spaceDouble.makeUnmanagedClient(),
                stateDirectory: stateDirectory,
            )
            let failedRecovery = try failingRelaunch.recoverPendingJournal()
            expectNoDifference(failedRecovery.isEmpty, true)
            expectNoDifference(FileManager.default.fileExists(atPath: journalURL.path(percentEncoded: false)), true)

            spaceDouble.state.withLock { current in current.failMoveWindows = false }
            let relaunched = UnmanagedSpaceRegistry(
                connection: connection,
                client: spaceDouble.makeUnmanagedClient(),
                stateDirectory: stateDirectory,
            )
            let recovered = try relaunched.recoverPendingJournal()
            expectNoDifference(recovered.map(\.windowID), [77])
            expectNoDifference(spaceDouble.state.withLock(\.movedCalls).last?.spaceID, 5)
            expectNoDifference(spaceDouble.state.withLock(\.movedCalls).map(\.options), [0x7, 0x7])
            expectNoDifference(spaceDouble.state.withLock(\.destroyedSpaces), [900])

            spaceDouble.state.withLock { current in current.spacesAvailable = false }
            let fallback = try relaunched.park(windowID: 88, originalFrame: frame, displayBounds: display)
            expectNoDifference(fallback.destination, .offscreenCorner(CGPoint(x: 1919, y: 1079)))
            try relaunched.shutdown()
            expectNoDifference(spaceDouble.state.withLock(\.restoredFrames)[88], frame)

            let displayUUID = UUID()
            let switcher = SpaceSwitcher(
                connection: connection,
                client: spaceDouble.makeSwitchClient(
                    displays: [
                        ManagedDisplayRecord(
                            displayUUID: displayUUID,
                            spaces: [
                                SpaceRecord(id: 201, attributes: [.orderedIn]),
                                SpaceRecord(id: 202),
                            ],
                        )
                    ]
                ),
                policy: SpaceSwitchPolicy(settleDuration: .zero),
            )
            try await switcher.switchToNativeSpace(.space(2))
            let switched = spaceDouble.state.withLock(\.switchedSpaces)
            expectNoDifference(switched.count, 1)
            expectNoDifference(switched.first?.displayUUID, displayUUID.uuidString)
            expectNoDifference(switched.first?.spaceID, 202)

            try switcher.setSpacesVisible(true, spaceIDs: [201, 202])
            let visibility = spaceDouble.state.withLock(\.visibilityUpdates)
            expectNoDifference(visibility.count, 1)
            expectNoDifference(visibility.first?.spaceIDs, [201, 202])
            expectNoDifference(visibility.first?.visible, true)
        }
    }

    @Test
    func performsBatchedWindowTransactionsAndAppliesStrictCatalogFiltering() throws {
        let double = TestServerTransport()
        let connection = try ServerConnection(transport: double.makeTransport())
        try connection.performTransaction([
            .alpha(10, 0.5),
            .order(10, placement: .above),
        ])
        expectNoDifference(double.state.withLock(\.transactionBatches).count, 1)

        let windows = [
            WindowRecord(id: 1, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), tags: [.document], ownerName: "Terminal"),
            WindowRecord(id: 2, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 400, height: 300), parentID: 1, tags: [.document], ownerName: "Terminal"),
            WindowRecord(id: 3, ownerPID: 20, bounds: CGRect(x: 0, y: 0, width: 300, height: 300), tags: [.floating], ownerName: "PIPAgent"),
            WindowRecord(id: 4, ownerPID: 30, bounds: CGRect(x: 0, y: 0, width: 300, height: 300), tags: [], ownerName: "Finder"),
        ]
        let catalog = WindowCatalog(
            connection: connection,
            source: .snapshot(windows),
        )
        expectNoDifference(catalog.windows(matching: .strict).map(\.id), [1])
        expectNoDifference(windows[0].resolvedCornerRadii.topLeading, BezelRadii.standardWindowCorner)
    }

    @Test
    func readsDraggingFrameAndRoundTripsCursorShapeWireFormat() async throws {
        let cursorController = CursorController(
            cursorLocation: { CGPoint(x: 320, y: 240) },
            current: { draggingFrame in
                DesktopCursor(
                    location: CGPoint(x: 320, y: 240),
                    scale: 2,
                    seed: 17,
                    shape: .system(name: "pointingHand"),
                    draggingFrame: draggingFrame,
                )
            },
            warp: { _ in },
        )

        expectNoDifference(cursorController.cursorLocation(), CGPoint(x: 320, y: 240))

        let draggingWindow = WindowRecord(
            id: 41,
            ownerPID: 501,
            bounds: CGRect(x: 100, y: 200, width: 64, height: 48),
            level: DesktopCursor.draggingWindowLevel,
            alpha: 1,
        )
        let cursor = await cursorController.currentCursor(windows: [draggingWindow])
        expectNoDifference(cursor?.draggingFrame, CGRect(x: 100, y: 200, width: 64, height: 48))
        expectNoDifference(cursor?.shape, .system(name: "pointingHand"))

        let customShape = DesktopCursor.Shape.custom(digest: "abcd", hotSpot: CGPoint(x: 4, y: 4), size: CGSize(width: 24, height: 24))
        let encoded = try JSONEncoder().encode(customShape)
        let decoded = try JSONDecoder().decode(DesktopCursor.Shape.self, from: encoded)
        expectNoDifference(decoded, customShape)
    }
}
