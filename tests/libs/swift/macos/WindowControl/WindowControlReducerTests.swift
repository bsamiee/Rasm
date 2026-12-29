internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Keyboard
internal import OrderedCollections
internal import Pointer
internal import Processes
internal import PropertyBased
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

private let screen = DesktopFixtures.primaryDisplay.usableBounds
private let left = CGRect(x: 0, y: 40, width: 960, height: 1_040)
private let right = CGRect(x: 960, y: 40, width: 960, height: 1_040)
private let standing = CGRect(x: 200, y: 180, width: 700, height: 500)
private let halves = WindowCommand.cycle(id: "halves", steps: [.place(.half(.left)), .place(.half(.right)), PlacementPreset.maximize.command], reverseOnShift: true)
private let corner = CGPoint(x: 960, y: 560)
private let quarters = [
    DesktopFixtures.makeWindow(id: 1, frame: CGRect(x: 0, y: 40, width: 960, height: 520)), DesktopFixtures.makeWindow(id: 2, frame: CGRect(x: 960, y: 40, width: 960, height: 520)),
    DesktopFixtures.makeWindow(id: 3, frame: CGRect(x: 0, y: 560, width: 960, height: 520)), DesktopFixtures.makeWindow(id: 4, frame: CGRect(x: 960, y: 560, width: 960, height: 520))
]
private let listed = [
    DesktopFixtures.makeWindow(id: 1, pid: 101, bundleID: "com.apple.Safari", appName: "Safari", title: "Docs", mruRank: 2).with { window in (window.creationRank, window.isMinimized) = (1, true) },
    DesktopFixtures.makeWindow(id: 2, pid: 102, bundleID: "com.mitchellh.ghostty", appName: "Ghostty", title: "Build", mruRank: 0).with { window in window.creationRank = 4 },
    DesktopFixtures.makeWindow(id: 3, pid: 103, bundleID: "com.apple.Preview", appName: "Preview", title: "Diagram", displayID: 2, spaceID: 20, mruRank: 1).with { window in
        (window.creationRank, window.isFullscreen) = (3, true)
    },
    DesktopFixtures.makeWindow(id: 4, pid: 102, bundleID: "com.mitchellh.ghostty", appName: "Ghostty", title: "Shell", mruRank: 3).with { window in (window.creationRank, window.isHidden) = (2, true) }
]

private func resize(_ phase: GesturePhase, to cursor: CGPoint) -> DesktopEvent {
    .input(.dragHover(DesktopFixtures.hover(1, at: cursor, phase: phase, kind: .resize(edges: [.right, .down]), isModifierDrag: true)))
}

private func cursor(_ offset: CGVector) -> CGPoint { CGPoint(x: 600 + offset.dx, y: 500 + offset.dy) }

private func menu(_ phase: GesturePhase, at offset: CGVector = .zero) -> DesktopEvent {
    .input(.modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: phase, cursorLocation: cursor(offset))))
}

private func pointing(_ offset: CGVector) -> DesktopEvent { .input(.pointerMoved(location: cursor(offset), timestamp: .zero)) }

extension DesktopEffect { fileprivate var writes: [FrameWriteRequest] { self[case: \.writeFrames] ?? [] } }

extension DesktopState {
    fileprivate mutating func perform(_ event: DesktopEvent) {
        let previous = self
        reduce(event).flatMap(\.writes).forEach { write in _ = settle(write, with: .applied(write.targetFrame), from: previous) }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowControlReducerTests {

    // --- [PLACEMENT]

    @Test func eachWindowIsSentToWhereTheDesktopShowsIt() async {
        let commands: [WindowCommand] = [
            .place(.half(.down)), .display(.next), .arrange(.tile()), .arrange(.cascade), .place(.undo), .place(.initial), halves, .place(.grid(GridCell(columns: 2, rows: 2, column: 1))),
            PlacementPreset.anchor(anchor: .center).command
        ]
        await propertyCheck(
            input: Gen.int(in: 0...(commands.count - 1)).array(of: 1...12),
            perform: { choices in
                var state = DesktopFixtures.makeState(windows: quarters)
                var shown = state.windows.mapValues(\.frame)
                choices.forEach { choice in
                    let before = state
                    state.reduce(.execute(command: commands[choice])).flatMap(\.writes).forEach { request in
                        let landed = request.targetFrame.offsetBy(dx: 1, dy: -2)
                        shown[.init(rawValue: request.windowID)] = landed
                        _ = state.settle(request, with: .applied(landed), from: before)
                    }
                    expectNoDifference(state.windows.mapValues(\.frame), shown)
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [([.place(.undo)], left), ([.place(.undo), .place(.undo)], standing), ([.place(.initial)], standing)] as [([WindowCommand], CGRect)]) func aPlacedWindowGoesBackToWhereItStood(
        commands: [WindowCommand], frame: CGRect
    ) {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1, frame: standing)])
        ([.place(.half(.left)), PlacementPreset.maximize.command] + commands).forEach { command in _ = state.reduce(.execute(command: command)) }
        expectNoDifference(state.windows[1]?.frame, frame)
    }

    @Test(arguments: [true, false]) func undoRemembersOnlyTheFrameTheApplicationAccepted(accepted: Bool) throws {
        let before = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1, frame: standing)])
        var state = before
        let request = try #require(state.reduce(.execute(command: .place(.half(.right)))).flatMap(\.writes).first)
        let fitted = CGRect(x: 720, y: 40, width: 1_200, height: 1_040)
        expectNoDifference(request.targetFrame, right)
        expectNoDifference(request.placement?.frame(accepting: fitted.size), fitted)
        _ = state.settle(request, with: accepted ? .applied(fitted) : .failure(.refused), from: before)
        expectNoDifference(state.windows[1]?.frame, accepted ? fitted : standing)
        expectNoDifference(state.managed[1]?.history?.appliedFrame, accepted ? fitted : nil)
        expectNoDifference(state.reduce(.execute(command: .place(.undo))).written, accepted ? [1: standing] : [:])
    }

    @Test(arguments: [([false], left), ([false, false], right), ([false, false, false, false], left), ([false, false, true], left), ([true], screen)] as [([Bool], CGRect)])
    func aCycleStepsOnWithEachPressAndBackUnderShift(presses: [Bool], frame: CGRect) {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 7)])
        presses.forEach { isShiftHeld in _ = state.reduce(.execute(command: halves, shiftHeld: isShiftHeld)) }
        expectNoDifference(state.windows[7]?.frame, frame)
    }

    @Test func aCycleStartsOverOnceTheKeysOfAnotherRan() {
        let links = [halves, .cycle(id: "whole", steps: [PlacementPreset.maximize.command], reverseOnShift: false)].enumerated().map { index, cycle in
            BindingLink(trigger: SystemShortcut(keyCode: CGKeyCode(index), modifiers: [.command]), command: cycle, sequenceOriginID: UUID())
        }
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 7)])
        state.bindings = BindingStore(bindings: links)
        let frames = [0, 0, 1, 0].map { key in
            _ = state.reduce(.input(.keyChord(links[key].trigger)))
            return state.windows[7]?.frame
        }
        expectNoDifference(frames, [left, right, screen, left])
    }

    @Test(arguments: [(200, 7, 1), (100, 8, 1), (100, 7, 2)] as [(pid_t, Int32, UInt64)]) func aReusedNumberRejectsTheOldTargetAndItsLateFrame(pid: pid_t, connection: Int32, started: UInt64) throws {
        let instance = UUID()
        let original = DesktopFixtures.makeWindow(id: 7).with { window in
            (window.instance, window.ownerConnection, window.tabGroupID, window.process) = (instance, 7, "original", ProcessInstance(pid: 100, started: 1))
        }
        let before = DesktopFixtures.makeState(windows: [original])
        var state = before
        let stale = try #require(state.reduce(.execute(command: halves, target: .instance(id: instance))).flatMap(\.writes).first)
        let record = WindowRecord(id: 7, ownerPID: pid, bounds: standing, ownerConnection: connection, isOrderedIn: true, spaceIDs: [10])
        let identity = WindowIdentity(ownerPID: pid, process: ProcessInstance(pid: pid, started: started), title: nil, role: nil, subrole: nil, tabGroupID: nil, documentURL: nil)
        let replacement = WindowSnapshot(record, owned: ("Editor", "com.example.Editor", false), known: identity, on: DesktopFixtures.primaryDisplay, in: state)
        _ = state.reduce(.windowObserved(replacement))
        let current = try #require(state.windows[7])
        #expect(current.instance != nil && current.instance != instance && current.creationRank != original.creationRank)
        expectNoDifference(current.title, "")
        expectNoDifference(current.tabGroupID, nil)
        expectNoDifference(current.process, identity.process)
        expectNoDifference(state.reduce(.execute(command: .system(command: .close), target: .instance(id: instance))), [])
        _ = state.reduce(.execute(command: .place(.undo), target: .window(id: 7)))
        expectNoDifference(state.windows[7]?.frame, standing)
        _ = state.reduce(.execute(command: halves, target: .window(id: 7)))
        expectNoDifference(state.settle(stale, with: .applied(screen), from: before), .cancelled)
        expectNoDifference(state.windows[7]?.frame, left)
    }

    @Test func runsAChordPressedWithCapsLockOn() {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 7)])
        state.bindings = BindingStore(bindings: [BindingLink(trigger: SystemShortcut(keyCode: 4, modifiers: [.command]), command: .place(.half(.left)))])
        _ = state.reduce(.input(.keyChord(SystemShortcut(keyCode: 4, modifiers: [.command], capsLock: true))))
        expectNoDifference(state.windows[7]?.frame, left)
    }

    @Test(arguments: [(false, left), (true, right)]) func aPairedCommandRunsItsOppositeUnderShift(isShiftHeld: Bool, frame: CGRect) {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 3)])
        _ = state.reduce(.execute(command: .paired(primary: .place(.half(.left)), opposite: .place(.half(.right))), shiftHeld: isShiftHeld))
        expectNoDifference(state.windows[3]?.frame, frame)
    }

    @Test func fillTakesTheRoomAnotherWindowLeaves() {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1, frame: left), DesktopFixtures.makeWindow(id: 2, frame: standing)], focusedWindowID: 2)
        _ = state.reduce(.execute(command: PlacementPreset.fill.command))
        expectNoDifference(state.windows[2]?.frame, right)
    }

    @Test func groupCommandsLeaveBackgroundWorkspacesAlone() throws {
        let hidden = DesktopFixtures.makeWindow(id: 2, frame: left)
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1), hidden])
        let other = try #require(state.workspaceKey(for: 10, slot: 2))
        _ = state.reduce(.execute(command: .workspace(.moveWindow(workspace: other)), target: .window(id: hidden.id)))
        let minimizing = state.reduce(.execute(command: .system(command: .minimizeOthers)))
        #expect(minimizing.isEmpty)

        _ = state.reduce(.execute(command: PlacementPreset.fill.command))
        expectNoDifference(state.windows[1]?.frame, screen)
        _ = state.reduce(.execute(command: .arrange(.tile(columns: 1))))
        expectNoDifference(state.windows[1]?.frame, screen)
        expectNoDifference(state.windows[2]?.frame, hidden.frame)
    }

    @Test func minimizeOthersTargetsEveryOtherVisibleWindowOnSameSpace() {
        let focused = DesktopFixtures.makeWindow(id: 1, pid: 101, spaceID: 10)
        let siblingA = DesktopFixtures.makeWindow(id: 2, pid: 102, bundleID: "com.example.B", spaceID: 10, mruRank: 2)
        let siblingB = DesktopFixtures.makeWindow(id: 3, pid: 103, bundleID: "com.example.C", spaceID: 10, mruRank: 3)
        let otherSpace = DesktopFixtures.makeWindow(id: 4, pid: 104, bundleID: "com.example.D", spaceID: 20, mruRank: 4)
        var state = DesktopFixtures.makeState(windows: [focused, siblingA, siblingB, otherSpace], focusedWindowID: 1)

        let effects = state.reduce(.execute(command: .system(command: .minimizeOthers), target: .focused))
        expectNoDifference(effects, [.performSystemCommand(windowID: 2, pid: 102, command: .minimize), .performSystemCommand(windowID: 3, pid: 103, command: .minimize)])
    }

    @Test func aTransferUsesTheFrameObservedOnTheDestinationDisplay() throws {
        let before = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 5, frame: left)])
        var state = before
        let request = try #require(state.reduce(.execute(command: .display(.next))).flatMap(\.writes).first)
        let requested = CGRect(x: 1_920, y: 40, width: 720, height: 860)
        let actual = CGRect(x: 1_920, y: 40, width: 800, height: 860)
        let landed = WindowRecord(id: 5, ownerPID: 100, bounds: actual, spaceIDs: [20])
        expectNoDifference(request.targetFrame, requested)
        expectNoDifference(state.settle(request, with: .applied(requested), from: before, confirmingArrival: landed), nil)
        expectNoDifference(state.windows[5]?.displayID, 2)
        expectNoDifference(state.windows[5]?.spaceID, 20)
        expectNoDifference(state.windows[5]?.frame, actual)
        expectNoDifference(state.managed[5]?.history?.appliedFrame, actual)
        expectNoDifference(state.managed[5]?.history?.undoStack, [left])
    }

    @Test func transitioningDisplayDoesNotAdoptAnotherDisplaysSpace() {
        var state = DesktopFixtures.makeState()
        _ = state.reduce(.displaysChanged(displays: state.displays, activeDisplayID: state.activeDisplayID, spacesByDisplay: [DesktopFixtures.secondaryUUID: 20]))
        expectNoDifference(state.activeSpaceID, nil)
        expectNoDifference(state.activeWorkspace, nil)
    }

    // --- [RESIZING]

    @Test func fourWindowsMeetWhereTheirCornerIsDragged() async {
        await propertyCheck(
            input: zip(Gen.int(in: 0...8), Gen.int(in: 0...8)).array(of: 1...6),
            perform: { path in
                var state = DesktopFixtures.makeState(windows: quarters)
                let cursors = path.map { column, row in CGPoint(x: 320 + 160 * column, y: 240 + 80 * row) }
                let end = cursors.last ?? corner
                ([resize(.began, to: corner)] + cursors.map { cursor in resize(.changed, to: cursor) } + [resize(.ended, to: end)]).forEach { event in state.perform(event) }
                expectNoDifference(
                    state.windows.mapValues(\.frame),
                    [
                        1: CGRect(x: 0, y: 40, width: end.x, height: end.y - 40), 2: CGRect(x: end.x, y: 40, width: 1_920 - end.x, height: end.y - 40),
                        3: CGRect(x: 0, y: end.y, width: end.x, height: 1_080 - end.y), 4: CGRect(x: end.x, y: end.y, width: 1_920 - end.x, height: 1_080 - end.y)
                    ])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func oneUndoTakesBackAWholeResize() {
        var state = DesktopFixtures.makeState(windows: quarters)
        [resize(.began, to: corner), resize(.changed, to: CGPoint(x: 1_100, y: 650)), resize(.changed, to: CGPoint(x: 1_060, y: 640)), resize(.ended, to: CGPoint(x: 1_020, y: 620))].forEach { event in
            state.perform(event)
        }
        quarters.forEach { window in state.perform(.execute(command: .place(.undo), target: .window(id: window.id))) }
        expectNoDifference(quarters.map { window in state.windows[window.id]?.frame }, quarters.map(\.frame))
    }

    @Test(
        arguments: [
            (quarters[1], CGRect(x: 1_100, y: 40, width: 820, height: 520)), (DesktopFixtures.makeWindow(id: 2, frame: quarters[1].frame, spaceID: 11), quarters[1].frame),
            (quarters[1].with { window in window.isMinimized = true }, quarters[1].frame), (quarters[1].with { window in window.isHidden = true }, quarters[1].frame),
            (quarters[1].with { window in window.isFullscreen = true }, quarters[1].frame)
        ] as [(WindowSnapshot, CGRect)]) func onlyAWindowInViewMakesRoomForTheOneBesideIt(neighbor: WindowSnapshot, frame: CGRect)
    {
        var state = DesktopFixtures.makeState(windows: [quarters[0], neighbor])
        [resize(.began, to: corner), resize(.changed, to: CGPoint(x: 1_100, y: 560))].forEach { event in state.perform(event) }
        expectNoDifference(state.windows[2]?.frame, frame)
    }

    // --- [MENU]

    @Test(
        arguments: [
            (.zero, screen), (CGVector(dx: 0, dy: -60), CGRect(x: 0, y: 40, width: 1_920, height: 520)), (CGVector(dx: 45, dy: -45), CGRect(x: 960, y: 40, width: 960, height: 520)),
            (CGVector(dx: 60, dy: 0), right), (CGVector(dx: 0, dy: 60), CGRect(x: 0, y: 560, width: 1_920, height: 520)), (CGVector(dx: -60, dy: 0), left)
        ] as [(CGVector, CGRect)]) func theMenuPutsTheWindowOnTheSidePointedTo(offset: CGVector, frame: CGRect)
    {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 11)])
        [menu(.began), pointing(offset), menu(.ended, at: offset)].forEach { event in _ = state.reduce(event) }
        expectNoDifference(state.windows[11]?.frame, frame)
    }

    private static let widths: DesktopPolicy = {
        var policy = DesktopPolicy.standard
        policy.radialSlotCommands[2] = .cycle(
            id: "widths", steps: [.place(.half(.right)), .place(.grid(GridCell(columns: 3, rows: 1, column: 2))), .place(.grid(GridCell(columns: 3, rows: 1, column: 1, columnSpan: 2)))],
            reverseOnShift: true)
        return policy
    }()

    @Test(
        arguments: [
            (50, 0, right), (50, 1, CGRect(x: 1_280, y: 40, width: 640, height: 1_040)), (50, 2, CGRect(x: 640, y: 40, width: 1_280, height: 1_040)), (50, 3, right),
            (90, 0, CGRect(x: 1_280, y: 40, width: 640, height: 1_040)), (90, 1, CGRect(x: 640, y: 40, width: 1_280, height: 1_040))
        ] as [(CGFloat, Int, CGRect)]) func aClickOrARingOutTakesTheNextStepOfACycle(reach: CGFloat, clicks: Int, frame: CGRect)
    {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 11)], policy: Self.widths)
        let offset = CGVector(dx: reach, dy: 0)
        ([menu(.began), pointing(offset)] + Array(repeating: DesktopEvent.input(.radialCycleAdvance), count: clicks) + [menu(.ended, at: offset)]).forEach { event in _ = state.reduce(event) }
        expectNoDifference(state.windows[11]?.frame, frame)
    }

    @Test func theMenuClosesAndTheWindowStandsWhereItsPreviewStood() async {
        await propertyCheck(
            input: Gen.int(in: 0...59).array(of: 0...10),
            perform: { steps in
                var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 11, frame: standing)], policy: Self.widths)
                _ = state.reduce(menu(.began))
                let path = steps.map { step in step < 49 ? CGVector(dx: 40 * (step % 7 - 3), dy: 40 * (step / 7 - 3)) : nil }
                path.forEach { offset in _ = state.reduce(offset.map(pointing) ?? .input(.radialCycleAdvance)) }
                let previewed = state.overlays.preview?.target
                _ = state.reduce(menu(.ended, at: path.compactMap(\.self).last ?? .zero))
                expectNoDifference(state.windows[11]?.frame, previewed ?? standing)
                expectNoDifference(state.overlays.panel, nil)
            }, sourceLocation: #Testing::sourceLocation)
    }

    // --- [DRAG]

    @Test(arguments: [GesturePhase.ended, .cancelled]) func aWindowThatWasSeeThroughIsSoAgainAfterItsDrag(ending: GesturePhase) {
        var policy = DesktopPolicy.standard
        policy.makeDraggedWindowTransparent = true
        policy.dragOpacity = 0.6
        var state = DesktopFixtures.makeState(policy: policy)
        let window = DesktopFixtures.makeWindow(id: 15, opacity: 0.85)
        let record = WindowRecord(id: window.id.rawValue, ownerPID: window.pid, bounds: window.frame, ownerConnection: 7)
        let rank = state.nextCreationRank
        let grip = DragGrip(window: record, origin: CGPoint(x: 200, y: 110), creationRank: rank)
        _ = state.reduce(.windowObserved(window))
        let effects = [.began, ending].flatMap { phase in state.reduce(.input(.dragHover(DragHoverEvent(grip: grip, cursor: grip.origin, phase: phase)))) }
        let expected = [policy.dragOpacity, window.opacity].map { alpha in
            DesktopEffect.setWindowAlpha(windowID: window.id, pid: window.pid, ownerConnection: record.ownerConnection, creationRank: rank, alpha: alpha)
        }
        expectNoDifference(effects, expected)
    }

    @Test(arguments: [CGFloat(0), 200, 959]) func aSnappedWindowTakesItsOwnSizeUnderThePointerThatDragsIt(x: CGFloat) throws {
        var policy = DesktopPolicy.standard
        policy.restoreWindowFrameOnDrag = true
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 15, frame: standing)], policy: policy)
        let cursor = CGPoint(x: x, y: 60)
        _ = state.reduce(.execute(command: .place(.half(.left))))
        _ = state.reduce(.input(.dragHover(DesktopFixtures.hover(15, at: cursor, phase: .began))))
        let frame = try #require(state.windows[15]?.frame)
        expectNoDifference(frame.size, standing.size)
        #expect(frame.contains(cursor))
    }

    @Test(
        arguments: [([0, 1], true, CGRect(x: 0, y: 40, width: 1_280, height: 1_040)), ([2], true, CGRect(x: 1_280, y: 40, width: 640, height: 1_040)), ([2], false, standing)]
            as [([Int], Bool, CGRect)]) func aDropTakesTheZonesItsPreviewShowed(indices: [Int], isShown: Bool, frame: CGRect) throws
    {
        let thirds = ZoneLayout(name: "Thirds", kind: .columns(count: 3), spacing: 0)
        let zone = ZonePreview(layoutID: thirds.id, zoneIndices: indices, frame: try #require(thirds.combinedZonesRect(indices, in: screen)))
        let hover = { (phase: GesturePhase, zone: ZonePreview?) in DesktopEvent.input(.dragHover(DesktopFixtures.hover(15, at: CGPoint(x: 700, y: 300), phase: phase, zonePreview: zone))) }
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 15, frame: standing)])
        state.zones = state.zones.registering(thirds).assigning(thirds.id, to: ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10))
        [hover(.began, nil), hover(.changed, isShown ? zone : nil)].forEach { event in _ = state.reduce(event) }
        expectNoDifference(state.overlays.preview?.target, isShown ? frame : nil)
        _ = state.reduce(hover(.ended, zone))
        expectNoDifference(state.windows[15]?.frame, frame)
    }

    // --- [SWITCHER]

    @Test(
        arguments: [
            ([], .recentlyUsed, "", [2, 3, 1, 4]), ([], .alphabetical, "", [2, 4, 3, 1]), ([], .creationOrder, "", [1, 4, 3, 2]), ([], .spaceOrder, "", [2, 1, 4, 3]),
            ([.activeApp], .recentlyUsed, "", [2, 4]), ([.activeSpace], .recentlyUsed, "", [2, 1, 4]), ([.activeDisplay], .recentlyUsed, "", [2, 1, 4]),
            ([.notMinimized], .recentlyUsed, "", [2, 3, 4]), ([.notHidden], .recentlyUsed, "", [2, 3, 1]), ([.notFullscreen], .recentlyUsed, "", [2, 1, 4]),
            ([.activeSpace, .notHidden], .alphabetical, "", [2, 1]), ([], .recentlyUsed, "Diagram", [3])
        ] as [(Set<SwitcherFilter.Condition>, SwitcherProfile.Order, String, [WindowSnapshot.ID])]) func aProfileListsTheWindowsItAsksForInItsOrder(
            conditions: Set<SwitcherFilter.Condition>, order: SwitcherProfile.Order, query: String, expected: [WindowSnapshot.ID]
        )
    {
        let profile = SwitcherProfile(slot: 1, title: "Windows", filter: SwitcherFilter(conditions: conditions), order: order)
        let state = SwitcherState(profile, query: query, input: .init(session: 1), displayID: nil, in: DesktopFixtures.makeState(windows: listed, focusedWindowID: 2))
        expectNoDifference(state.groups.map(\.representative.window?.id), expected.map(Optional.some))
    }

    @Test func anotherProfileOpensInTheSamePanelWithTheSameSearch() throws {
        var state = DesktopFixtures.makeState(windows: listed, focusedWindowID: 2)
        _ = state.reduce(.execute(command: .switcher(.open(slot: 1))))
        let first = try #require(state.overlays.panel?.switcher)
        _ = state.reduce(.input(.switcher(.acted(.query("Shell"), from: .panel(first.id)))))
        _ = state.reduce(.execute(command: .switcher(.open(slot: 2))))
        let second = try #require(state.overlays.panel?.switcher)
        expectNoDifference(second.id, first.id)
        expectNoDifference(second.groups.map(\.representative.window?.id), [4])
    }

    @Test func aCommandInTheSwitcherActsOnTheWindowChosenThere() {
        var state = DesktopFixtures.makeState(windows: listed, focusedWindowID: 2)
        _ = state.reduce(.execute(command: .switcher(.open(slot: 1))))
        _ = state.reduce(.execute(command: .switcher(.move(direction: .next))))
        expectNoDifference(state.reduce(.execute(command: .switcher(.perform(command: .close)))), [.performSystemCommand(windowID: 3, pid: 103, command: .close)])
    }

    @Test func aWindowStaysChosenWhileTheListChangesAroundIt() throws {
        var state = DesktopFixtures.makeState(windows: listed, focusedWindowID: 2)
        _ = state.reduce(.execute(command: .switcher(.open(slot: 1))))
        _ = state.reduce(.execute(command: .switcher(.move(direction: .next))))
        _ = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: 9, pid: 109, mruRank: -1)))
        let switcher = try #require(state.overlays.panel?.switcher)
        expectNoDifference(switcher.groups.map(\.representative.window?.id), [9, 2, 3, 1, 4])
        expectNoDifference(switcher.selectedCandidate?.window?.id, 3)
    }

    @Test(arguments: [(SwitcherEvent.Action.commit, [2]), (.cancel, [])] as [(SwitcherEvent.Action, Set<WindowSnapshot.ID>)]) func theSwitcherClosesAndOnlyACommitMovesTheFocus(
        ending: SwitcherEvent.Action, focused: Set<WindowSnapshot.ID>
    ) throws {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1, pid: 101), DesktopFixtures.makeWindow(id: 2, pid: 102, mruRank: 2)])
        _ = state.reduce(.execute(command: .switcher(.open(slot: 1))))
        _ = state.reduce(.execute(command: .switcher(.move(direction: .next))))
        let session = try #require(state.overlays.panel?.switcher?.id)
        expectNoDifference(Set(state.reduce(.input(.switcher(.acted(ending, from: .panel(session))))).focused), focused)
        expectNoDifference(state.focusedWindowID, focused.first ?? 1)
        expectNoDifference(state.overlays.panel, nil)
    }

    @Test func switcherTabGroupIdentityCannotCollideWithStandaloneWindowIDsOrOtherApps() {
        let windows = [
            DesktopFixtures.makeWindow(id: 1, bundleID: "a", appName: "A", title: "Tab", mruRank: 3).with { window in window.tabGroupID = "3" },
            DesktopFixtures.makeWindow(id: 2, bundleID: "a", appName: "A", title: "Recent Tab", mruRank: 1).with { window in window.tabGroupID = "3" },
            DesktopFixtures.makeWindow(id: 3, bundleID: "a", appName: "A", title: "Standalone", mruRank: 2),
            DesktopFixtures.makeWindow(id: 4, bundleID: "b", appName: "B", title: "Other App Tab", mruRank: 4).with { window in window.tabGroupID = "3" }
        ]
        let profile = SwitcherProfile(slot: 1, title: "Tabs", filter: SwitcherFilter(grouping: .tab))
        let state = SwitcherState(profile, query: "", input: .init(session: 1), displayID: nil, in: DesktopFixtures.makeState(windows: windows, focusedWindowID: 1))
        expectNoDifference(state.groups.map(\.representative.window?.id), [2, 3, 4])
        expectNoDifference(state.groups.map(\.count), [2, 1, 1])
        expectNoDifference(state.selectedCandidate?.window?.id, 2)
    }

    @Test(arguments: SwitcherProfile.Order.allCases) func anAppWithoutAWindowStandsBehindTheWindows(order: SwitcherProfile.Order) {
        var desktop = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1, appName: "Editor", mruRank: 2), DesktopFixtures.makeWindow(id: 2, appName: "Editor", mruRank: 1)])
        desktop.applications = [SwitcherApplication(pid: 7, name: "Notes", bundleID: "com.example.Notes", isHidden: false)]
        let profile = SwitcherProfile(slot: 1, title: "All", filter: SwitcherFilter(includeWindowlessApps: true), order: order)
        let state = SwitcherState(profile, query: "", input: .init(session: 1), displayID: nil, in: desktop)
        expectNoDifference(state.groups.count, 3)
        expectNoDifference(state.groups.last?.representative.application?.pid, 7)
    }

    @Test func groupedSwitcherSearchFindsMatchingNonrepresentativeWindowAfterFiltering() {
        let windows = [
            DesktopFixtures.makeWindow(id: 1, bundleID: "a", appName: "A", title: "Notes", mruRank: 1), DesktopFixtures.makeWindow(id: 2, bundleID: "a", appName: "A", title: "Budget", mruRank: 2),
            DesktopFixtures.makeWindow(id: 3, bundleID: "a", appName: "A", title: "Budget Hidden", mruRank: 0).with { window in window.isHidden = true },
            DesktopFixtures.makeWindow(id: 4, bundleID: "b", appName: "B", title: "Budget", mruRank: 0)
        ]
        let profile = SwitcherProfile(slot: 2, title: "Apps", filter: SwitcherFilter(conditions: [.activeApp, .notHidden], grouping: .app))
        let state = SwitcherState(profile, query: "Budget", input: .init(session: 1), displayID: nil, in: DesktopFixtures.makeState(windows: windows, focusedWindowID: 1))
        expectNoDifference(state.groups.map(\.representative.window?.id), [2])
        expectNoDifference(state.groups.map(\.count), [2])
    }

    // --- [BACKLOG]

    @Test(.timeLimit(.minutes(1))) func aBusyReaderStillGetsTheEndOfEachDrag() async {
        let window = WindowRecord(id: 1, ownerPID: 100, bounds: standing)
        let events = [Duration.zero, .seconds(1)].flatMap { start in
            let grip = DragGrip(window: window, origin: corner, beganAt: start)
            return [GesturePhase.began, .changed, .changed, .ended].enumerated().map { step, phase in
                DesktopEvent.input(.dragHover(DragHoverEvent(grip: grip, cursor: CGPoint(x: 200 + step, y: 200), phase: phase)))
            }
        }
        let queued = Deferred<Void, Never>()
        let coalesced = events.async.coalesced(
            by: { event in
                (event == events.last ? queued : nil)?.resolve()
                return event.coalescingKey
            }, limit: 3)
        let received = await Array(
            coalesced.map { event in
                _ = await queued.outcome()
                return event
            })
        expectNoDifference(received, [events[0], events[2], events[3], events[4], events[6], events[7]])
        let input = Broadcast<DesktopEvent>()
        let surviving = input.desktopEvents(2, onDrop: { count in #expect(count == 6) }, mapping: \.self)
        events.forEach(input.yield)
        input.finish()
        let afterLoss = await Array(surviving)
        expectNoDifference(afterLoss, [.interactionCancelled, events[6], events[7]])
    }

    @Test(arguments: [("Saved", 1, 1), ("Nothing to undo here", 1, 2), ("Nothing to undo here", 0, 0)]) func aMessageStaysAsLongAsItTakesToReadUnlessMessagesAreOff(
        message: String, shortest: Int, expected: Int
    ) {
        var policy = DesktopPolicy.standard
        policy.flashDuration = .seconds(shortest)
        policy.flashDurationPerWord = .milliseconds(500)
        expectNoDifference(policy.flashDuration(reading: message), .seconds(expected))
    }

    @Test func theSwitcherCountsTheDesktopsOfADisplayAsMissionControlDoes() {
        let windows = [
            DesktopFixtures.makeWindow(id: 1, spaceID: 412), DesktopFixtures.makeWindow(id: 2, displayID: 2, spaceID: 20),
            DesktopFixtures.makeWindow(id: 3, spaceID: 9).with { window in window.isFullscreen = true }
        ]
        var desktop = DesktopFixtures.makeState(windows: windows)
        desktop.managedSurfaces = [
            ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10), ZoneSurfaceKey(displayUUID: DesktopFixtures.secondaryUUID, spaceID: 20),
            ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 412)
        ]
        let state = SwitcherState(SwitcherProfile(slot: 1, title: "All"), query: "", input: .init(session: 1), displayID: nil, in: desktop)
        expectNoDifference(windows.map { window in state.desktop(of: .window(window)) }, [.ordinal(2), nil, .fullscreen])
    }
}
