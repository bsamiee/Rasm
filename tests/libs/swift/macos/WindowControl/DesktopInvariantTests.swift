internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import Pointer
internal import PropertyBased
internal import Tagged
internal import Testing
internal import Trackpad
internal import WindowServer

@testable internal import WindowControl

// --- [VALUES] --------------------------------------------------------------------------

private let phases: [GesturePhase] = [.began, .changed, .changed, .ended, .cancelled]

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Screen {
    var desktop: DesktopState
    var opacity: [WindowSnapshot.ID: (creationRank: Int, alpha: Float)] = [:]
    var isMissionControlActive = false

    var strays: Set<WindowSnapshot.ID> {
        let layouts = desktop.layoutWorkspaces.values.flatMap { workspace in [workspace.layout] + workspace.undo + workspace.redo }
        let tiled = layouts.flatMap { layout in Set(layout.strip.columns.flatMap(\.members)).union(layout.tiling.states.keys).union(layout.tiling.root?.windowIDs ?? []) }
        let held = desktop.managed.keys.map(\.self) + desktop.stash.ids + desktop.zoneTabs.values.flatMap(\.windowIDs)
        let focused = [desktop.focusedWindowID].compactMap(\.self) + desktop.layoutWorkspaces.values.compactMap(\.focused)
        return Set(tiled + held + focused).subtracting(desktop.windows.keys)
    }

    mutating func perform(_ event: DesktopEvent) {
        isMissionControlActive = event == .windowServer(.missionControlChanged(active: true)) || isMissionControlActive && event != .windowServer(.missionControlChanged(active: false))
        desktop.reduce(event).forEach { effect in
            switch effect {
            case .setWindowAlpha(let window, let alpha): opacity[window.id] = (window.creationRank, alpha)
            case .parkWindow(let window, _, _): desktop.managed[window.id, default: ManagedWindow()].isParked = true
            case .unparkWindow(let window, _): desktop.managed[window.id]?.isParked = false
            default: ()
            }
        }
    }
}

private func window(_ id: Int, step: Int = 0) -> WindowSnapshot {
    DesktopFixtures.makeWindow(
        id: WindowSnapshot.ID(rawValue: CGWindowID(id)), pid: pid_t(100 + id), bundleID: "com.example.\(id)", frame: CGRect(x: 100 * id + 10 * step, y: 100, width: 600, height: 500), mruRank: id)
}

private func drag(_ phase: GesturePhase, _ id: Int, at x: Int, kind: DragKind) -> DesktopEvent {
    let source = window(id)
    let origin = CGPoint(x: source.frame.minX + 20, y: 120)
    return source.hover(at: CGPoint(x: origin.x + CGFloat(x), y: origin.y), phase: phase, kind: kind, isModifierDrag: true)
}

private func trigger(_ phase: GesturePhase, at x: Int) -> DesktopEvent {
    let action: RadialInput.Action =
        switch phase {
        case .began: .open(target: window(1))
        case .changed: .move()
        case .ended: .release
        case .cancelled: .cancel
        }
    return .input(.radial(RadialInput(invocation: DesktopFixtures.primaryUUID, action: action, location: CGPoint(x: 400 + x, y: 400))))
}

private func swipe(_ phase: GesturePhase, at x: Int) -> DesktopEvent {
    let transition: TouchRecognizer.Transition =
        switch phase {
        case .began: .began
        case .changed: .changed
        case .ended: .ended(.lifted)
        case .cancelled: .cancelled(.interrupted)
        }
    return DesktopFixtures.swipe(transition, at: CGFloat(x % 100) / 100, time: .milliseconds(x), session: x < 500 ? DesktopFixtures.primaryUUID : DesktopFixtures.secondaryUUID)
}

private func event(_ code: Int, _ value: Int) -> DesktopEvent {
    let id = value % 4 + 1
    return switch code {
    case 0: .execute(command: .place(.half(Direction.allCases[value % 4])))
    case 1: .execute(command: .workspace(.setLayoutMode(mode: LayoutMode.allCases[value % LayoutMode.allCases.count])))
    case 2: .execute(command: .workspace(.switchTo(slot: .init(rawValue: value % 3 + 1))))
    case 3:
        .execute(
            command: .workspace(.moveWindow(workspace: LogicalWorkspaceKey(surface: DesktopFixtures.surface, slot: .init(rawValue: value % 3 + 1)))),
            target: .window(id: .init(rawValue: CGWindowID(id))))
    case 4: .execute(command: .switcher(.open(slot: value % 3 + 1)))
    case 5: .input(.switcher(.acted(value.isMultiple(of: 2) ? .cancel : .commit, from: .panel(UInt64(value % 4)))))
    case 6, 7: trigger(phases[value % 5], at: value % 80)
    case 8, 9: drag(phases[value % 5], id, at: value % 90, kind: value.isMultiple(of: 3) ? .resize(edges: [.right]) : .move)
    case 10: .execute(command: .zones(.edit()))
    case 11: .interactionCancelled
    case 12: .execute(command: .workspace(.editCapture(name: "Desk", id: .init(DesktopFixtures.primaryUUID))))
    case 13: .shutdown
    case 14: swipe(phases[value % 5], at: value)
    case 15, 16: .windowServer(.missionControlChanged(active: value.isMultiple(of: 2)))
    case 17: .windowObserved(window(id, step: value % 20))
    case 18: .windowObserved(window(id).with { window in window.isMinimized = value.isMultiple(of: 3) })
    case 19: .windowServer(.window(CGWindowID(id), .destroyed))
    case 20: .focusObserved(.success(.init(rawValue: CGWindowID(id))))
    case 21: .execute(command: value.isMultiple(of: 2) ? .stash(edge: .left) : .unstash(edge: .left))
    case 22: .windowServer(.application(pid_t(100 + id), isResponsive: !value.isMultiple(of: 2)))
    case 23: .windowServer(.activeSpaceChanged)
    case 24: .execute(command: .tile(.focus(direction: Direction.allCases[value % 4])))
    default: .windowServer(.secureInputChanged(enabled: value.isMultiple(of: 2)))
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DesktopInvariantTests {
    private static let actions = zip(Gen.int(in: 0...25), Gen.int(in: 0...999)).array(of: 0...40)

    private func play(_ actions: [(Int, Int)], checking check: (Screen) -> Void) {
        var policy = DesktopPolicy.standard
        policy.makeDraggedWindowTransparent = true
        var screen = Screen(desktop: DesktopFixtures.makeState(policy: policy))
        screen.perform(.windowsObserved((1...3).map { id in window(id) }))
        screen.perform(.focusObserved(.success(1)))
        actions.forEach { code, value in
            screen.perform(event(code, value))
            check(screen)
        }
    }

    @Test func nothingStandsOverMissionControl() async {
        await propertyCheck(
            input: Self.actions, perform: { actions in play(actions) { screen in expectNoDifference(screen.isMissionControlActive ? screen.desktop.overlays : DesktopOverlays(), DesktopOverlays()) } },
            sourceLocation: #Testing::sourceLocation)
    }

    @Test func aDragLeavesEachWindowAsOpaqueAsItWas() async {
        await propertyCheck(
            input: Self.actions,
            perform: { actions in
                play(actions) { screen in
                    let faded = screen.opacity.filter { id, applied in
                        screen.desktop.windows[id].map { window in window.creationRank == applied.creationRank && window.opacity != applied.alpha } == true
                    }
                    #expect(screen.desktop.interactionMode.is(\.dragging) || faded.isEmpty)
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aWindowTheDesktopShowsIsNotParked() async {
        await propertyCheck(
            input: Self.actions,
            perform: { actions in
                play(actions) { screen in
                    let hidden = screen.desktop.parkedWindows.filter { id in screen.desktop.windows[id].map { window in screen.desktop.isProjectedVisible(window) } == true }
                    expectNoDifference(hidden, [])
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func nothingRefersToAWindowThatIsGone() async {
        await propertyCheck(input: Self.actions, perform: { actions in play(actions) { screen in expectNoDifference(screen.strays, []) } }, sourceLocation: #Testing::sourceLocation)
    }
}
