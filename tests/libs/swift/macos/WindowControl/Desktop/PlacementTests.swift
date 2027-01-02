internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Processes
internal import PropertyBased
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [VALUES] --------------------------------------------------------------------------

private let halves = WindowCommand.cycle(id: "halves", steps: [.place(.half(.left)), .place(.half(.right)), .place(.maximize)], reverseOnShift: true)

// --- [TESTS] ---------------------------------------------------------------------------

struct PlacementTests {
    private static let fitted = usableScreen.divided(atDistance: 1_200, from: .maxXEdge).slice

    // --- [WRITES]

    @Test func eachWindowIsSentToWhereTheDesktopShowsIt() async {
        let commands: [WindowCommand] = [
            .place(.half(.down)), .display(.next), .arrange(.tile()), .arrange(.cascade(.init())), .place(.undo), .place(.initial), halves, .place(.grid(GridCell(columns: 2, rows: 2, column: 1))),
            .place(.frame(by: .anchor(anchor: .center)))
        ]
        await propertyCheck(
            input: Gen.int(in: 0...(commands.count - 1)).array(of: 1...12),
            perform: { choices in
                var state = DesktopState(quarters)
                var shown = state.windows.mapValues(\.frame)
                choices.forEach { choice in
                    let before = state
                    state.run(commands[choice]).flatMap(\.writes).forEach { request in
                        let landed = request.targetFrame.offsetBy(dx: 1, dy: -2)
                        shown[.init(rawValue: request.windowID)] = landed
                        _ = state.settle(request, with: .applied(landed), from: before)
                    }
                    expectNoDifference(state.windows.mapValues(\.frame), shown)
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [(200, 7, 1), (100, 8, 1), (100, 7, 2)] as [(pid_t, Int32, UInt64)]) func aReusedNumberRejectsTheOldTargetAndItsLateFrame(pid: pid_t, connection: Int32, started: UInt64) throws {
        let instance = UUID()
        let original = WindowSnapshot(7).with { window in
            (window.instance, window.ownerConnection, window.tabGroupID, window.process) = (instance, 7, .init(rawValue: 1), ProcessInstance(pid: 100, started: 1))
        }
        let before = DesktopState([original])
        var state = before
        let stale = try #require(state.reduce(.execute(command: halves, target: .instance(id: instance))).flatMap(\.writes).first)
        let record = WindowRecord(id: 7, ownerPID: pid, bounds: standing, ownerConnection: connection, isOrderedIn: true, spaceIDs: [10])
        let identity = WindowIdentity(ownerPID: pid, process: ProcessInstance(pid: pid, started: started), title: nil, role: nil, subrole: nil, tabGroupID: nil, documentURL: nil)
        let replacement = WindowSnapshot(
            record, owned: .init(name: "Editor", bundleID: "com.example.Editor", isHidden: false), known: identity, on: primaryDisplay, in: state,
            prior: state.previousWindow(for: record, known: identity))
        _ = state.reduce(.windowsObserved([replacement]))
        let current = try #require(state.windows[7])
        #expect(current.instance != nil)
        #expect(current.instance != instance)
        #expect(current.creationRank != original.creationRank)
        expectNoDifference(current.title, "")
        expectNoDifference(current.tabGroupID, nil)
        expectNoDifference(current.process, identity.process)
        expectNoDifference(state.reduce(.execute(command: .system(.close), target: .instance(id: instance))), [])
        state.run(.place(.undo), on: .window(id: 7))
        expectNoDifference(state.windows[7]?.frame, standing)
        state.run(halves, on: .window(id: 7))
        expectNoDifference(state.settle(stale, with: .applied(usableScreen), from: before), .cancelled)
        expectNoDifference(state.windows[7]?.frame, leftHalf)
    }

    @Test func theLastWriteOfEachWindowIsMadeWhereItsBatchStood() {
        let write = { (id: CGWindowID, x: CGFloat) in FrameWriteRequest(windowID: id, pid: 100, targetFrame: CGRect(x: x, y: 0, width: 100, height: 100), ownerConnection: 8) }
        let notice = DesktopEffect.showNotice(title: "Placed", subtitle: nil, displayID: 1)
        let (writing, effects) = WindowController.selectingFrameWrites(in: [.writeFrames([write(1, 1), write(2, 1), write(1, 2)]), notice, .writeFrames([write(2, 2), write(3, 1), write(2, 3)])])
        expectNoDifference(writing, [1: 0, 2: 2, 3: 2])
        expectNoDifference(effects, [.writeFrames([write(1, 2)]), notice, .writeFrames([write(2, 3), write(3, 1)])])
    }

    // --- [HISTORY]

    @Test func aHiddenWindowNeverTakesItsEarlierWriteAndARefusalLeavesItsSiblingApplied() async throws(any Error) {
        let windows = ([1, 2, 3] as [WindowSnapshot.ID]).map { id in WindowSnapshot(id, frame: standing) }
        let before = DesktopState(windows)
        var next = before
        let requests = windows.map { window in FrameWriteRequest(windowID: window.id.rawValue, pid: window.pid, targetFrame: leftHalf) }
        windows.forEach { window in next.windows[window.id]?.frame = leftHalf }
        next.managed[2, default: ManagedWindow()].isHiddenByWorkspace = true
        let earlier = FrameWriteRequest(windowID: 2, pid: windows[1].pid, targetFrame: rightHalf)
        let selected = WindowController.selectingFrameWrites(in: [.writeFrames([requests[0], earlier]), .writeFrames(Array(requests.dropFirst()))])
        let sent = Recorded<[CGWindowID]>()
        var operations = WindowController.Operations.accepting
        operations.write = { batch, _, _, _ in
            sent.append(batch.map(\.windowID))
            return (FrameWriteReport(outcomes: [1: .applied(Self.fitted), 3: .failure(.refused)]), [])
        }
        let controller = WindowController(initialState: before, operations: operations)
        let effects = selected.effects.map(\.writes)
        let changes = try await controller.write(effects[0], motion: .instant, policy: .init(), from: before, into: &next)
        let failure = await WindowControlError.failure { () async throws(WindowControlError) in _ = try await controller.write(effects[1], motion: .instant, policy: .init(), from: before, into: &next)
        }
        expectNoDifference(failure, .windowServer(.refused))
        expectNoDifference(sent.elements, [[1], [3]])
        expectNoDifference(changes.map(\.achieved), [Self.fitted])
        expectNoDifference(next.windows[1]?.frame, Self.fitted)
        expectNoDifference(next.windows[3]?.frame, standing)
    }

    @Test(arguments: [([.place(.undo)], leftHalf), ([.place(.undo), .place(.undo)], standing), ([.place(.initial)], standing)] as [([WindowCommand], CGRect)]) func aPlacedWindowGoesBackToWhereItStood(
        commands: [WindowCommand], frame: CGRect
    ) {
        var state = DesktopState([WindowSnapshot(1, frame: standing)])
        ([WindowCommand.place(.half(.left)), .place(.maximize)] + commands).forEach { command in state.run(command) }
        expectNoDifference(state.windows[1]?.frame, frame)
    }

    @Test(arguments: [(.applied(Self.fitted), Self.fitted, [1: standing]), (.failure(.refused), nil, [:])] as [(FrameWriteOutcome, CGRect?, [WindowSnapshot.ID: CGRect])])
    func undoRemembersOnlyTheFrameTheApplicationAccepted(outcome: FrameWriteOutcome, applied: CGRect?, undo: [WindowSnapshot.ID: CGRect]) throws {
        let before = DesktopState([WindowSnapshot(1, frame: standing)])
        var state = before
        let request = try #require(state.run(.place(.half(.right))).flatMap(\.writes).first)
        expectNoDifference(request.targetFrame, rightHalf)
        expectNoDifference(request.placement?.frame(accepting: Self.fitted.size), Self.fitted)
        _ = state.settle(request, with: outcome, from: before)
        expectNoDifference(state.windows[1]?.frame, applied ?? standing)
        expectNoDifference(state.managed[1]?.history?.appliedFrame, applied)
        expectNoDifference(state.run(.place(.undo)).written, undo)
    }

    // --- [COMMANDS]

    @Test(arguments: [([false], leftHalf), ([false, false], rightHalf), ([false, false, false, false], leftHalf), ([false, false, true], leftHalf), ([true], usableScreen)] as [([Bool], CGRect)])
    func aCycleStepsOnWithEachPressAndBackUnderShift(presses: [Bool], frame: CGRect) {
        var state = DesktopState([WindowSnapshot(7)])
        presses.forEach { isShiftHeld in _ = state.reduce(.execute(command: halves, shiftHeld: isShiftHeld)) }
        expectNoDifference(state.windows[7]?.frame, frame)
    }

    @Test func aCycleStartsOverOnceTheKeysOfAnotherRan() throws {
        let links = [halves, .cycle(id: "whole", steps: [.place(.maximize)], reverseOnShift: false)].enumerated().map { index, cycle in
            BindingLink(trigger: SystemShortcut(keyCode: CGKeyCode(index), modifiers: [.command]), command: cycle, sequenceOriginID: UUID())
        }
        var state = DesktopState([WindowSnapshot(7)])
        state.bindings = BindingStore(bindings: links)
        let frames = try [0, 0, 1, 0].map { key in
            let press = try #require(InputEvent.keyChord(links[key].trigger, match: links[key]).targeted(at: state.windows[7]))
            _ = state.reduce(.input(press))
            return state.windows[7]?.frame
        }
        expectNoDifference(frames, [leftHalf, rightHalf, usableScreen, leftHalf])
    }

    @Test func runsAChordPressedWithCapsLockOn() throws {
        var state = DesktopState([WindowSnapshot(7)])
        state.bindings = BindingStore(bindings: [BindingLink(trigger: SystemShortcut(keyCode: 4, modifiers: [.command]), command: .place(.half(.left)))])
        let chord = SystemShortcut(keyCode: 4, modifiers: [.command], capsLock: true)
        let press = try #require(InputEvent.keyChord(chord, match: state.bindings.link(matching: chord)).targeted(at: state.windows[7]))
        _ = state.reduce(.input(press))
        expectNoDifference(state.windows[7]?.frame, leftHalf)
    }

    @Test(arguments: [(false, leftHalf), (true, rightHalf)]) func aPairedCommandRunsItsOppositeUnderShift(isShiftHeld: Bool, frame: CGRect) {
        var state = DesktopState([WindowSnapshot(3)])
        _ = state.reduce(.execute(command: .paired(primary: .place(.half(.left)), opposite: .place(.half(.right))), shiftHeld: isShiftHeld))
        expectNoDifference(state.windows[3]?.frame, frame)
    }

    @Test func fillTakesTheRoomAnotherWindowLeaves() {
        var state = DesktopState([WindowSnapshot(1, frame: leftHalf), WindowSnapshot(2, frame: standing)], focusedWindowID: 2)
        state.run(.place(.frame(by: .fill(avoiding: []))))
        expectNoDifference(state.windows[2]?.frame, rightHalf)
    }

    @Test func groupCommandsLeaveBackgroundWorkspacesAlone() throws {
        let hidden = WindowSnapshot(2, frame: leftHalf)
        var state = DesktopState([WindowSnapshot(1), hidden])
        let other = try #require(state.workspaceKey(for: 10, slot: 2))
        state.run(.workspace(.moveWindow(workspace: other)), on: .window(id: hidden.id))
        let minimizing = state.run(.system(.minimizeOthers))
        #expect(minimizing.isEmpty)

        state.run(.place(.frame(by: .fill(avoiding: []))))
        expectNoDifference(state.windows[1]?.frame, usableScreen)
        state.run(.arrange(.tile(lineLength: 1)))
        expectNoDifference(state.windows[1]?.frame, usableScreen)
        expectNoDifference(state.windows[2]?.frame, hidden.frame)
    }

    @Test func minimizeOthersTargetsEveryOtherVisibleWindowOnSameSpace() {
        let focused = WindowSnapshot(1, pid: 101)
        let siblingA = WindowSnapshot(2, pid: 102, bundleID: "com.example.B", mruRank: 2)
        let siblingB = WindowSnapshot(3, pid: 103, bundleID: "com.example.C", mruRank: 3)
        let otherSpace = WindowSnapshot(4, pid: 104, bundleID: "com.example.D", spaceID: 20, mruRank: 4)
        var state = DesktopState([focused, siblingA, siblingB, otherSpace])

        let effects = state.run(.system(.minimizeOthers))
        expectNoDifference(effects, [.performSystemCommand(window: siblingA, command: .minimize), .performSystemCommand(window: siblingB, command: .minimize)])
    }

    // --- [DISPLAYS]

    @Test func aTransferUsesTheFrameObservedOnTheDestinationDisplay() throws {
        let before = DesktopState([WindowSnapshot(5, frame: leftHalf)])
        var state = before
        let request = try #require(state.run(.display(.next)).flatMap(\.writes).first)
        let requested = CGRect(x: 1_920, y: 40, width: 720, height: 860)
        let actual = CGRect(x: 1_920, y: 40, width: 800, height: 860)
        let landed = WindowSnapshot(5).record(at: actual, spaces: [20])
        expectNoDifference(request.targetFrame, requested)
        expectNoDifference(state.settle(request, with: .applied(requested), from: before, confirmingArrival: .success(landed)), nil)
        expectNoDifference(state.windows[5]?.displayID, 2)
        expectNoDifference(state.windows[5]?.spaceID, 20)
        expectNoDifference(state.windows[5]?.frame, actual)
        expectNoDifference(state.managed[5]?.history?.appliedFrame, actual)
        expectNoDifference(state.managed[5]?.history?.undoStack, [leftHalf])
    }

    @Test func transitioningDisplayDoesNotAdoptAnotherDisplaysSpace() {
        var state = DesktopState([])
        _ = state.reduce(.displaysChanged(displays: state.displays, activeDisplayID: state.activeDisplayID, spacesByDisplay: [secondaryDisplay.uuid: 20]))
        expectNoDifference(state.activeSpaceID, nil)
        expectNoDifference(state.activeWorkspace, nil)
    }
}
