internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Network
internal import System
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DecodingError {
    fileprivate var field: String? {
        switch self {
        case .keyNotFound(let key, _): key.stringValue
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context): context.codingPath.last?.stringValue
        @unknown default: nil
        }
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private struct SocketReply: Decodable { let result: WindowControlReply }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct WindowCommandTests {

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

    @Test(
        arguments: [
            ("other://maximize", .unsupportedScheme(expected: "myapp-wm", actual: "other")), ("myapp-wm://", .invalidURL("myapp-wm://")),
            ("myapp-wm://maximize?target=window:abc", .unknownTarget("window:abc")), ("myapp-wm://maximize?target=cursor:1,nan", .unknownTarget("cursor:1,nan"))
        ] as [(String, WindowControlError)]) func aLinkIsRefusedWithThePartThatLeadsNowhere(link: String, refusal: WindowControlError)
    { #expect(throws: refusal) { try WindowControlRequest(#require(URL(string: link)), scheme: "myapp-wm") } }

    @Test(arguments: [("place/zone", "index"), ("tile/focus?direction=inward", "direction"), ("place/grid?columns=many&rows=1", "columns"), ("warp-drive", "_tag")])
    func aRefusedLinkNamesTheFieldAtFault(path: String, field: String) {
        let refusal = #expect(throws: WindowControlError.self) { try WindowControlRequest(#require(URL(string: "myapp-wm://\(path)")), scheme: "myapp-wm") }
        expectNoDifference(refusal?[case: \.malformedRequest]?.field, field)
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
        try await controller.close()
        let remaining = await controller.snapshot.stashed
        expectNoDifference(remaining.map(\.id), [])
    }

    enum Ending: CaseIterable { case expiry, closure }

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
        case .closure: try await controller.close()
        }
        let ended = await progress.next(isolation: #isolation)
        expectNoDifference([ended?.placed, ended?.failed, ended?.pending], [1, 1, 0])
        try await applying.value
    }

    @Test(
        arguments: [
            (.paired(primary: .tile(.balance), opposite: .place(.undo)), [], nil), (.paired(primary: .tile(.balance), opposite: .place(.undo)), [.shift], .windowNotFound),
            (.cycle(id: "focus", steps: [.tile(.balance), .place(.undo)]), [], .windowNotFound)
        ] as [(WindowCommand, Set<Modifier>, WindowControlError?)]) func aCommandForAWindowIsRefusedWhereThereIsNone(
            command: WindowCommand, modifiers: Set<Modifier>, refusal: WindowControlError?
        ) async
    {
        let controller = WindowController(effects: { _ in })
        let refused = await WindowControlError.failure { () async throws(WindowControlError) in _ = try await controller.execute(command, modifiers: modifiers) }
        expectNoDifference(refused, refusal)
    }

    @Test(
        .socketFolder,
        arguments: [
            (#"{"jsonrpc":"2.0","id":7,"method":"execute","params":{"command":{"_tag":"tile","action":"balance"}}}"#, .execute(command: .tile(.balance))),
            (#"{"jsonrpc":"2.0","id":7,"method":"query"}"#, .query()), (#"{"jsonrpc":"2.0","id":7,"method":"query","params":{"kind":"windows"}}"#, .query(kind: .windows))
        ] as [(String, WindowControlRequest)]) func theSocketAnswersAsTheControllerDoes(line: String, request: WindowControlRequest) async throws
    {
        let path = try TemporaryFolder.current.path.appending("control.sock")
        let (controller, _, _) = makeController()
        try await withService { ready in
            try await controller.serve(at: path, onReady: { ready(()) }, onDrop: { error in Issue.record(error) })
        } _: {
            let expected = try await controller.handle(request)
            try await LinePeer.connected(to: .unix(path: path.string)) { peer in
                try await peer.send(line)
                let reply = try JSONDecoder().decode(SocketReply.self, from: Data(#require(await peer.next()).utf8))
                expectNoDifference(reply.result, expected)
            }
        }
    }

    // --- [COMMANDS]

    @Test func aLinkReachesEveryCommandOfTheCatalogByItsName() throws {
        let offered = WindowCommandEntityQuery().allEntities()
        let reached = try offered.map { entity in try WindowControlRequest(#require(URL(string: "myapp-wm://\(entity.id)")), scheme: "myapp-wm") }
        expectNoDifference(reached, offered.map { entity in WindowControlRequest.execute(command: entity.command) })
    }

    @Test(arguments: [("fill empty", ["fill"]), ("MACOS CENTER", ["macos-center"]), ("warp", [])] as [(String, [String])]) func aSearchFindsCommandsByWordsOfTheirTitle(text: String, found: [String]) {
        expectNoDifference(WindowCommandEntityQuery().entities(matching: text).map(\.id), found)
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

    @Test(
        arguments: [
            (PlacementPreset.grid(cell: GridCell(columns: 3, rows: 1)).command, PlacementPreset.grid(cell: GridCell(columns: 3, rows: 1, column: 2)).command),
            (PlacementPreset.grid(cell: GridCell(columns: 2, rows: 2)).command, PlacementPreset.grid(cell: GridCell(columns: 2, rows: 2, column: 1, row: 1)).command),
            (PlacementPreset.scale(axis: .horizontal, factor: 2).command, PlacementPreset.scale(axis: .horizontal, factor: 0.5).command),
            (.place(.grid(GridCell(columns: 3, rows: 2, columnSpan: 2))), .place(.grid(GridCell(columns: 3, rows: 2, column: 1, row: 1, columnSpan: 2)))),
            (.tile(.focus(direction: .up)), .tile(.focus(direction: .down))), (.strip(.moveColumn(offset: 3)), .strip(.moveColumn(offset: -3))), (.space(.next), .space(.previous)),
            (.stash(edge: .left), .unstash(edge: .left))
        ] as [(WindowCommand, WindowCommand)]) func theOppositeOfAnOppositeIsTheCommandItself(command: WindowCommand, opposite: WindowCommand)
    { expectNoDifference([command.opposite, opposite.opposite], [opposite, command]) }

    // --- [RULES]

    @Test(
        arguments: [
            (RuleTarget(appBundleID: "app", title: "Report 82", role: "AXWindow"), [1, 3]), (RuleTarget(appBundleID: "app", title: "Draft", role: "AXWindow"), [3]),
            (RuleTarget(appBundleID: "app", title: "Report 82"), [3]), (RuleTarget(appBundleID: "excluded", title: "Report 82", role: "AXWindow"), [])
        ] as [(RuleTarget, [Int])]) func aWindowTakesEachRuleAllOfWhosePatternsItMeets(target: RuleTarget, zones: [Int])
    {
        let report = WindowRule(outcome: WindowRuleOutcome(zoneIndex: 1), titlePattern: RulePattern(rawValue: #"^Report \d+$"#), rolePattern: RulePattern(rawValue: "^AXWindow$"))
        let matcher = RuleMatcher(rules: [report, WindowRule(outcome: WindowRuleOutcome(zoneIndex: 3))], excludedApps: ["excluded"])
        expectNoDifference(matcher.matching(target).compactMap(\.outcome.zoneIndex), zones)
    }

    @Test(arguments: [("^Document$", nil), ("[", "titlePattern")] as [(String, String?)]) func aRuleWithABrokenPatternIsRefusedAndNeverTakesEveryWindow(pattern: String, fault: String?) {
        let stored = #"{"id":"CAFECAFE-0000-4000-8000-000000000001","titlePattern":"\#(pattern)","outcome":{"isOneShot":false}}"#
        let decoded = Result { try JSONDecoder().decode(WindowRule.self, from: Data(stored.utf8)) }
        expectNoDifference((decoded[case: \.failure] as? DecodingError)?.field, fault)
    }
}
