internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Network
internal import System
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

private struct SocketReply<Result: Decodable>: Decodable {
    let id: Int
    let result: Result
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ControlPlaneTests {

    // --- [REQUESTS]

    private static let requests: [(String, WindowControlRequest)] = [
        ("left-half", .execute(command: .place(.frame(by: .region(rect: WindowPlacement.gridRegion(columns: 2)))))),
        ("left-half?modifiers=Shift,control", .execute(command: .place(.frame(by: .region(rect: WindowPlacement.gridRegion(columns: 2)))), modifiers: [.shift, .control])),
        ("fill?target=cursor:120,340", .execute(command: .place(.frame(by: .fill(avoiding: []))), target: .underCursor(point: CGPoint(x: 120, y: 340)))),
        ("place/frame/move?delta=[40,-20]&target=frontmost", .execute(command: .place(.frame(by: .move(delta: CGVector(dx: 40, dy: -20)))), target: .frontmost)),
        (#"place/frame/resize?edges=["right"]&delta=[80,0]&pinThreshold=10"#, .execute(command: .place(.frame(by: .resize(edges: [.right], delta: CGVector(dx: 80, dy: 0), pinThreshold: 10))))),
        ("place/grid?columns=3&rows=2&column=1&columnSpan=2", .execute(command: .place(.grid(GridCell(columns: 3, rows: 2, column: 1, columnSpan: 2))))),
        ("display/index?slot=12", .execute(command: .display(.index(slot: 12)))), ("space/next", .execute(command: .space(.next))),
        ("arrange/tile?columns=3", .execute(command: .arrange(.tile(columns: 3)))), ("tile/focus?direction=left", .execute(command: .tile(.focus(direction: .left)))),
        (#"strip/resizeColumn?size={"_tag":"fillRemaining"}"#, .execute(command: .strip(.resizeColumn(size: .fillRemaining)))),
        ("workspace/switchTo?slot=2", .execute(command: .workspace(.switchTo(slot: 2)))), ("workspace/applyNamed?name=Studio", .execute(command: .workspace(.applyNamed(name: "Studio")))),
        ("workspace/applyNamed?name=2024", .execute(command: .workspace(.applyNamed(name: "2024")))), ("system?command=close", .execute(command: .system(command: .close))),
        ("execute/place/zoneSpan?start=0&end=2&target=window:42", .execute(command: .place(.zoneSpan(start: 0, end: 2)), target: .window(id: 42))),
        ("command/stash?edge=left&target=app:com.example.Notes", .execute(command: .stash(edge: .left), target: .application(bundleID: "com.example.Notes"))), ("query", .query()),
        ("query/windows", .query(kind: .windows))
    ]

    @Test(arguments: Self.requests) func aLinkNamesItsCommandTargetAndValues(path: String, expected: WindowControlRequest) throws {
        expectNoDifference(try WindowControlRequest(#require(URL(string: "myapp-wm://\(path)")), scheme: "myapp-wm"), expected)
    }

    @Test func urlRouterRejectsWrongSchemeAndInvalidParameters() {
        let router = { (text: String) throws in try WindowControlRequest(#require(URL(string: text)), scheme: "custom-wm") }

        let wrongScheme = #expect(throws: WindowControlError.self) { try router("other://maximize") }
        let scheme: (expected: String, actual: String?)? =
            switch wrongScheme {
            case .unsupportedScheme(let expected, let actual): (expected, actual)
            default: nil
            }
        expectNoDifference(scheme?.expected, "custom-wm")
        expectNoDifference(scheme?.actual, "other")

        let missingParam = #expect(throws: WindowControlError.self) { try router("custom-wm://place/zone") }
        let missing: String? =
            switch missingParam?[case: \.malformedRequest] {
            case .keyNotFound(let key, _): key.stringValue
            default: nil
            }
        expectNoDifference(missing, "index")

        let badTarget = #expect(throws: WindowControlError.self) { try router("custom-wm://maximize?target=window:abc") }
        expectNoDifference(badTarget?[case: \.unknownTarget], "window:abc")

        let unknownCmd = #expect(throws: WindowControlError.self) { try router("custom-wm://warp-drive") }
        let field: String? =
            switch unknownCmd?[case: \.malformedRequest] {
            case .dataCorrupted(let context): context.codingPath.last?.stringValue
            default: nil
            }
        expectNoDifference(field, "_tag")
    }

    @Test func encodedPlacementPairRoutesThroughTheCommandURL() throws {
        let command = WindowCommand.paired(
            primary: .place(.frame(by: .region(rect: WindowPlacement.gridRegion(columns: 2)))), opposite: .place(.frame(by: .region(rect: WindowPlacement.gridRegion(columns: 2, column: 1)))))
        let payload = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
        let url = try #require(URL(string: "desktop://command")).appending(queryItems: [URLQueryItem(name: "command", value: payload)])
        expectNoDifference(try WindowControlRequest(url, scheme: "desktop"), .execute(command: command))
    }

    @Test(arguments: [
        (#"{"execute":{"command":{"_tag":"tile","action":"balance"}}}"#, WindowControlRequest.execute(command: .tile(.balance))), (#"{"query":{"kind":"windows"}}"#, .query(kind: .windows)),
        (#"{"query":{}}"#, .query())
    ]) func decodesKeyedClientRequestsAndAppliesOmittedDefaults(payload: String, expected: WindowControlRequest) throws {
        let request = try JSONDecoder().decode(WindowControlRequest.self, from: Data(payload.utf8))
        expectNoDifference(request, expected)
    }

    // --- [CONTROLLER]

    private func makeController(
        policy: DesktopPolicy = .standard, layouts: LayoutPersistence? = nil
    ) -> (controller: WindowController, effects: Broadcast<DesktopEffect>, pauses: AsyncStream<Call<Duration, Void>>) {
        let effects = Broadcast<DesktopEffect>()
        let (pauses, pause) = Call<Duration, Void>.held()
        let state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 77, pid: 700)], policy: policy)
        return (WindowController(initialState: state, layoutPersistence: layouts, effects: effects.yield, clock: HeldClock(pause: pause)), effects, pauses)
    }

    @Test func aPlacementReportsWhichWindowItMovedAndWhere() async throws {
        let (controller, effects, _) = makeController()
        let stream = effects.stream()
        let summary = try await controller.execute(.place(.frame(by: .region(rect: WindowPlacement.gridRegion()))))
        effects.finish()
        let (usableBounds, before) = (DesktopFixtures.primaryDisplay.usableBounds, DesktopFixtures.makeWindow(id: 77).frame)
        expectNoDifference([summary.focusedWindowID, summary.resolvedWindowID], [77, 77])
        expectNoDifference(summary.frames, [WindowFrameChange(windowID: 77, previous: before, requested: usableBounds, achieved: usableBounds)])
        let written = await Array(stream).compactMap { effect in effect[case: \.writeFrames] }
        expectNoDifference(written, [[FrameWriteRequest(windowID: 77, pid: 700, targetFrame: usableBounds, placement: WindowPlacement(.region(rect: WindowPlacement.gridRegion()), in: usableBounds))]])
    }

    @Test func aStashedWindowComesOutOnceThePointerHasRestedAtItsEdge() async throws {
        var policy = DesktopPolicy.standard
        policy.stash.hoverRevealDebounce = .milliseconds(620)
        let (controller, _, pauses) = makeController(policy: policy)
        _ = await controller.dispatch(.execute(command: .stash(edge: .left)))
        let snapshots = await controller.snapshots()
        _ = await controller.dispatch(.input(.pointerMoved(location: CGPoint(x: 4, y: 200), timestamp: .milliseconds(100))))
        let scheduled = try #require(await pauses.first { _ in true })
        expectNoDifference(scheduled.input, .milliseconds(620))
        let waiting = await controller.snapshot.stashed
        expectNoDifference(waiting.map(\.isRevealed), [false])
        scheduled.answer()
        let revealed = await snapshots.first { snapshot in snapshot.stashed.contains(where: \.isRevealed) }
        expectNoDifference(revealed?.stashed.map(\.id), [77])
    }

    @Test func aCapturedLayoutIsStoredAndNamedInAMessage() async throws {
        let stored = Broadcast<WorkspaceLayoutSnapshot>()
        let (controller, effects, _) = makeController(layouts: LayoutPersistence(loadAll: { [] }, save: { layout in stored.yield(layout) }, delete: { _ in }))
        let (shown, saved) = (effects.stream(), stored.stream())
        _ = try await controller.execute(.workspace(.capture(named: "Daily")))
        effects.finish()
        stored.finish()
        let (toasts, names) = await (Array(shown).toasts, Array(saved).map(\.name))
        expectNoDifference(toasts, ["Daily"])
        expectNoDifference(names, ["Daily"])
    }

    @Test func aLayoutThatDoesNotExistIsRefusedByName() async {
        let (controller, _, _) = makeController()
        let missing = await #expect(throws: WindowControlError.self) { try await controller.execute(.workspace(.applyNamed(name: "Nonexistent"))) }
        expectNoDifference(missing?[case: \.layoutNotFound], "Nonexistent")
    }

    @Test func theControllerGivesEveryStashedWindowBackAtItsEnd() async throws {
        let (controller, _, _) = makeController()
        _ = await controller.dispatch(.execute(command: .stash(edge: .left)))
        let stashed = await controller.snapshot.stashed
        expectNoDifference(stashed.map(\.id), [77])
        try await controller.shutdown()
        let remaining = await controller.snapshot.stashed
        expectNoDifference(remaining.map(\.id), [])
    }

    enum Ending: CaseIterable { case expiry, shutdown }

    @Test(arguments: Ending.allCases) func applyingALayoutLastsUntilItsLastWindowIsPlacedOrGivenUp(ending: Ending) async throws {
        let apps = ["com.example.Editor", "com.example.Missing"].map { bundleID in
            WorkspaceAppSnapshot(bundleID: bundleID, displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1))
        }
        let layout = WorkspaceLayoutSnapshot(id: WorkspaceLayoutSnapshot.ID(UUID()), name: "Studio", displays: DesktopFixtures.displays, apps: apps)
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 77)])
        state.workspaceLayouts = [layout.id: layout]
        let (pauses, pause) = Call<Duration, Void>.held()
        let controller = WindowController(initialState: state, effects: { _ in }, clock: HeldClock(pause: pause))
        let (reports, report) = AsyncStream<WorkspacePlacementProgress>.makeStream()
        let applying = Task { () async throws(any Error) in
            defer { report.finish() }
            try await controller.applyWorkspaceLayout(layout.id) { progress in report.yield(progress) }
        }
        var progress = reports.makeAsyncIterator()
        let waiting = await progress.next(isolation: #isolation)
        expectNoDifference([waiting?.placed, waiting?.failed, waiting?.pending], [1, 0, 1])
        switch ending {
        case .expiry: try #require(await pauses.first { _ in true }).answer()
        case .shutdown: try await controller.shutdown()
        }
        let ended = await progress.next(isolation: #isolation)
        expectNoDifference([ended?.placed, ended?.failed, ended?.pending], [1, 1, 0])
        try await applying.value
    }

    @Test func windowControllerExecutesAndSnapshotsDesktop() async throws {
        let controller = WindowController(initialState: DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 88)]), effects: { _ in })

        let summary = try await controller.execute(.place(.frame(by: .region(rect: WindowPlacement.gridRegion(columns: 2)))))
        expectNoDifference(summary.focusedWindowID, 88)

        let snapshot = await controller.snapshot
        expectNoDifference(snapshot.windows.map(\.id), [88])
        expectNoDifference(snapshot.mode, .idle)
    }

    @Test(.socketFolder) func controlServerPreservesExecuteAndQuerySocketMethods() async throws {
        let socketPath = try TemporaryFolder.current.path.appending("allowed.sock")
        let controller = WindowController(effects: { _ in })
        var settings = WindowSettings.Socket()
        settings.requestTimeout = .zero
        try await withService { [settings] ready in
            try await controller.serve(at: socketPath, settings, onReady: { ready(()) }, onDrop: { Issue.record($0) })
        } _: {
            try await LinePeer.connected(to: .unix(path: socketPath.string)) { peer in
                let decoder = JSONDecoder()
                try await peer.send(#"{"jsonrpc":"2.0","id":1,"method":"execute","params":{"command":{"_tag":"tile","action":"balance"}}}"#)
                let executed = try decoder.decode(SocketReply<WindowControlReply>.self, from: Data(#require(await peer.next()).utf8))
                expectNoDifference(executed.id, 1)
                expectNoDifference(
                    executed.result,
                    .executed(summary: CommandExecutionSummary(command: .tile(.balance), target: .focused, modifiers: [], resolvedWindowID: nil, frames: [], spaceSwitch: nil, focusedWindowID: nil)))
                try await peer.send(#"{"jsonrpc":"2.0","id":2,"method":"query"}"#, #"{"jsonrpc":"2.0","id":3,"method":"query","params":{"kind":"windows"}}"#)
                let replies = [try #require(await peer.next()), try #require(await peer.next())]
                let ordered = try replies.map { line in try decoder.decode(SocketReply<WindowControlReply>.self, from: Data(line.utf8)) }.sorted { left, right in left.id < right.id }
                let snapshot = await controller.snapshot
                expectNoDifference(ordered.map(\.id), [2, 3])
                expectNoDifference(ordered.map(\.result), [.desktop(snapshot: snapshot), .windows(items: snapshot.windows, projected: snapshot.projectedWindowIDs)])
            }
        }
    }

    // --- [COMMANDS]

    @Test func windowCommandEntityQueryFiltersCatalogDeterministically() throws {
        let query = WindowCommandEntityQuery()
        let all = query.allEntities()
        let router = { (id: String) throws in try WindowControlRequest(#require(URL(string: "custom-wm://\(id)")), scheme: "custom-wm") }
        let presets = PlacementPreset.catalog
        expectNoDifference(presets.map { entry in all.first { entity in entity.id == entry.id }?.command }, presets.map(\.preset.command))
        expectNoDifference(Set(all.map(\.id)).count, all.count)

        let matched = query.entities(matching: "Half")
        expectNoDifference(Set(matched.map(\.id)), ["left-half", "right-half", "top-half", "bottom-half", "center-half", "vertical-center-half"])

        let byID = query.entities(for: ["maximize", "undo", "right-sidebar", "fill"])
        expectNoDifference(byID.map(\.id), ["maximize", "right-sidebar", "fill", "undo"])
        expectNoDifference(try all.map { entity in try router(entity.id) }, all.map { entity in WindowControlRequest.execute(command: entity.command) })
    }

    private static let namedPresetCases: [(String, CGRect)] = [
        ("center-two-thirds", CGRect(x: 120, y: 0, width: 480, height: 600)), ("top-right-third", CGRect(x: 240, y: 0, width: 480, height: 300)),
        ("bottom-center-left-eighth", CGRect(x: 180, y: 300, width: 180, height: 300)), ("middle-center-right-twelfth", CGRect(x: 360, y: 200, width: 180, height: 200)),
        ("lower-middle-left-sixteenth", CGRect(x: 0, y: 300, width: 180, height: 150))
    ]

    @Test(arguments: Self.namedPresetCases) func namedPresetResolvesToItsDeclaredGridCell(id: String, expected: CGRect) throws {
        let entry = try #require(PlacementPreset.catalog.first { $0.id == id })
        let placement = try #require(WindowPlacement(entry.preset.action, in: CGRect(x: 0, y: 0, width: 720, height: 600)))
        expectNoDifference(placement.frame, expected)
    }

    @Test func oppositeCommandsReflectRegionsAndReverseDirectionalCommands() {
        let topLeft = WindowCommand.place(.frame(by: .region(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.25))))
        expectNoDifference(topLeft.opposite, .place(.frame(by: .region(rect: CGRect(x: 0.5, y: 0.75, width: 0.5, height: 0.25)))))
        expectNoDifference(PlacementPreset.leftThird.command.opposite, PlacementPreset.rightThird.command)
        expectNoDifference(PlacementPreset.rightThird.command.opposite, PlacementPreset.leftThird.command)
        expectNoDifference(WindowCommand.tile(.focus(direction: .up)).opposite, .tile(.focus(direction: .down)))
        expectNoDifference(WindowCommand.strip(.moveColumn(offset: 3)).opposite, .strip(.moveColumn(offset: -3)))
        expectNoDifference(WindowCommand.place(.frame(by: .scale(axes: [.horizontal], factor: 2, minimum: nil))).opposite, .place(.frame(by: .scale(axes: [.horizontal], factor: 0.5, minimum: nil))))
        expectNoDifference(WindowCommand.system(command: .close).opposite, nil)
    }

    @Test func targetRequirementUsesSelectedPairBranchAndWindowScopedCycleProgress() {
        let paired = WindowCommand.paired(primary: .space(.next), opposite: .place(.undo))
        #expect(!paired.requiresTargetWindow())
        #expect(paired.requiresTargetWindow(shiftHeld: true))
        let command = WindowCommand.cycle(id: "global-effects", steps: [.strip(.centerColumn), .space(.next)], reverseOnShift: true)
        #expect(command.requiresTargetWindow())
        #expect(WindowCommand.paired(primary: command, opposite: .strip(.centerColumn)).requiresTargetWindow())
        #expect(!WindowCommand.paired(primary: command, opposite: .strip(.centerColumn)).requiresTargetWindow(shiftHeld: true))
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

    @Test func titleRuleRequiresTheFullTitleAndRespectsApplicationExclusions() throws {
        let ruleJSON = """
            {"id":"CAFECAFE-0000-4000-8000-000000000001","titlePattern":"^Document$","outcome":{"zoneIndex":7,"isOneShot":false}}
            """
        let rule = try JSONDecoder().decode(WindowRule.self, from: Data(ruleJSON.utf8))
        let matcher = RuleMatcher(rules: [rule], excludedApps: ["com.example.ignored"])
        expectNoDifference(matcher.matching(RuleTarget(appBundleID: "com.example.editor", title: "Document")).first?.outcome.zoneIndex, 7)
        #expect(matcher.matching(RuleTarget(appBundleID: "com.example.editor", title: "Document 2")).isEmpty)
        #expect(matcher.matching(RuleTarget(appBundleID: "com.example.ignored", title: "Document")).isEmpty)
    }
}
