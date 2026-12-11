internal import Clocks
internal import CoreGraphics
internal import CustomDump
internal import Darwin
internal import Errors
internal import Foundation
internal import RPC
internal import Synchronization
internal import System
internal import Testing
internal import WindowControl
internal import WindowLayout
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

private struct SocketReply: Decodable {
    let id: Int
    let result: WindowControlResponse
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func connectSocket(at path: FilePath) throws -> FileDescriptor {
    var address = sockaddr_un()
    let pathBytes = Array(path.string.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Errno.fileNameTooLong }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { target in
        unsafe target.copyBytes(from: pathBytes)
    }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Errno(rawValue: errno) }
    var noSigPipe: Int32 = 1
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    let configured =
        unsafe Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0
        && (unsafe Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))) == 0
    let connected =
        configured
        && withUnsafeBytes(of: address) { bytes in
            unsafe bytes.withMemoryRebound(to: sockaddr.self) { socketAddress in
                unsafe Darwin.connect(fd, socketAddress.baseAddress, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    guard connected else {
        let error = Errno(rawValue: errno)
        _ = Darwin.close(fd)
        throw error
    }
    return FileDescriptor(rawValue: fd)
}

private func readLine(from fd: FileDescriptor) throws -> Data {
    var collected = Data()
    var byte: UInt8 = 0
    while true {
        let count = unsafe Darwin.read(fd.rawValue, &byte, 1)
        guard count > 0 else { throw count == 0 ? Errno.brokenPipe : Errno(rawValue: errno) }
        if byte == UInt8(ascii: "\n") { return collected }
        collected.append(byte)
    }
}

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

        let wrongScheme = #expect(throws: DomainError<ControlReason>.self) {
            try router.parse("other://maximize")
        }
        expectNoDifference(wrongScheme?.reason, .unsupportedScheme(expected: "custom-wm", actual: "other"))

        let missingParam = #expect(throws: DomainError<ControlReason>.self) {
            try router.parse("custom-wm://zone")
        }
        expectNoDifference(missingParam?.reason, .missingQueryParameter("index"))

        let badTarget = #expect(throws: DomainError<ControlReason>.self) {
            try router.parse("custom-wm://maximize?target=window:abc")
        }
        expectNoDifference(badTarget?.reason, .unknownTarget("window:abc"))

        let unknownCmd = #expect(throws: DomainError<ControlReason>.self) {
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
        let effects: @Sendable (DesktopEffect) async -> Void = { effect in
            switch effect {
                case .writeFrames(let requests): recordedFrames.withLock { frames in frames.append(contentsOf: requests) }
                case .flashToast(let title, _, _, _): recordedToasts.withLock { titles in titles.append(title) }
                default: break
            }
        }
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
        let layouts = Mutex<[WorkspaceLayoutSnapshot]>([])
        let persistence = LayoutPersistence(
            loadAll: { layouts.withLock { $0 } },
            save: { layout in layouts.withLock { items in items = items.filter { item in item.id != layout.id } + [layout] } },
            delete: { id in layouts.withLock { items in items.removeAll { item in item.id == id } } },
        )
        let clock = TestClock()
        let controller = WindowController(
            stateDirectory: nil,
            initialState: initialState,
            layoutPersistence: persistence,
            effects: effects,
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
        let saved = layouts.withLock { $0 }
        expectNoDifference(saved.map(\.name), ["Daily"])
        #expect(recordedToasts.withLock { log in log.contains("Daily") })

        let missingLayout = await #expect(throws: DomainError<ControlReason>.self) {
            try await controller.applyWorkspaceLayout(named: "Nonexistent")
        }
        expectNoDifference(missingLayout?.reason, .layoutNotFound("Nonexistent"))

        _ = await controller.shutdown()
        #expect(await controller.state.stash.entries.isEmpty)
    }

    @Test func controlServerRejectsPeersOutsideConfiguredUID() async throws {
        let socketPath = FilePath("/tmp/wm-denied-\(UUID().uuidString.prefix(8)).sock")
        let controller = WindowController(effects: { _ in })
        let server = ControlServer(
            configuration: ControlServerConfiguration(
                socketPath: socketPath,
                requestTimeout: .seconds(2),
                allowedUID: Darwin.geteuid() &+ 1,
            ),
            controller: controller,
        )
        let failures = Mutex<[DomainError<ControlReason>]>([])
        let serving = Task.immediate {
            try await server.serve(onDrop: { error in failures.withLock { errors in errors.append(error) } })
        }
        defer { serving.cancel() }
        let peer = try connectSocket(at: socketPath)
        defer { _ = Darwin.close(peer.rawValue) }
        var byte: UInt8 = 0
        expectNoDifference(unsafe Darwin.read(peer.rawValue, &byte, 1), 0)
        let failure = try #require(failures.withLock { errors in errors.first })
        guard case .rpc(let rpc) = failure.reason, case .transport(let error) = rpc.reason else {
            Issue.record(failure)
            return
        }
        expectNoDifference(error.domain, NSPOSIXErrorDomain)
        expectNoDifference(error.code, Int(Errno.permissionDenied.rawValue))
        serving.cancel()
        try await serving.value
    }

    @Test func controlServerPreservesExecuteAndQuerySocketMethods() async throws {
        let socketPath = FilePath("/tmp/wm-allowed-\(UUID().uuidString.prefix(8)).sock")
        let controller = WindowController(effects: { _ in })
        let server = ControlServer(
            configuration: ControlServerConfiguration(socketPath: socketPath, requestTimeout: .seconds(2)),
            controller: controller,
        )
        let serving = Task.immediate {
            try await server.serve(onDrop: { Issue.record($0) })
        }
        defer { serving.cancel() }
        let peer = try connectSocket(at: socketPath)
        defer { _ = Darwin.close(peer.rawValue) }
        let requests: [(json: String, expected: WindowControlResponse)] = [
            (
                #"{"jsonrpc":"2.0","id":1,"method":"execute","params":{"command":{"_tag":"tileBalance"}}}"#,
                .executed(summary: CommandExecutionSummary(command: .tileBalance, effectCount: 0, focusedWindowID: nil)),
            ),
            (
                #"{"jsonrpc":"2.0","id":2,"method":"query","params":{"kind":"interactionMode"}}"#,
                .queried(response: .interactionMode(mode: "idle")),
            ),
        ]
        for (index, request) in requests.enumerated() {
            _ = try peer.writeAll(Data((request.json + "\n").utf8))
            let reply = try JSONDecoder().decode(SocketReply.self, from: readLine(from: peer))
            expectNoDifference(reply.id, index + 1)
            expectNoDifference(reply.result, request.expected)
        }
        serving.cancel()
        try await serving.value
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
            effects: { _ in },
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
                expectNoDifference(stateSummary.interactionMode, "idle")
            case .executed, .queried:
                Issue.record("Expected state query response")
        }

        let modeResponse = try await server.handle(.query(kind: .interactionMode), clock: clock)
        expectNoDifference(modeResponse, .queried(response: .interactionMode(mode: "idle")))
    }

    @Test func windowCommandEntityQueryFiltersCatalogDeterministically() throws {
        let query = WindowCommandEntityQuery()
        let all = query.allEntities()
        let router = URLRouter(scheme: "custom-wm")
        for preset in WindowPlacement.PlacementPreset.allCases {
            expectNoDifference(all.first { entity in entity.id == preset.rawValue }?.command, preset.command)
            expectNoDifference(try router.resolveCommand(named: preset.rawValue), preset.command)
        }
        expectNoDifference(Set(all.map(\.id)).count, all.count)

        let matched = query.entities(matching: "Half")
        expectNoDifference(Set(matched.map(\.id)), ["left-half", "right-half", "top-half", "bottom-half", "center-half", "vertical-center-half"])

        let byID = query.entities(for: ["maximize", "undo", "fill"])
        expectNoDifference(byID.map(\.id), ["maximize", "fill", "undo"])
        for entity in all {
            expectNoDifference(try router.resolveCommand(named: entity.id), entity.command)
        }
    }
}
