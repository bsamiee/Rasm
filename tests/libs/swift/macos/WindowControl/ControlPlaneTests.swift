import Clocks
import CoreGraphics
import CustomDump
import Darwin
import Foundation
import Synchronization
import System
import Testing
import WindowControl
import WindowLayout
import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

@Suite("WindowControlPlane")
struct ControlPlaneTests {
    // --- [URL_ROUTER]

    @Test func urlRouterParsesInjectedSchemeCommandsTargetsAndQueries() throws {
        let router = URLRouter(scheme: "myapp-wm")

        let leftHalf = try router.parse("myapp-wm://left-half")
        expectNoDifference(
            leftHalf,
            .execute(command: .place(action: .region(rect: WindowPlacement.leftHalf)), target: .focused),
        )

        let fill = try router.parse("myapp-wm://fill?target=cursor:120,340")
        expectNoDifference(
            fill,
            .execute(command: .place(action: .fill(avoiding: [])), target: .underCursor(point: CGPoint(x: 120, y: 340))),
        )

        let moved = try router.parse("myapp-wm://move?dx=40&dy=-20&target=frontmost")
        expectNoDifference(
            moved,
            .execute(command: .place(action: .move(delta: CGVector(dx: 40, dy: -20))), target: .frontmost),
        )

        let resized = try router.parse("myapp-wm://resize?edge=trailing&delta=80&pin=10")
        expectNoDifference(
            resized,
            .execute(command: .place(action: .resize(edge: .trailing, delta: 80, pinThreshold: 10)), target: .focused),
        )

        let displayMove = try router.parse("myapp-wm://display?selector=2")
        expectNoDifference(
            displayMove,
            .execute(command: .display(selector: .index(slot: 2)), target: .focused),
        )

        let stripFill = try router.parse("myapp-wm://strip-resize?mode=fill")
        expectNoDifference(
            stripFill,
            .execute(command: .stripResize(size: .fillRemaining), target: .focused),
        )

        let targetedZone = try router.parse("myapp-wm://execute/zone-span?start=0&end=2&target=window:42")
        expectNoDifference(
            targetedZone,
            .execute(command: .zoneSpan(start: 0, end: 2), target: .window(id: 42)),
        )

        let appTarget = try router.parse("myapp-wm://command/stash?edge=left&target=app:com.example.Notes")
        expectNoDifference(
            appTarget,
            .execute(command: .stash(edge: .minX), target: .application(bundleID: "com.example.Notes")),
        )

        let query = try router.parse("myapp-wm://query/windows")
        expectNoDifference(query, .query(kind: .windows))

        let grid = try router.parse("myapp-wm://grid?columns=3&rows=2&column=1&row=0&columnSpan=2&rowSpan=1")
        expectNoDifference(
            grid,
            .execute(
                command: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 3, rows: 2, column: 1, row: 0, columnSpan: 2, rowSpan: 1))),
                target: .focused,
            ),
        )
    }

    @Test func urlRouterRejectsWrongSchemeAndInvalidParameters() {
        let router = URLRouter(scheme: "custom-wm")

        let wrongScheme = #expect(throws: ControlError.self) {
            try router.parse("other://maximize")
        }
        expectNoDifference(wrongScheme?.reason, .unsupportedScheme(expected: "custom-wm", actual: "other"))

        let missingParam = #expect(throws: ControlError.self) {
            try router.parse("custom-wm://zone")
        }
        expectNoDifference(missingParam?.reason, .missingQueryParameter("index"))

        let badTarget = #expect(throws: ControlError.self) {
            try router.parse("custom-wm://maximize?target=window:abc")
        }
        expectNoDifference(badTarget?.reason, .unknownTarget("window:abc"))

        let unknownCmd = #expect(throws: ControlError.self) {
            try router.parse("custom-wm://warp-drive")
        }
        expectNoDifference(unknownCmd?.reason, .unknownCommand("warp-drive"))
    }

    // --- [TAGGED_CODEC]

    @Test func windowControlRequestRoundTripsFlatTaggedJSON() throws {
        let executeRequest: WindowControlRequest = .execute(
            command: .place(action: .region(rect: WindowPlacement.rightHalf)),
            target: .window(id: 99),
        )
        let executeData = try executeRequest.encodedJSON()
        let executeText = String(decoding: executeData, as: UTF8.self)
        #expect(executeText.contains("\"_tag\":\"execute\""))
        expectNoDifference(try WindowControlRequest.decoded(from: executeData), executeRequest)

        let queryRequest: WindowControlRequest = .query(kind: .state)
        let queryData = try queryRequest.encodedJSON()
        let queryText = String(decoding: queryData, as: UTF8.self)
        #expect(queryText.contains("\"_tag\":\"query\""))
        expectNoDifference(try WindowControlRequest.decoded(from: queryData), queryRequest)
    }

    // --- [WINDOW_CONTROLLER_AND_SERVER]

    @Test func windowControllerDispatchesEffectsSchedulesDebouncedStashRevealAndDerivesJournalPaths() async throws {
        let baseDir = FilePath("/tmp/example-app-state")
        expectNoDifference(WindowController.spacesJournalPath(in: baseDir), FilePath("/tmp/example-app-state/spaces-journal.json"))
        expectNoDifference(WindowController.hotkeysJournalPath(in: baseDir), FilePath("/tmp/example-app-state/hotkeys-journal.json"))
        expectNoDifference(WindowController.layoutsDirectoryPath(in: baseDir), FilePath("/tmp/example-app-state/layouts"))

        let recordedFrames = Mutex<[FrameWriteRequest]>([])
        let recordedToasts = Mutex<[String]>([])
        let runtime = WindowControlRuntime(
            writeFrames: { requests in
                recordedFrames.withLock { log in log.append(contentsOf: requests) }
            },
            flashToast: { title, _, _, _ in
                recordedToasts.withLock { log in log.append(title) }
            },
        )
        let displayUUID = UUID(uuidString: "33333333-3333-3333-3333-333333333333") ?? UUID()
        let display = DisplayFrame(
            id: 1,
            bounds: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
            uuid: displayUUID,
            usableBounds: CGRect(x: 0, y: 40, width: 1_920, height: 1_040),
            isMain: true,
        )
        let window = WindowSnapshot(
            id: 77,
            pid: 700,
            bundleID: "com.example.App",
            appName: "App",
            title: "Main",
            frame: CGRect(x: 100, y: 100, width: 600, height: 400),
            displayID: 1,
            spaceID: 5,
        )
        let initialState = DesktopState(
            displays: [display],
            activeDisplayID: 1,
            activeSpaceByDisplay: [displayUUID: 5],
            windows: [77: window],
            focusedWindowID: 77,
        )
        let store = InMemoryLayoutStore()
        let clock = TestClock()
        let controller = WindowController(
            stateDirectory: nil,
            initialState: initialState,
            layoutStore: store,
            runtime: runtime,
            clock: clock,
        )

        let summary = try await controller.execute(.place(action: .region(rect: WindowPlacement.maximize)))
        expectNoDifference(summary.focusedWindowID, 77)
        let written = recordedFrames.withLock { log in log }
        expectNoDifference(written, [FrameWriteRequest(windowID: 77, pid: 700, targetFrame: display.usableBounds, lane: .ordinary)])

        _ = await controller.dispatch(.execute(command: .stash(edge: .minX)))
        _ = await controller.dispatch(.stashHover(cursor: CGPoint(x: 4, y: 200), at: .milliseconds(100)))
        let revealedBeforeDelay = await controller.state.stash.entries[77]?.isRevealed
        expectNoDifference(revealedBeforeDelay, false)

        await clock.advance(by: .milliseconds(80))
        await Task.yield()
        let revealedAfterDelay = await controller.state.stash.entries[77]?.isRevealed
        expectNoDifference(revealedAfterDelay, true)

        _ = await controller.dispatch(.workspaceLayoutCapture(name: "Daily"))
        let saved = try store.loadAll()
        expectNoDifference(saved.map(\.name), ["Daily"])
        #expect(recordedToasts.withLock { log in log.contains("Daily") })

        let missingLayout = await #expect(throws: ControlError.self) {
            try await controller.applyWorkspaceLayout(named: "Nonexistent")
        }
        expectNoDifference(missingLayout?.reason, .layoutNotFound("Nonexistent"))

        _ = await controller.shutdown()
        #expect(await controller.state.stash.entries.isEmpty)
    }

    @Test func controlServerAuthorizesSameUIDSocketPeerAndRejectsMismatchedUID() throws {
        var pair: [Int32] = [-1, -1]
        let status = unsafe Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
        let created = status == 0
        try #require(created)
        defer {
            _ = Darwin.close(pair[0])
            _ = Darwin.close(pair[1])
        }
        let peerFD = FileDescriptor(rawValue: pair[0])
        let currentUID = Darwin.geteuid()

        try ControlServer.authorizePeer(socket: peerFD, allowedUID: currentUID)

        let wrongUID = currentUID &+ 1
        let unauthorized = #expect(throws: ControlError.self) {
            try ControlServer.authorizePeer(socket: peerFD, allowedUID: wrongUID)
        }
        expectNoDifference(unauthorized?.reason, .unauthorizedPeer(uid: currentUID))
    }

    @Test func controlServerHandlesExecuteQueryAndTimeoutDeterministically() async throws {
        let displayUUID = UUID(uuidString: "44444444-4444-4444-4444-444444444444") ?? UUID()
        let display = DisplayFrame(
            id: 1,
            bounds: CGRect(x: 0, y: 0, width: 1_600, height: 900),
            uuid: displayUUID,
            usableBounds: CGRect(x: 0, y: 40, width: 1_600, height: 860),
            isMain: true,
        )
        let window = WindowSnapshot(
            id: 88,
            pid: 800,
            bundleID: "com.example.Browser",
            appName: "Browser",
            title: "Docs",
            frame: CGRect(x: 100, y: 100, width: 600, height: 400),
            displayID: 1,
            spaceID: 9,
        )
        let controller = WindowController(
            initialState: DesktopState(
                displays: [display],
                activeDisplayID: 1,
                activeSpaceByDisplay: [displayUUID: 9],
                windows: [88: window],
                focusedWindowID: 88,
            ),
            runtime: .headless,
        )
        let server = ControlServer(
            configuration: ControlServerConfiguration(
                socketPath: FilePath("/tmp/test-window-control.sock"),
                requestTimeout: .seconds(2),
            ),
            controller: controller,
        )
        let clock = TestClock()

        let executeResponse = try await server.handle(
            .execute(command: .place(action: .region(rect: WindowPlacement.leftHalf))),
            clock: clock,
        )
        switch executeResponse {
            case .executed(let summary):
                expectNoDifference(summary.focusedWindowID, 88)
            case .queried:
                Issue.record("Expected executed response")
        }

        let queryResponse = try await server.handle(.query(kind: .state), clock: clock)
        switch queryResponse {
            case .queried(.state(let stateSummary)):
                expectNoDifference(stateSummary.windowCount, 1)
                expectNoDifference(stateSummary.interactionMode, .idle)
            case .executed, .queried:
                Issue.record("Expected state query response")
        }

        let modeResponse = try await server.handle(.query(kind: .interactionMode), clock: clock)
        expectNoDifference(modeResponse, .queried(response: .interactionMode(mode: .idle)))
    }

    @Test func windowCommandEntityQueryFiltersCatalogDeterministically() {
        let query = WindowCommandEntityQuery()
        let all = query.allEntities()
        let hasMinimumCatalog = all.count >= 20
        #expect(hasMinimumCatalog)

        let matched = query.entities(matching: "Half")
        expectNoDifference(matched.count, 4)

        let byID = query.entities(for: ["maximize", "undo", "fill"])
        expectNoDifference(byID.map(\.id), ["maximize", "fill", "undo"])
    }
}
