internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import MacOSSPI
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

    private static let window = WindowSnapshot(77, pid: 700)
    private static let behind = WindowSnapshot(78, pid: 700, mruRank: 2)
    private static let minimized = WindowSnapshot(79, pid: 700, mruRank: 3).with { window in window.isMinimized = true }
    private static let unreadable = WindowSnapshot(80, pid: 700, mruRank: 4)
    private static let fitted = usableScreen.divided(atDistance: 1_200, from: .minXEdge).slice
    private static let spaces: [SpaceRecord.ID] = [10, 30]
    private static let instance = "57494E44-0000-4000-8000-00000000004D"

    private func controller(
        _ state: DesktopState = DesktopState([window]), layouts: LayoutPersistence? = nil, answering operations: WindowController.Operations = .accepting, clock: HeldClock = .stopped
    ) -> (controller: WindowController, requested: Recorded<DesktopEffect>) {
        let requested = Recorded<DesktopEffect>()
        return (WindowController(initialState: state, layoutPersistence: layouts, effects: { effect in requested.append(effect) }, operations: operations, clock: clock), requested)
    }

    private func refusal(of command: WindowCommand, target: WindowTarget = .focused, modifiers: Set<Modifier> = [], by controller: WindowController) async -> WindowControlError? {
        await WindowControlError.failure { () async throws(WindowControlError) in _ = try await controller.execute(command, on: target, modifiers: modifiers) }
    }

    // --- [PLACEMENT]

    @Test(
        arguments: [(.applied(usableScreen), usableScreen, nil), (.applied(Self.fitted), Self.fitted, nil), (.failure(.refused), Self.window.frame, .windowServer(.refused))]
            as [(FrameWriteOutcome, CGRect, WindowControlError?)]) func aPlacementReportsWhereItsWindowLandedAndOnlyThatIsUndone(
            outcome: FrameWriteOutcome, landed: CGRect, refusal: WindowControlError?
        ) async throws
    {
        var operations = WindowController.Operations.accepting
        operations.write = { [accept = operations.write] requests, desktop, motion, policy in
            await requests.map(\.targetFrame) == [usableScreen] ? (FrameWriteReport(outcomes: [77: outcome]), []) : accept(requests, desktop, motion, policy)
        }
        let (controller, requested) = controller(answering: operations)
        let placed = await Result { () async throws(WindowControlError) in try await controller.execute(.place(.frame(by: .region(rect: CGRect(x: 0, y: 0, width: 1, height: 1))))) }
        expectNoDifference(placed[case: \.failure], refusal)
        expectNoDifference(placed[case: \.success]?.frames, refusal == nil ? [WindowFrameChange(windowID: 77, previous: Self.window.frame, requested: usableScreen, achieved: landed)] : nil)
        let shown = await controller.snapshot.windows.map(\.frame)
        expectNoDifference(shown, [landed])
        try await controller.execute(.place(.undo))
        let writes = requested.elements.compactMap { effect in effect[case: \.writeFrames]?.map(\.targetFrame) }
        expectNoDifference(writes, [[usableScreen]] + (refusal == nil ? [[Self.window.frame]] : []))
    }

    @Test(arguments: Route.allCases) func theLeftHalfIsOneFrameHoweverItIsAskedFor(route: Route) async throws {
        let binding = BindingLink(trigger: SystemShortcut(keyCode: 123, modifiers: [.control]), command: WindowCommand.place(.half(.left)))
        var state = DesktopState([Self.window])
        state.bindings = BindingStore(bindings: [binding])
        let (controller, requested) = controller(state)
        switch route {
        case .link: _ = try await controller.handle(WindowControlRequest(#require(URL(string: "desktop://left-half")), scheme: "desktop"))
        case .message:
            let message = Data(#"{"execute":{"command":{"_tag":"place","action":"grid","columns":2,"rows":1}}}"#.utf8)
            _ = try await controller.handle(JSONDecoder().decode(WindowControlRequest.self, from: message))
        case .intent: try await controller.execute(#require(WindowCommandEntityQuery().entities(for: ["left-half"]).first).command)
        case .shortcut: await controller.dispatch(.input(try #require(InputEvent.hotKey(binding, phase: .pressed).targeted(at: Self.window))))
        case .gesture:
            await controller.dispatch(DesktopEvent.swipe(.began, .execute(binding.command), over: Self.window))
            await controller.dispatch(DesktopEvent.swipe(.ended(.lifted), .execute(binding.command), over: Self.window))
        case .radial:
            let invocation = primaryDisplay.uuid
            let end = CGPoint(x: 540, y: 500)
            await controller.dispatch(.input(.radial(RadialInput(invocation: invocation, action: .open(target: Self.window), location: CGPoint(x: 600, y: 500)))))
            await controller.dispatch(.input(.pointerMoved(location: end, timestamp: .zero)))
            await controller.dispatch(.input(.radial(RadialInput(invocation: invocation, action: .release, location: end))))
        }
        let writes = requested.elements.flatMap(\.writes)
        expectNoDifference(writes.map(\.windowID), [77])
        expectNoDifference(writes.map(\.targetFrame), [CGRect(x: 0, y: 40, width: 960, height: 1_040)])
    }

    @Test func theDisplayGridAndItsAsymmetricMarginsReachThePreview() async throws {
        let (controller, _) = controller()
        let cell = GridCell(columns: 2, rows: 2, column: 1)
        let margins = PaddingInsets(top: 10, bottom: 30, left: 12, right: 8)
        let gaps = PaddingInsets(top: 20, bottom: 6, left: 4, right: 12)
        let proposal = WindowCommand.Placement.grid(GridCell(), displays: [primaryDisplay.uuid: cell], margins: margins, gaps: gaps)
        let preview = try await controller.preview(proposal, for: Self.window, on: primaryDisplay.id)
        expectNoDifference(preview?.frame, CGRect(x: 964, y: 50, width: 948, height: 497))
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

    @Test(arguments: SystemWindowAction.Tiling.allCases) func aNativeLayoutTargetsOneWindowWithoutWritingFrames(layout: SystemWindowAction.Tiling) async throws {
        let (controller, _) = controller()
        let value = WindowCommand.system(.tile(layout))
        let summary = try await controller.execute(value)
        expectNoDifference(summary.submitted, [Self.window.id: .tile(layout)])
        expectNoDifference(summary.frames, [])
        expectNoDifference(value.descriptor.nativeAction, .tile(layout))
        #expect(value.descriptor.entity != nil)
    }

    @Test func anExplicitSelectionMovesEachWindowOnceInRequestOrder() async throws {
        let (controller, requested) = controller(DesktopState([Self.window, Self.behind, Self.unreadable]))
        let result = try await controller.execute(.place(.half(.left)), on: .windows(ids: [78, 77]))
        expectNoDifference(result.windows.first?.id, 78)
        expectNoDifference(requested.elements.flatMap(\.writes).map(\.windowID), [78, 77])
    }

    @Test func anArrangementKeepsUnselectedNeighborsInPlace() async throws {
        let (controller, requested) = controller(DesktopState([Self.window, Self.behind, Self.unreadable]))
        try await controller.execute(.arrange(.tile(lineLength: 2)), on: .windows(ids: [78, 77]))
        expectNoDifference(Set(requested.elements.flatMap(\.writes).map(\.windowID)), [77, 78])
    }

    @Test func aMissingMemberPreventsAnySubmissionForAnExplicitSelection() async {
        let (controller, requested) = controller()
        let fault = await refusal(of: .system(.close), target: .windows(ids: [77, 78]), by: controller)
        expectNoDifference(fault, .windowNotFound)
        #expect(requested.elements.isEmpty)
    }

    @Test func aSystemArrangementUsesTheSpecifiedLeadWindowOnce() async throws {
        let (controller, _) = controller(DesktopState([Self.window, Self.behind]))
        let result = try await controller.execute(.system(.tile(.quarters)), on: .window(id: 78))
        expectNoDifference(result.submitted, [78: .tile(.quarters)])
        let fault = await refusal(of: .system(.tile(.quarters)), target: .windows(ids: [77, 78]), by: controller)
        expectNoDifference(fault, .windowServer(.refused))
    }

    @Test func aDockGestureKeepsItsOriginalOrderAndSendsOnlyOncePerWindow() async throws {
        let (controller, requested) = controller(DesktopState([Self.window, Self.behind]))
        let hit = WindowController.Hit.dockItem(application: nil, windows: [Self.behind, Self.window, Self.behind])
        try await controller.execute(.place(.half(.left)), on: .underCursor(point: .zero), hit: .success(hit))
        expectNoDifference(requested.elements.flatMap(\.writes).map(\.windowID), [78])
    }

    @Test(arguments: [nil, .dockItem(application: nil, windows: [])] as [WindowController.Hit?]) func aGestureThatStartedOverNoWindowNeverRetargets(opening: WindowController.Hit?) async throws {
        let reads = Recorded<CGPoint>()
        var operations = WindowController.Operations.accepting
        operations.hit = { point, _ in
            reads.append(point)
            return reads.elements.count == 1 ? opening : .content(Self.window)
        }
        let (controller, requested) = controller(answering: operations)
        let hit = try await controller.hit(at: .zero)
        let refusal = await WindowControlError.failure { () async throws(WindowControlError) in
            _ = try await controller.execute(.place(.half(.left)), on: .underCursor(point: .zero), hit: .success(hit))
        }
        expectNoDifference(refusal, .windowNotFound)
        expectNoDifference(reads.elements, [.zero])
        expectNoDifference(requested.elements.flatMap(\.writes).map(\.windowID), [])
    }

    @Test(
        arguments: [(8, 100, true, nil), (nil, 100, true, .windowNotFound), (9, 100, true, .windowNotFound), (8, 101, true, .windowNotFound), (8, 100, false, .windowNotFound)]
            as [(Int32?, UInt64, Bool, WindowControlError?)]) func aCommandAtAPointGoesToTheWindowHitThere(connection: Int32?, started: UInt64, sameOpening: Bool, refused: WindowControlError?) async
    {
        let under = WindowSnapshot(78)
        var hit = WindowSnapshot(78, ownerConnection: connection)
        hit.process = ProcessInstance(pid: 100, started: started)
        hit.instance = sameOpening ? under.instance : secondaryDisplay.uuid
        var operations = WindowController.Operations.accepting
        operations.hit = { [hit] _, _ in .content(hit) }
        let (controller, requested) = controller(DesktopState([Self.window, under]), answering: operations)
        let refusal = await refusal(of: .place(.half(.left)), target: .underCursor(point: CGPoint(x: 200, y: 200)), by: controller)
        expectNoDifference(refusal, refused)
        expectNoDifference(requested.elements.flatMap(\.writes).map(\.windowID), refused == nil ? [78] : [])
    }

    @Test(
        arguments: [(.dockItem(application: nil, windows: [Self.window, Self.behind]), 77), (.dockItem(application: nil, windows: [Self.behind, Self.window]), 78), (.menuBar, 77)]
            as [(WindowController.Hit, WindowSnapshot.ID)]) func aCommandAtTheDockOrTheMenuBarGoesToTheWindowInFrontOfThatApp(hit: WindowController.Hit, reached: WindowSnapshot.ID) async throws
    {
        var operations = WindowController.Operations.accepting
        operations.hit = { _, _ in hit }
        let (controller, requested) = controller(DesktopState([Self.window, Self.behind]), answering: operations)
        try await controller.execute(.place(.half(.left)), on: .underCursor(point: .zero))
        expectNoDifference(requested.elements.flatMap(\.writes).map(\.windowID), [reached.rawValue])
    }

    @Test(arguments: [(.minimize, [78, 80], [79: false, 78: true]), (.unminimize, [79, 80], [79: true, 78: false])] as [(SystemWindowCommand, [WindowSnapshot.ID], [WindowSnapshot.ID: Bool])])
    func aDockItemMinimizesAndRestoresEveryWindowOfItsApp(command: SystemWindowCommand, submitted: [WindowSnapshot.ID], changed: [WindowSnapshot.ID: Bool]) async throws {
        let windows = [Self.minimized, Self.behind, Self.unreadable]
        let submissions = Recorded<WindowSnapshot.ID>()
        var operations = WindowController.Operations.accepting
        operations.hit = { _, _ in .dockItem(application: nil, windows: windows + windows) }
        operations.submit = { _, record in submissions.append(.init(rawValue: record.id)) }
        operations.read = { window, _ in
            var record = window.record(tags: window.isMinimized == submissions.elements.contains(window.id) ? [] : .minimized)
            record.hasPrivateMetadata = window.id != Self.unreadable.id
            return record
        }
        let (controller, _) = controller(DesktopState([Self.window] + windows), answering: operations)
        let summary = try await controller.execute(.system(command), on: .underCursor(point: .zero))
        expectNoDifference(submissions.elements, submitted)
        expectNoDifference(summary.submitted, Dictionary(uniqueKeysWithValues: submitted.map { id in (id, command) }))
        expectNoDifference(windows.map { window in window.instance.flatMap { instance in summary.minimizationChanged[instance] } }, windows.map { window in changed[window.id] })
    }

    @Test func aWindowThatRefusesToMinimizeLeavesTheOthersOfItsAppMinimized() async {
        let submissions = Recorded<CGWindowID>()
        var operations = WindowController.Operations.accepting
        operations.hit = { _, _ in .dockItem(application: nil, windows: [Self.window, Self.behind]) }
        operations.submit = { _, record throws(WindowServerError) in
            submissions.append(record.id)
            try WindowServerError.require(record.id != 77, .refused)
        }
        let (controller, _) = controller(DesktopState([Self.window, Self.behind]), answering: operations)
        let refusal = await refusal(of: .system(.minimize), target: .underCursor(point: .zero), by: controller)
        expectNoDifference(refusal, .windowServer(.refused))
        expectNoDifference(submissions.elements, [77, 78])
    }

    @Test(arguments: [(Self.window, nil), (nil, .windowNotFound)] as [(WindowSnapshot?, WindowControlError?)]) func aCommandWaitsForItsAppsFirstWindow(
        opened: WindowSnapshot?, refused: WindowControlError?
    ) async throws {
        let (pauses, pause) = Call<Duration, Void>.held()
        let (controller, requested) = controller(DesktopState([]), clock: HeldClock(pause: pause))
        let placing = Task {
            await WindowControlError.failure { () async throws(WindowControlError) in
                _ = try await controller.execute(.place(.half(.left)), on: .application(bundleID: Self.window.bundleID), waiting: .seconds(15))
            }
        }
        let limit = try await pauses.requireFirst()
        expectNoDifference(limit.input, .seconds(15))
        switch opened {
        case let window?: await controller.dispatch(.windowsObserved([window]))
        case nil: limit.answer()
        }
        let refusal = await placing.value
        expectNoDifference(refusal, refused)
        expectNoDifference(requested.elements.flatMap(\.writes).map(\.windowID), opened == nil ? [] : [77])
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
        var operations = WindowController.Operations.accepting
        operations.perform = { _, _, _ throws(WindowControlError) in throw .windowServer(.refused) }
        let (controller, _) = controller(DesktopState([Self.window, WindowSnapshot(78)]), answering: operations)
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
        var operations = WindowController.Operations.accepting
        operations.topology = {
            let desktops = Self.spaces.map { id in SpaceRecord(id: id, type: .init(source: .iterator, code: 0)) }
            return (.separate, [ManagedDisplayRecord(displayUUID: primaryDisplay.uuid, spaces: IdentifiedArray(uniqueElements: desktops), currentSpaceID: 10)])
        }
        operations.read = { window, _ in window.record(spaces: moved.elements.isEmpty ? standing : arrived) }
        operations.move = { record, source, destination, _ in
            moved.append([source, destination])
            return [record.id: arrived]
        }
        var state = DesktopState([Self.window])
        state.managedSurfaces = OrderedSet(Self.spaces.map { id in ZoneSurfaceKey(displayUUID: primaryDisplay.uuid, spaceID: id) })
        let (controller, _) = controller(state, answering: operations)
        let result = await Result { () async throws(WindowControlError) in try await controller.execute(.moveToSpace(.next)) }
        expectNoDifference(result[case: \.failure], refused)
        expectNoDifference(result[case: \.success]?.movedToSpace, refused == nil ? 30 : nil)
        expectNoDifference(moved.elements, moves)
    }

    // --- [EDGE HIDING]

    @Test func restingThePointerAtAnEdgeRevealsTheWindow() async throws {
        var policy = DesktopPolicy.standard
        policy.edgeHiding.hoverRevealDebounce = .milliseconds(620)
        let (pauses, pause) = Call<Duration, Void>.held()
        let (controller, _) = controller(DesktopState([Self.window], policy: policy), clock: HeldClock(pause: pause))
        try await controller.execute(.hideAtEdge(edge: .left))
        let snapshots = await controller.snapshots()
        await controller.dispatch(.input(.pointerMoved(location: CGPoint(x: 4, y: 200), timestamp: .milliseconds(100))))
        let scheduled = try await pauses.requireFirst()
        expectNoDifference(scheduled.input, .milliseconds(620))
        let waiting = await controller.snapshot.edgeHidden
        expectNoDifference(waiting.map(\.isRevealed), [false])
        scheduled.answer()
        let revealed = await snapshots.first { snapshot in snapshot.edgeHidden.contains(where: \.isRevealed) }
        expectNoDifference(revealed?.edgeHidden.map(\.id), [77])
    }

    @Test(arguments: [(.left, CGPoint(x: -776, y: 100)), (.right, CGPoint(x: 3_336, y: 100)), (.up, CGPoint(x: 100, y: -536)), (.down, CGPoint(x: 100, y: 1_056))] as [(Direction, CGPoint)])
    func closingRestoresEveryWindowHiddenAtAnEdge(edge: Direction, hiddenOrigin: CGPoint) async throws {
        let (controller, requested) = controller()
        try await controller.execute(.hideAtEdge(edge: edge))
        let edgeHidden = await controller.snapshot.edgeHidden
        expectNoDifference(edgeHidden.map(\.id), [77])
        try await controller.close()
        let writes = requested.elements.flatMap(\.writes)
        expectNoDifference(writes.map(\.windowID), [77, 77])
        expectNoDifference(writes.map(\.targetFrame), [CGRect(origin: hiddenOrigin, size: Self.window.frame.size), Self.window.frame])
        let closed = await refusal(of: .place(.half(.left)), by: controller)
        expectNoDifference(closed, .windowServer(.notOpen))
    }

    // --- [LAYOUTS]

    @Test func aCapturedLayoutIsStoredAndNamedInAMessage() async throws {
        let stored = Recorded<WorkspaceLayoutSnapshot>()
        let (controller, requested) = controller(layouts: LayoutPersistence(loadAll: { [] }, save: stored.append, delete: { _ in }))
        try await controller.execute(.workspace(.capture(named: "Daily")))
        expectNoDifference(requested.elements.notices, ["Daily"])
        expectNoDifference(stored.elements.map(\.name), ["Daily"])
    }

    @Test(arguments: Ending.allCases) func applyingALayoutLastsUntilItsLastWindowIsPlacedOrGivenUp(ending: Ending) async throws {
        let apps = ["com.example.Editor", "com.example.Missing"].map { bundleID in
            WorkspaceAppSnapshot(bundleID: bundleID, displayUUID: primaryDisplay.uuid, normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1))
        }
        let layout = WorkspaceLayoutSnapshot(id: WorkspaceLayoutSnapshot.ID(UUID()), name: "Studio", displays: connectedDisplays, apps: apps)
        var state = DesktopState([Self.window])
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
        case .expiry: try await pauses.requireFirst().answer()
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

    @Test func aCommandStillQueuedWhenTheControllerClosesIsRefused() async throws {
        let (lock, turns) = (AsyncLock(), Recorded<Bool>())
        let isStopped = Mutex(false)
        let command = try await lock.withLock {
            defer { isStopped.withLock { isStopped in isStopped = true } }
            return Task.immediate {
                await WindowControlError.failure { () async throws(WindowControlError) in
                    try await WindowController.withReadyDesktop(lock: lock, ready: { nil }, stopped: { isStopped.withLock(\.self) }) { isOneShot in turns.append(isOneShot) }
                }
            }
        }
        let refusal = await command.value
        expectNoDifference(refusal, .windowServer(.notOpen))
        expectNoDifference(turns.elements, [])
    }

    @Test func aCancelledCommandGivesItsTurnToTheNextOne() async throws {
        let (lock, turns) = (AsyncLock(), Recorded<String>())
        func command(_ name: String) -> Task<WindowControlError?, Never> {
            Task.immediate {
                await WindowControlError.failure { () async throws(WindowControlError) in
                    try await WindowController.withReadyDesktop(lock: lock, ready: { nil }, stopped: { false }) { _ in turns.append(name) }
                }
            }
        }
        let (cancelled, next) = try await lock.withLock {
            let queued = (command("cancelled"), command("next"))
            queued.0.cancel()
            return queued
        }
        let refusals = await [cancelled.value, next.value]
        expectNoDifference(refusals, [.cancelled, nil])
        expectNoDifference(turns.elements, ["next"])
    }

    // --- [SOCKET]

    @Test(
        .socketFolder,
        arguments: [
            ([], .minimized, [.integer(77), .object(["command": .string("minimize")])], [.string(Self.instance), .bool(true)]), (.minimized, .minimized, [], [.string(Self.instance), .bool(false)]),
            ([], nil, [.integer(77), .object(["command": .string("minimize")])], [])
        ] as [(WindowTags, WindowTags?, [JSONValue], [JSONValue])]) func theSocketSaysWhatItSubmittedAndWhatThatChanged(
            standing: WindowTags, after: WindowTags?, submitted: [JSONValue], changed: [JSONValue]
        ) async throws
    {
        let submissions = Recorded<SystemWindowCommand>()
        var operations = WindowController.Operations.accepting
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
