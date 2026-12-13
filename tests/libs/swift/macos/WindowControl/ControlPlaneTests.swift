internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Darwin
internal import Desktop
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import Synchronization
internal import System
internal import Tagged
internal import TestSupport
internal import Testing
internal import TestingSupport
internal import WindowServer

@testable internal import WindowControl

// --- [MODELS] --------------------------------------------------------------------------

private struct SocketReply<Result: Decodable>: Decodable {
    let id: Int
    let result: Result
}

private struct ScheduledClock: Clock {
    let now = ContinuousClock.now
    let minimumResolution = Duration.zero
    let wait: @Sendable (Duration) async throws -> Void

    func sleep(until deadline: ContinuousClock.Instant, tolerance _: Duration?) async throws { try await wait(now.duration(to: deadline)) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite("WindowControlPlane", .timeLimit(.minutes(1))) struct ControlPlaneTests {
    // --- [URL_ROUTER]

    @Test func urlRouterParsesInjectedSchemeCommandsTargetsAndQueries() throws {
        let router = { (text: String) throws in try WindowControlRequest(#require(URL(string: text)), scheme: "myapp-wm") }

        let leftHalf = try router("myapp-wm://left-half")
        expectNoDifference(leftHalf, .execute(command: .place(action: .region(rect: WindowPlacement.leftHalf)), target: .focused))

        let fill = try router("myapp-wm://fill?target=cursor:120,340")
        expectNoDifference(fill, .execute(command: .place(action: .fill(avoiding: [])), target: .underCursor(point: CGPoint(x: 120, y: 340))))

        let moved = try router("myapp-wm://move?dx=40&dy=-20&target=frontmost")
        expectNoDifference(moved, .execute(command: .place(action: .move(delta: CGVector(dx: 40, dy: -20))), target: .frontmost))

        let resized = try router("myapp-wm://resize?edge=trailing&delta=80&pin=10")
        expectNoDifference(resized, .execute(command: .place(action: .resize(edge: .right, delta: 80, pinThreshold: 10)), target: .focused))

        let displayMove = try router("myapp-wm://display?selector=2")
        expectNoDifference(displayMove, .execute(command: .display(selector: .index(slot: 2)), target: .focused))

        let stripFill = try router("myapp-wm://strip-resize?mode=fill")
        expectNoDifference(stripFill, .execute(command: .stripResize(size: .fillRemaining), target: .focused))

        let targetedZone = try router("myapp-wm://execute/zone-span?start=0&end=2&target=window:42")
        expectNoDifference(targetedZone, .execute(command: .zoneSpan(start: 0, end: 2), target: .window(id: 42)))

        let appTarget = try router("myapp-wm://command/stash?edge=left&target=app:com.example.Notes")
        expectNoDifference(appTarget, .execute(command: .stash(edge: .left), target: .application(bundleID: "com.example.Notes")))

        let query = try router("myapp-wm://query/windows")
        expectNoDifference(query, .query(kind: .windows))

        let grid = try router("myapp-wm://grid?columns=3&rows=2&column=1&row=0&columnSpan=2&rowSpan=1")
        expectNoDifference(grid, .execute(command: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 3, rows: 2, column: 1, row: 0, columnSpan: 2, rowSpan: 1))), target: .focused))
    }

    @Test func urlRouterRejectsWrongSchemeAndInvalidParameters() {
        let router = { (text: String) throws in try WindowControlRequest(#require(URL(string: text)), scheme: "custom-wm") }

        let wrongScheme = #expect(throws: WindowControlError.self) { try router("other://maximize") }
        let scheme: (expected: String, actual: String?)? =
            switch wrongScheme?.reason {
            case .unsupportedScheme(let expected, let actual): (expected, actual)
            default: nil
            }
        expectNoDifference(scheme?.expected, "custom-wm")
        expectNoDifference(scheme?.actual, "other")

        let missingParam = #expect(throws: WindowControlError.self) { try router("custom-wm://zone") }
        expectNoDifference(missingParam?.reason[case: \.missingQueryParameter], .index)

        let badTarget = #expect(throws: WindowControlError.self) { try router("custom-wm://maximize?target=window:abc") }
        expectNoDifference(badTarget?.reason[case: \.unknownTarget], "window:abc")

        let unknownCmd = #expect(throws: WindowControlError.self) { try router("custom-wm://warp-drive") }
        expectNoDifference(unknownCmd?.reason[case: \.unknownCommand], "warp-drive")
    }

    // --- [KEYED_CODEC]

    @Test(arguments: [
        (#"{"execute":{"command":{"_tag":"tileBalance"}}}"#, WindowControlRequest.execute(command: .tileBalance)), (#"{"query":{"kind":"windows"}}"#, .query(kind: .windows)),
        (#"{"query":{}}"#, .query())
    ]) func decodesKeyedClientRequestsAndAppliesOmittedDefaults(payload: String, expected: WindowControlRequest) throws {
        let request = try JSONDecoder().decode(WindowControlRequest.self, from: Data(payload.utf8))
        expectNoDifference(request, expected)
    }

    // --- [WINDOW_CONTROLLER_AND_SERVER]

    @Test func windowControllerDispatchesEffectsAndSchedulesDebouncedStashReveal() async throws {
        let recordedFrames = Mutex<[FrameWriteRequest]>([])
        let recordedToasts = Mutex<[String]>([])
        let effects: @Sendable (DesktopEffect) async -> Void = { effect in
            switch effect {
            case .writeFrames(let requests): recordedFrames.withLock { frames in frames.append(contentsOf: requests) }
            case .flashToast(let title, _, _): recordedToasts.withLock { titles in titles.append(title) }
            default: ()
            }
        }
        var policy = DesktopPolicy.standard
        policy.stash.hoverRevealDebounce = .milliseconds(620)
        let initialState = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 77, pid: 700)], policy: policy)
        let layouts = Mutex<[WorkspaceLayoutSnapshot]>([])
        let persistence = LayoutPersistence(
            loadAll: { layouts.withLock { $0 } }, save: { layout in layouts.withLock { items in items = items.filter { item in item.id != layout.id } + [layout] } },
            delete: { id in layouts.withLock { items in items.removeAll { item in item.id == id } } })
        let (requests, requested) = AsyncStream<Duration>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        defer {
            requested.finish()
            release.finish()
        }
        let clock = ScheduledClock { delay in
            requested.yield(delay)
            _ = await releases.first { _ in true }
            try Task.checkCancellation()
        }
        let controller = WindowController(stateDirectory: nil, initialState: initialState, layoutPersistence: persistence, effects: effects, clock: clock)

        let summary = try await controller.execute(.place(action: .region(rect: WindowPlacement.maximize)))
        expectNoDifference(summary.focusedWindowID, 77)
        expectNoDifference(summary.resolvedWindowID, 77)
        let written = recordedFrames.withLock { log in log }
        let usableBounds = DesktopFixtures.primaryDisplay.usableBounds
        let placement = WindowPlacement.resolve(.region(rect: WindowPlacement.maximize), in: usableBounds)
        let before = try #require(initialState.windows[77])
        expectNoDifference(summary.frames, [WindowFrameChange(windowID: 77, previous: before.frame, requested: usableBounds, achieved: usableBounds)])
        expectNoDifference(written, [FrameWriteRequest(windowID: 77, pid: 700, targetFrame: usableBounds, lane: .ordinary, placement: placement)])

        _ = await controller.dispatch(.execute(command: .stash(edge: .left)))
        let snapshots = await controller.snapshots()
        _ = await controller.dispatch(.input(.pointerMoved(location: CGPoint(x: 4, y: 200), timestamp: .milliseconds(100))))
        let scheduled = await requests.first { _ in true }
        expectNoDifference(scheduled, .milliseconds(620))
        let beforeDelay = await controller.snapshot.stashed.first
        expectNoDifference(beforeDelay?.windowID, 77)
        expectNoDifference(beforeDelay?.isRevealed, false)

        release.finish()
        let afterDelay = await snapshots.first { snapshot in snapshot.stashed.contains { $0.windowID == 77 && $0.isRevealed } }
        expectNoDifference(afterDelay?.stashed.first?.windowID, 77)

        _ = await controller.dispatch(.execute(command: .workspace(action: .capture(named: "Daily"))))
        let saved = layouts.withLock { $0 }
        expectNoDifference(saved.map(\.name), ["Daily"])
        #expect(recordedToasts.withLock { log in log.contains("Daily") })

        let missingLayout = await #expect(throws: WindowControlError.self) { try await controller.execute(.workspace(action: .applyNamed(name: "Nonexistent"))) }
        expectNoDifference(missingLayout?.reason[case: \.layoutNotFound], "Nonexistent")

        _ = await controller.shutdown()
        #expect(await controller.state.stash.entries.isEmpty)
    }

    @Test(.socketDirectory) func controlServerRejectsPeersOutsideConfiguredUID() async throws {
        let socketPath = FilePath(try #require(TemporaryDirectory.current).appending(component: "denied.sock").path(percentEncoded: false))
        let controller = WindowController(effects: { _ in })
        let (failures, drop) = AsyncStream<WindowControlError>.makeStream()
        defer { drop.finish() }
        try await UnixSocket.withClient(at: socketPath, receiveTimeout: .seconds(2)) { ready in
            try await controller.serve(at: socketPath, requestTimeout: .seconds(2), allowedUser: UserID(rawValue: Darwin.geteuid() &+ 1), onReady: ready, onDrop: { error in drop.yield(error) })
        } client: { peer in
            let failure = try #require(await failures.first { _ in true })
            expectNoDifference(failure.reason[case: \.rpc]?.reason[case: \.peer], UserID(rawValue: Darwin.geteuid()))
            expectNoDifference(try peer.readLine(), Data())
        }
    }

    @Test(.socketDirectory) func controlServerPreservesExecuteAndQuerySocketMethods() async throws {
        let socketPath = FilePath(try #require(TemporaryDirectory.current).appending(component: "allowed.sock").path(percentEncoded: false))
        let controller = WindowController(effects: { _ in })
        try await UnixSocket.withClient(at: socketPath, receiveTimeout: .seconds(2)) { ready in
            try await controller.serve(at: socketPath, requestTimeout: .zero, onReady: ready, onDrop: { Issue.record($0) })
        } client: { peer in
            _ = try peer.writeAll(Data((#"{"jsonrpc":"2.0","id":1,"method":"execute","params":{"command":{"_tag":"tileBalance"}}}"# + "\n").utf8))
            let executed = try JSONDecoder().decode(SocketReply<WindowControlReply>.self, from: peer.readLine())
            expectNoDifference(executed.id, 1)
            expectNoDifference(
                executed.result,
                .executed(summary: CommandExecutionSummary(command: .tileBalance, target: .focused, modifiers: [], resolvedWindowID: nil, frames: [], spaceSwitch: nil, focusedWindowID: nil)))
            _ = try peer.writeAll(Data((#"{"jsonrpc":"2.0","id":2,"method":"query"}"# + "\n").utf8))
            let queried = try JSONDecoder().decode(SocketReply<WindowControlReply>.self, from: peer.readLine())
            let snapshot = await controller.snapshot
            expectNoDifference(queried.id, 2)
            expectNoDifference(queried.result, .desktop(snapshot: snapshot))
            _ = try peer.writeAll(Data((#"{"jsonrpc":"2.0","id":3,"method":"query","params":{"kind":"windows"}}"# + "\n").utf8))
            let selected = try JSONDecoder().decode(SocketReply<WindowControlReply>.self, from: peer.readLine())
            expectNoDifference(selected.id, 3)
            expectNoDifference(selected.result, .windows(items: snapshot.windows, projected: snapshot.projectedWindowIDs))
        }
    }

    @Test func windowControllerExecutesAndSnapshotsDesktop() async throws {
        let controller = WindowController(initialState: DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 88)]), effects: { _ in })

        let summary = try await controller.execute(.place(action: .region(rect: WindowPlacement.leftHalf)))
        expectNoDifference(summary.focusedWindowID, 88)

        let snapshot = await controller.snapshot
        expectNoDifference(snapshot.windows.map(\.id), [88])
        expectNoDifference(snapshot.mode, .idle)
    }

    @Test func windowCommandEntityQueryFiltersCatalogDeterministically() throws {
        let query = WindowCommandEntityQuery()
        let all = query.allEntities()
        let router = { (id: String) throws in try WindowControlRequest(#require(URL(string: "custom-wm://\(id)")), scheme: "custom-wm") }
        let presets = PlacementPreset.catalog
        expectNoDifference(presets.map { entry in all.first { entity in entity.id == entry.id }?.command }, presets.map(\.preset.command))
        expectNoDifference(Set(all.map(\.id)).count, all.count)

        let matched = query.entities(matching: "Half")
        expectNoDifference(Set(matched.map(\.id)), ["left-half", "right-half", "top-half", "bottom-half", "center-half", "vertical-center-half"])

        let byID = query.entities(for: ["maximize", "undo", "fill"])
        expectNoDifference(byID.map(\.id), ["maximize", "fill", "undo"])
        expectNoDifference(try all.map { entity in try router(entity.id) }, all.map { entity in WindowControlRequest.execute(command: entity.command) })
    }

    // --- [COMMANDS]

    private static let namedPresetCases: [(String, CGRect)] = [
        ("center-two-thirds", CGRect(x: 120, y: 0, width: 480, height: 600)), ("top-right-third", CGRect(x: 240, y: 0, width: 480, height: 300)),
        ("bottom-center-left-eighth", CGRect(x: 180, y: 300, width: 180, height: 300)), ("middle-center-right-twelfth", CGRect(x: 360, y: 200, width: 180, height: 200)),
        ("lower-middle-left-sixteenth", CGRect(x: 0, y: 300, width: 180, height: 150))
    ]

    @Test(arguments: Self.namedPresetCases) func namedPresetResolvesToItsDeclaredGridCell(id: String, expected: CGRect) throws {
        let entry = try #require(PlacementPreset.catalog.first { $0.id == id })
        let placement = try #require(WindowPlacement.resolve(entry.preset.action, in: CGRect(x: 0, y: 0, width: 720, height: 600)))
        expectNoDifference(placement.frame, expected)
    }

    @Test func oppositeCommandsReflectRegionsAndReverseDirectionalCommands() {
        let topLeft = WindowCommand.place(action: .region(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.25)))
        expectNoDifference(topLeft.opposite, .place(action: .region(rect: CGRect(x: 0.5, y: 0.75, width: 0.5, height: 0.25))))
        expectNoDifference(PlacementPreset.leftThird.command.opposite, PlacementPreset.rightThird.command)
        expectNoDifference(PlacementPreset.rightThird.command.opposite, PlacementPreset.leftThird.command)
        expectNoDifference(WindowCommand.tileFocus(direction: .up).opposite, .tileFocus(direction: .down))
        expectNoDifference(WindowCommand.stripMove(offset: 3).opposite, .stripMove(offset: -3))
        expectNoDifference(WindowCommand.place(action: .scale(axes: [.horizontal], factor: 2, minimum: nil)).opposite, .place(action: .scale(axes: [.horizontal], factor: 0.5, minimum: nil)))
        expectNoDifference(WindowCommand.system(command: .close).opposite, nil)
    }

    @Test func targetRequirementUsesSelectedPairBranchAndWindowScopedCycleProgress() {
        let paired = WindowCommand.paired(primary: .space(selector: .next), opposite: .undo)
        #expect(!paired.requiresTargetWindow())
        #expect(paired.requiresTargetWindow(shiftHeld: true))
        let command = WindowCommand.cycle(id: "global-effects", steps: [.stripCenter, .space(selector: .next)], reverseOnShift: true)
        #expect(command.requiresTargetWindow())
        #expect(WindowCommand.paired(primary: command, opposite: .stripCenter).requiresTargetWindow())
        #expect(!WindowCommand.paired(primary: command, opposite: .stripCenter).requiresTargetWindow(shiftHeld: true))
    }

    @Test func roundTripsTaggedWindowCommandJSONAndMatchesRules() throws {
        let command = WindowCommand.paired(primary: .place(action: .region(rect: WindowPlacement.leftHalf)), opposite: .place(action: .region(rect: WindowPlacement.rightHalf)))
        let json = try JSONEncoder().encode(command)
        let encoded = try JSONDecoder().decode([String: JSONValue].self, from: json)
        expectNoDifference(encoded["_tag"], .string("paired"))
        expectNoDifference(try JSONDecoder().decode(WindowCommand.self, from: json), command)

        let matcher = RuleMatcher(rules: [WindowRule(outcome: WindowRuleOutcome(zoneIndex: 2), appBundlePattern: RulePattern(rawValue: "^com\\.example\\."))], excludedApps: ["com.example.ignored"])
        expectNoDifference(matcher.matching(RuleTarget(appBundleID: "com.example.editor", title: "Doc")).first?.outcome.zoneIndex, 2)
        expectNoDifference(matcher.matching(RuleTarget(appBundleID: "com.example.ignored", title: "Doc")), [])
    }

    // --- [RULES]

    @Test func ruleCompilationKeepsMissingPatternsDistinctFromInvalidPatternsAndRoundTrips() throws {
        let valid = WindowRule(outcome: WindowRuleOutcome(zoneIndex: 1), titlePattern: RulePattern(rawValue: "^Report \\d+$"), rolePattern: RulePattern(rawValue: "^AXWindow$"))
        let unconstrained = WindowRule(outcome: WindowRuleOutcome(zoneIndex: 3))
        let matcher = RuleMatcher(rules: [valid, unconstrained], excludedApps: ["ignore"])
        let roundTrip = try JSONDecoder().decode(RuleMatcher.self, from: JSONEncoder().encode(matcher))
        expectNoDifference(roundTrip, matcher)
        expectNoDifference(RulePattern(rawValue: "["), nil)
        expectNoDifference(roundTrip.matching(RuleTarget(appBundleID: "app", title: "Report 82", role: "AXWindow")).compactMap(\.outcome.zoneIndex), [1, 3])
        expectNoDifference(roundTrip.matching(RuleTarget(appBundleID: "app", title: "Report 82")).compactMap(\.outcome.zoneIndex), [3])
        #expect(roundTrip.matching(RuleTarget(appBundleID: "ignore", title: "Report 82", role: "AXWindow")).isEmpty)
    }

    @Test func legacyRuleJSONRetainsItsFieldContract() throws {
        let ruleJSON = """
            {"id":"CAFECAFE-0000-4000-8000-000000000001","titlePattern":"^Document$","outcome":{"zoneIndex":7,"isOneShot":false}}
            """
        let rule = try JSONDecoder().decode(WindowRule.self, from: Data(ruleJSON.utf8))
        expectNoDifference(rule.titlePattern?.rawValue, "^Document$")
        expectNoDifference(rule.appBundlePattern, nil)
        #expect(rule.matches(RuleTarget(appBundleID: "app", title: "Document")))
        let encoded = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(rule))
        expectNoDifference(encoded["titlePattern"], .string("^Document$"))
        expectNoDifference(encoded["titleExpression"], nil)
    }
}
