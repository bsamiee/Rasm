internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import Network
internal import OrderedCollections
internal import Pointer
internal import Processes
internal import Synchronization
internal import System
internal import Tagged
internal import TestSupport
internal import Testing
internal import Trackpad

@testable internal import WindowControl
@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct WindowExecutionTests {
    enum Route: CaseIterable { case link, message, intent, shortcut, gesture, radial }
    enum Ending: CaseIterable { case expiry, closure }

    private static let window = DesktopFixtures.makeWindow(id: 77, pid: 700)
    private static let usable = DesktopFixtures.primaryDisplay.usableBounds
    private static let spaces: [SpaceRecord.ID] = [10, 30]
    private static let instance = "57494E44-0000-4000-8000-00000000004D"

    private func controller(
        _ state: DesktopState = DesktopFixtures.makeState(windows: [window]), layouts: LayoutPersistence? = nil, answering operations: WindowController.Operations = .obliging,
        clock: HeldClock = .stopped
    ) -> (controller: WindowController, requested: Recorded<DesktopEffect>) {
        let requested = Recorded<DesktopEffect>()
        return (WindowController(initialState: state, layoutPersistence: layouts, effects: { effect in requested.append(effect) }, operations: operations, clock: clock), requested)
    }

    private func refusal(of command: WindowCommand, target: WindowTarget = .focused, modifiers: Set<Modifier> = [], by controller: WindowController) async -> WindowControlError? {
        await WindowControlError.failure { () async throws(WindowControlError) in _ = try await controller.execute(command, target: target, modifiers: modifiers) }
    }

    // --- [PLACEMENT]

    @Test(
        arguments: [
            (.applied(Self.usable), Self.usable, nil), (.applied(CGRect(x: 0, y: 40, width: 1_200, height: 1_040)), CGRect(x: 0, y: 40, width: 1_200, height: 1_040), nil),
            (.failure(.refused), Self.window.frame, .windowServer(.refused))
        ] as [(FrameWriteOutcome, CGRect, WindowControlError?)]) func aPlacementReportsWhereItsWindowLandedAndOnlyThatIsUndone(
            outcome: FrameWriteOutcome, landed: CGRect, refusal: WindowControlError?
        ) async throws
    {
        var operations = WindowController.Operations.obliging
        operations.write = { [oblige = operations.write] requests, desktop, motion, policy in
            await requests.map(\.targetFrame) == [Self.usable] ? (FrameWriteReport(outcomes: [77: outcome]), []) : oblige(requests, desktop, motion, policy)
        }
        let (controller, requested) = controller(answering: operations)
        let placed = await Result { () async throws(WindowControlError) in try await controller.execute(.place(.frame(by: .region(rect: WindowPlacement.gridRegion())))) }
        expectNoDifference(placed[case: \.failure], refusal)
        expectNoDifference(placed[case: \.success]?.frames, refusal == nil ? [WindowFrameChange(windowID: 77, previous: Self.window.frame, requested: Self.usable, achieved: landed)] : nil)
        let shown = await controller.snapshot.windows.map(\.frame)
        expectNoDifference(shown, [landed])
        _ = try await controller.execute(.place(.undo))
        let writes = requested.elements.compactMap { effect in effect[case: \.writeFrames]?.map(\.targetFrame) }
        expectNoDifference(writes, [[Self.usable]] + (refusal == nil ? [[Self.window.frame]] : []))
    }

    @Test(arguments: Route.allCases) func theLeftHalfIsOneFrameHoweverItIsAskedFor(route: Route) async throws {
        let binding = BindingLink(trigger: SystemShortcut(keyCode: 123, modifiers: [.control]), command: WindowCommand.place(.half(.left)))
        var state = DesktopFixtures.makeState(windows: [Self.window])
        state.bindings = BindingStore(bindings: [binding])
        let (controller, requested) = controller(state)
        switch route {
        case .link: _ = try await controller.handle(WindowControlRequest(#require(URL(string: "desktop://left-half")), scheme: "desktop"))
        case .message:
            let message = Data(#"{"execute":{"command":{"_tag":"place","action":"grid","columns":2,"rows":1}}}"#.utf8)
            _ = try await controller.handle(JSONDecoder().decode(WindowControlRequest.self, from: message))
        case .intent: _ = try await controller.execute(#require(WindowCommandEntityQuery().entities(for: ["left-half"]).first).command)
        case .shortcut: await controller.dispatch(.input(try #require(InputEvent.hotKey(binding, phase: .pressed).targeted(at: Self.window))))
        case .gesture:
            await controller.dispatch(DesktopFixtures.swipe(.began, .execute(binding.command), over: Self.window))
            await controller.dispatch(DesktopFixtures.swipe(.ended(.lifted), .execute(binding.command), over: Self.window))
        case .radial:
            let invocation = DesktopFixtures.primaryUUID
            let end = CGPoint(x: 540, y: 500)
            await controller.dispatch(.input(.radial(RadialInput(invocation: invocation, action: .open(target: Self.window), location: CGPoint(x: 600, y: 500)))))
            await controller.dispatch(.input(.pointerMoved(location: end, timestamp: .zero)))
            await controller.dispatch(.input(.radial(RadialInput(invocation: invocation, action: .release, location: end))))
        }
        let writes = requested.elements.flatMap(\.writes)
        expectNoDifference(writes.map(\.windowID), [77])
        expectNoDifference(writes.map(\.targetFrame), [CGRect(x: 0, y: 40, width: 960, height: 1_040)])
    }

    @Test func aPreviewIsPlacedOnceAndIsStaleAfterItsWindowMoved() async throws {
        let (controller, _) = controller()
        let preview = try #require(try await controller.preview(.half(.right), for: Self.window, on: 2))
        let half = CGRect(x: 2_640, y: 40, width: 720, height: 860)
        expectNoDifference(preview.frame, half)
        let placed = try await controller.commit(preview)
        expectNoDifference(placed.frames.map(\.achieved), [half])
        let space = await controller.snapshot.windows.first?.spaceID
        expectNoDifference(space, 20)
        let repeated = await WindowControlError.failure { () async throws(WindowControlError) in _ = try await controller.commit(preview) }
        expectNoDifference(repeated, .stalePreview)
    }

    // --- [TARGETS]

    @Test(
        arguments: [(8, 100, true, nil), (nil, 100, true, .windowNotFound), (9, 100, true, .windowNotFound), (8, 101, true, .windowNotFound), (8, 100, false, .windowNotFound)]
            as [(Int32?, UInt64, Bool, WindowControlError?)]) func aCommandAtAPointGoesToTheWindowHitThere(connection: Int32?, started: UInt64, sameOpening: Bool, refused: WindowControlError?) async
    {
        let under = DesktopFixtures.makeWindow(id: 78)
        var hit = DesktopFixtures.makeWindow(id: 78, ownerConnection: connection)
        hit.process = ProcessInstance(pid: 100, started: started)
        hit.instance = sameOpening ? under.instance : DesktopFixtures.secondaryUUID
        var operations = WindowController.Operations.obliging
        operations.hit = { [hit] _, _ in .content(hit) }
        let (controller, requested) = controller(DesktopFixtures.makeState(windows: [Self.window, under]), answering: operations)
        let refusal = await refusal(of: .place(.half(.left)), target: .underCursor(point: CGPoint(x: 200, y: 200)), by: controller)
        expectNoDifference(refusal, refused)
        expectNoDifference(requested.elements.flatMap(\.writes).map(\.windowID), refused == nil ? [78] : [])
    }

    @Test(
        arguments: [
            (.paired(primary: .tile(.balance), opposite: .place(.undo)), [], nil), (.paired(primary: .tile(.balance), opposite: .place(.undo)), [.shift], .windowNotFound),
            (.cycle(id: "focus", steps: [.tile(.balance), .place(.undo)]), [], .windowNotFound), (.workspace(.applyNamed(name: "Nonexistent")), [], .layoutNotFound("Nonexistent"))
        ] as [(WindowCommand, Set<Modifier>, WindowControlError?)]) func aCommandWithNothingToActOnIsRefused(command: WindowCommand, modifiers: Set<Modifier>, refused: WindowControlError?) async
    {
        let (controller, _) = controller(DesktopState())
        let refusal = await refusal(of: command, modifiers: modifiers, by: controller)
        expectNoDifference(refusal, refused)
    }

    @Test func aRefusedFocusLeavesTheFocusWhereItWas() async {
        var operations = WindowController.Operations.obliging
        operations.perform = { _, _, _ throws(WindowControlError) in throw .windowServer(.refused) }
        let (controller, _) = controller(DesktopFixtures.makeState(windows: [Self.window, DesktopFixtures.makeWindow(id: 78)]), answering: operations)
        let refusal = await refusal(of: .focus(), target: .window(id: 78), by: controller)
        expectNoDifference(refusal, .windowServer(.refused))
        let focused = await controller.snapshot.focusedWindowID
        expectNoDifference(focused, 77)
    }

    // --- [SPACES]

    @Test(
        arguments: [([10], [30], [[10, 30]], nil), ([10], [10], [[10, 30]], .windowServer(.unansweredMayHaveRun)), ([10, 30], [30], [], .windowServer(.refused))]
            as [([SpaceRecord.ID], [SpaceRecord.ID], [[SpaceRecord.ID]], WindowControlError?)]) func aWindowReachesTheNextSpaceOnceItsMembershipSaysSo(
            standing: [SpaceRecord.ID], arrived: [SpaceRecord.ID], moves: [[SpaceRecord.ID]], refused: WindowControlError?
        ) async
    {
        let moved = Recorded<[SpaceRecord.ID]>()
        var operations = WindowController.Operations.obliging
        operations.topology = {
            let desktops = Self.spaces.map { id in SpaceRecord(id: id, type: .init(source: .iterator, code: 0)) }
            return (.separate, [ManagedDisplayRecord(displayUUID: DesktopFixtures.primaryUUID, spaces: IdentifiedArray(uniqueElements: desktops), currentSpaceID: 10)])
        }
        operations.read = { window, _ in window.record(spaces: moved.elements.isEmpty ? standing : arrived) }
        operations.move = { record, source, destination, _ in
            moved.append([source, destination])
            return [record.id: arrived]
        }
        var state = DesktopFixtures.makeState(windows: [Self.window])
        state.managedSurfaces = OrderedSet(Self.spaces.map { id in ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: id) })
        let (controller, _) = controller(state, answering: operations)
        let result = await Result { () async throws(WindowControlError) in try await controller.execute(.moveToSpace(.next)) }
        expectNoDifference(result[case: \.failure], refused)
        expectNoDifference(result[case: \.success]?.movedToSpace, refused == nil ? 30 : nil)
        expectNoDifference(moved.elements, moves)
    }

    // --- [STASH]

    @Test func aStashedWindowComesOutOnceThePointerHasRestedAtItsEdge() async throws {
        var policy = DesktopPolicy.standard
        policy.stash.hoverRevealDebounce = .milliseconds(620)
        let (pauses, pause) = Call<Duration, Void>.held()
        let (controller, _) = controller(DesktopFixtures.makeState(windows: [Self.window], policy: policy), clock: HeldClock(pause: pause))
        _ = try await controller.execute(.stash(edge: .left))
        let snapshots = await controller.snapshots()
        await controller.dispatch(.input(.pointerMoved(location: CGPoint(x: 4, y: 200), timestamp: .milliseconds(100))))
        let scheduled = try #require(await pauses.first { _ in true })
        expectNoDifference(scheduled.input, .milliseconds(620))
        let waiting = await controller.snapshot.stashed
        expectNoDifference(waiting.map(\.isRevealed), [false])
        scheduled.answer()
        let revealed = await snapshots.first { snapshot in snapshot.stashed.contains(where: \.isRevealed) }
        expectNoDifference(revealed?.stashed.map(\.id), [77])
    }

    @Test(arguments: [(.left, CGPoint(x: -776, y: 100)), (.right, CGPoint(x: 3_336, y: 100)), (.up, CGPoint(x: 100, y: -536)), (.down, CGPoint(x: 100, y: 1_056))] as [(Direction, CGPoint)])
    func theControllerGivesEveryStashedWindowBackAtItsEnd(edge: Direction, parked: CGPoint) async throws {
        let (controller, requested) = controller()
        _ = try await controller.execute(.stash(edge: edge))
        let stashed = await controller.snapshot.stashed
        expectNoDifference(stashed.map(\.id), [77])
        try await controller.close()
        let writes = requested.elements.flatMap(\.writes)
        expectNoDifference(writes.map(\.windowID), [77, 77])
        expectNoDifference(writes.map(\.targetFrame), [CGRect(origin: parked, size: Self.window.frame.size), Self.window.frame])
        let closed = await refusal(of: .place(.half(.left)), by: controller)
        expectNoDifference(closed, .windowServer(.notOpen))
    }

    // --- [LAYOUTS]

    @Test func aCapturedLayoutIsStoredAndNamedInAMessage() async throws {
        let stored = Recorded<WorkspaceLayoutSnapshot>()
        let (controller, requested) = controller(layouts: LayoutPersistence(loadAll: { [] }, save: stored.append, delete: { _ in }))
        _ = try await controller.execute(.workspace(.capture(named: "Daily")))
        expectNoDifference(requested.elements.toasts, ["Daily"])
        expectNoDifference(stored.elements.map(\.name), ["Daily"])
    }

    @Test(arguments: Ending.allCases) func applyingALayoutLastsUntilItsLastWindowIsPlacedOrGivenUp(ending: Ending) async throws {
        let apps = ["com.example.Editor", "com.example.Missing"].map { bundleID in
            WorkspaceAppSnapshot(bundleID: bundleID, displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1))
        }
        let layout = WorkspaceLayoutSnapshot(id: WorkspaceLayoutSnapshot.ID(UUID()), name: "Studio", displays: DesktopFixtures.displays, apps: apps)
        var state = DesktopFixtures.makeState(windows: [Self.window])
        state.workspaceLayouts = [layout.id: layout]
        let (pauses, pause) = Call<Duration, Void>.held()
        let (controller, _) = controller(state, clock: HeldClock(pause: pause))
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

    // --- [READINESS]

    @Test(arguments: [(nil, ["opening", "command"]), (.windowServer(.unanswered), ["opening"])] as [(WindowControlError?, [String])]) func aCommandQueuedBehindTheOpeningRunsOnceItHasRead(
        failure: WindowControlError?, order: [String]
    ) async throws {
        let (lock, opening, steps) = (AsyncLock(), Deferred<Void, WindowControlError>(), Recorded<String>())
        let ready = Mutex<Deferred<Void, WindowControlError>?>(nil)
        let command = try await lock.withLock {
            defer { ready.withLock { ready in ready = opening } }
            return Task.immediate {
                await Result { () async throws(WindowControlError) in
                    try await WindowController.withReadyDesktop(lock: lock, ready: { ready.withLock(\.self) }, stopped: { false }) { isOneShot in
                        steps.append("command")
                        return isOneShot
                    }
                }
            }
        }
        try await lock.withLock { steps.append("opening") }
        opening.resolve(with: failure.map(Result<Void, WindowControlError>.failure) ?? .success(()))
        let isOneShot = await command.value
        expectNoDifference(isOneShot, failure.map(Result.failure) ?? .success(false))
        expectNoDifference(steps.elements, order)
    }

    // --- [SOCKET]

    @Test(
        .socketFolder,
        arguments: [
            ([], .minimized, [.integer(77), .string("minimize")], [.string(Self.instance), .bool(true)]), (.minimized, .minimized, [], [.string(Self.instance), .bool(false)]),
            ([], nil, [.integer(77), .string("minimize")], [])
        ] as [(WindowTags, WindowTags?, [JSONValue], [JSONValue])]) func theSocketSaysWhatItSubmittedAndWhatThatChanged(
            standing: WindowTags, after: WindowTags?, submitted: [JSONValue], changed: [JSONValue]
        ) async throws
    {
        let submissions = Recorded<SystemWindowCommand>()
        var operations = WindowController.Operations.obliging
        operations.submit = { command, _ in submissions.append(command) }
        operations.read = { window, _ in
            let tags = submissions.elements.isEmpty ? standing : after
            var record = window.record(tags: tags ?? [])
            record.hasPrivateMetadata = tags != nil
            return record
        }
        let (controller, _) = controller(answering: operations)
        let path = try TemporaryFolder.current.path.appending("control.sock")
        try await withService { ready in
            try await controller.serve(at: path, onReady: { ready(()) }, onDrop: { error in Issue.record(error) })
        } _: { _ in
            try await LinePeer.connected(to: .unix(path: path.string)) { peer in
                try await peer.send(#"{"jsonrpc":"2.0","id":7,"method":"execute","params":{"command":{"_tag":"system","command":"minimize"},"target":{"_tag":"instance","id":"\#(Self.instance)"}}}"#)
                let line = try await peer.next()
                let reply = try JSONDecoder().decode(JSONValue.self, from: Data(#require(line).utf8))
                let summary = reply["result"]?["summary"]
                expectNoDifference([reply["id"], reply["result"]?["_tag"]], [.integer(7), .string("executed")])
                expectNoDifference([summary?["submitted"], summary?["minimizationChanged"]], [.array(submitted), .array(changed)])
            }
        }
    }
}
