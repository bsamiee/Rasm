internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Network
internal import Synchronization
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

    @Test func urlRouterParsesInjectedSchemeCommandsTargetsAndQueries() throws {
        let router = { (text: String) throws in try WindowControlRequest(#require(URL(string: text)), scheme: "myapp-wm") }

        let leftHalf = try router("myapp-wm://left-half")
        expectNoDifference(leftHalf, .execute(command: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2))), target: .focused))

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
            switch wrongScheme {
            case .unsupportedScheme(let expected, let actual): (expected, actual)
            default: nil
            }
        expectNoDifference(scheme?.expected, "custom-wm")
        expectNoDifference(scheme?.actual, "other")

        let missingParam = #expect(throws: WindowControlError.self) { try router("custom-wm://zone") }
        expectNoDifference(missingParam?[case: \.missingQueryParameter], .index)

        let badTarget = #expect(throws: WindowControlError.self) { try router("custom-wm://maximize?target=window:abc") }
        expectNoDifference(badTarget?[case: \.unknownTarget], "window:abc")

        let unknownCmd = #expect(throws: WindowControlError.self) { try router("custom-wm://warp-drive") }
        expectNoDifference(unknownCmd?[case: \.unknownCommand], "warp-drive")
    }

    @Test(arguments: [
        ("tile-all?columns=3", WindowCommand.tileAll(columns: 3)), ("display?selector=12", .display(selector: .index(slot: 12))), ("space?selector=17", .space(selector: .index(slot: 17)))
    ]) func layoutCommandsKeepExplicitCountsAndSelectors(path: String, expected: WindowCommand) throws {
        let url = try #require(URL(string: "desktop://\(path)"))
        expectNoDifference(try WindowControlRequest(url, scheme: "desktop"), .execute(command: expected))
    }

    @Test func encodedPlacementPairRoutesThroughTheCommandURL() throws {
        let command = WindowCommand.paired(
            primary: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2))), opposite: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, column: 1))))
        let payload = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
        let url = try #require(URL(string: "desktop://command")).appending(queryItems: [URLQueryItem(name: "command", value: payload)])
        expectNoDifference(try WindowControlRequest(url, scheme: "desktop"), .execute(command: command))
    }

    @Test(arguments: [
        (#"{"execute":{"command":{"_tag":"tileBalance"}}}"#, WindowControlRequest.execute(command: .tileBalance)), (#"{"query":{"kind":"windows"}}"#, .query(kind: .windows)),
        (#"{"query":{}}"#, .query())
    ]) func decodesKeyedClientRequestsAndAppliesOmittedDefaults(payload: String, expected: WindowControlRequest) throws {
        let request = try JSONDecoder().decode(WindowControlRequest.self, from: Data(payload.utf8))
        expectNoDifference(request, expected)
    }

    // --- [CONTROLLER]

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
        let (pauses, pause) = Call<Duration, Void>.held()
        let controller = WindowController(stateDirectory: nil, initialState: initialState, layoutPersistence: persistence, effects: effects, clock: HeldClock(pause: pause))

        let summary = try await controller.execute(.place(action: .region(rect: WindowPlacement.gridRegion())))
        expectNoDifference(summary.focusedWindowID, 77)
        expectNoDifference(summary.resolvedWindowID, 77)
        let written = recordedFrames.withLock { log in log }
        let usableBounds = DesktopFixtures.primaryDisplay.usableBounds
        let placement = WindowPlacement(.region(rect: WindowPlacement.gridRegion()), in: usableBounds)
        let before = try #require(initialState.windows[77])
        expectNoDifference(summary.frames, [WindowFrameChange(windowID: 77, previous: before.frame, requested: usableBounds, achieved: usableBounds)])
        expectNoDifference(written, [FrameWriteRequest(windowID: 77, pid: 700, targetFrame: usableBounds, placement: placement)])

        _ = await controller.dispatch(.execute(command: .stash(edge: .left)))
        let snapshots = await controller.snapshots()
        _ = await controller.dispatch(.input(.pointerMoved(location: CGPoint(x: 4, y: 200), timestamp: .milliseconds(100))))
        let scheduled = try #require(await pauses.first { _ in true })
        expectNoDifference(scheduled.input, policy.stash.hoverRevealDebounce)
        let beforeDelay = await controller.snapshot.stashed.first
        expectNoDifference(beforeDelay?.windowID, 77)
        expectNoDifference(beforeDelay?.isRevealed, false)

        scheduled.answer()
        let afterDelay = await snapshots.first { snapshot in snapshot.stashed.contains { $0.id == 77 && $0.isRevealed } }
        expectNoDifference(afterDelay?.stashed.first?.id, 77)

        _ = await controller.dispatch(.execute(command: .workspace(action: .capture(named: "Daily"))))
        let saved = layouts.withLock { $0 }
        expectNoDifference(saved.map(\.name), ["Daily"])
        #expect(recordedToasts.withLock { log in log.contains("Daily") })

        let missingLayout = await #expect(throws: WindowControlError.self) { try await controller.execute(.workspace(action: .applyNamed(name: "Nonexistent"))) }
        expectNoDifference(missingLayout?[case: \.layoutNotFound], "Nonexistent")

        try await controller.shutdown()
        #expect(await controller.state.stash.isEmpty)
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

        let summary = try await controller.execute(.place(action: .region(rect: WindowPlacement.gridRegion(columns: 2))))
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
                try await peer.send(#"{"jsonrpc":"2.0","id":1,"method":"execute","params":{"command":{"_tag":"tileBalance"}}}"#)
                let executed = try decoder.decode(SocketReply<WindowControlReply>.self, from: Data(#require(await peer.next()).utf8))
                expectNoDifference(executed.id, 1)
                expectNoDifference(
                    executed.result,
                    .executed(summary: CommandExecutionSummary(command: .tileBalance, target: .focused, modifiers: [], resolvedWindowID: nil, frames: [], spaceSwitch: nil, focusedWindowID: nil)))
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
