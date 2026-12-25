internal import CasePathsCore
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
internal import WindowServer

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Screen {
    var desktop: DesktopState
    var opacity: [WindowSnapshot.ID: Float] = [:]
    var isMissionControlActive = false

    mutating func perform(_ event: DesktopEvent) {
        isMissionControlActive = event == .windowServer(.missionControlChanged(active: true)) || isMissionControlActive && event != .windowServer(.missionControlChanged(active: false))
        desktop.reduce(event).forEach { effect in
            switch effect {
            case .setWindowAlpha(let id, let alpha): opacity[id] = alpha
            case .parkWindow(let id, _, _): desktop.layoutParkedWindows.insert(id)
            case .unparkWindow(let id, _): desktop.layoutParkedWindows.remove(id)
            default: ()
            }
        }
    }

    var strays: Set<WindowSnapshot.ID> {
        let layouts = desktop.layoutWorkspaces.values.flatMap { workspace in [workspace.layout] + workspace.undo + workspace.redo }
        let tiled = layouts.flatMap { layout in Set(layout.strip.columns.flatMap(\.members)).union(layout.tiling.states.keys).union(layout.tiling.root?.windowIDs ?? []) }
        let single = desktop.windowMembership.keys.map(\.self) + desktop.layoutParkedWindows + desktop.histories.keys + desktop.cycles.keys + desktop.stash.ids + desktop.pendingStashReveals
        let deferred = desktop.deferredUnstashFrames.keys.map(\.self) + desktop.deferredStashEdges.keys + desktop.zoneTabs.values.flatMap(\.windowIDs) + desktop.scratchpads.values
        let focused = [desktop.focusedWindowID].compactMap(\.self) + desktop.layoutWorkspaces.values.compactMap(\.focused)
        return Set(tiled + single + deferred + focused).subtracting(desktop.windows.keys)
    }
}

private func window(_ id: Int, step: Int = 0) -> WindowSnapshot {
    DesktopFixtures.makeWindow(
        id: WindowSnapshot.ID(rawValue: CGWindowID(id)), pid: pid_t(100 + id), bundleID: "com.example.\(id)", frame: CGRect(x: 100 * id + 10 * step, y: 100, width: 600, height: 500), mruRank: id)
}

private func drag(_ phase: GesturePhase, _ id: Int, at x: Int, kind: DragKind) -> DesktopEvent {
    .input(.dragHover(DragHoverEvent(windowID: WindowSnapshot.ID(rawValue: CGWindowID(id)), cursor: CGPoint(x: 100 * id + 20 + x, y: 120), phase: phase, dragKind: kind, isModifierDrag: true)))
}

private func trigger(_ phase: GesturePhase, at x: Int) -> DesktopEvent {
    .input(.modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: phase, cursorLocation: CGPoint(x: 400 + x, y: 400))))
}

private func swipe(_ phase: GesturePhase, at x: Int) -> DesktopEvent {
    .input(
        .trackpadGesture(
            TrackpadGestureEvent(
                deviceID: 1, kind: .swipe(direction: .left, fingerCount: 3), phase: phase, centroid: CGPoint(x: Double(x % 100) / 100, y: 0.5), timestamp: .milliseconds(x),
                session: .init(id: DesktopFixtures.primaryUUID, senderID: 1, startedAt: .zero))))
}

private let phases: [GesturePhase] = [.began, .changed, .changed, .ended, .cancelled]
private let modes: [LayoutMode] = LayoutMode.allCases

private func event(_ code: Int, _ value: Int) -> DesktopEvent {
    let id = value % 4 + 1
    let surface = ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10)
    return switch code {
    case 0: .execute(command: .snapEdge(edge: DisplayDirection.allCases[value % 4]))
    case 1: .execute(command: .workspace(action: .setLayoutMode(mode: modes[value % modes.count])))
    case 2: .execute(command: .workspace(action: .switchTo(slot: .init(rawValue: value % 3 + 1))))
    case 3:
        .execute(command: .workspace(action: .moveWindow(workspace: LogicalWorkspaceKey(surface: surface, slot: .init(rawValue: value % 3 + 1)))), target: .window(id: .init(rawValue: CGWindowID(id))))
    case 4: .execute(command: .switcherOpen(slot: value % 3 + 1))
    case 5: .switcherInteraction(session: UInt64(value % 4), action: value.isMultiple(of: 2) ? .cancel : .commit)
    case 6, 7: trigger(phases[value % 5], at: value % 80)
    case 8, 9: drag(phases[value % 5], id, at: value % 90, kind: value.isMultiple(of: 3) ? .resize(edges: [.right]) : .move)
    case 10: .execute(command: .editZones)
    case 11: .interactionCancelled
    case 12: .execute(command: .workspace(action: .editCapture(name: "Desk", id: .init(DesktopFixtures.primaryUUID))))
    case 13: .shutdown
    case 14: swipe(phases[value % 5], at: value)
    case 15, 16: .windowServer(.missionControlChanged(active: value.isMultiple(of: 2)))
    case 17: .windowObserved(window(id, step: value % 20))
    case 18: .windowObserved(window(id).with { window in window.isMinimized = value.isMultiple(of: 3) })
    case 19: .windowServer(.window(CGWindowID(id), .destroyed))
    case 20: .focusObserved(.init(rawValue: CGWindowID(id)))
    case 21: .execute(command: value.isMultiple(of: 2) ? .stash(edge: .left) : .unstash(edge: .left))
    case 22: .windowServer(.application(pid_t(100 + id), isResponsive: !value.isMultiple(of: 2)))
    case 23: .windowServer(.activeSpaceChanged)
    case 24: .execute(command: .tileFocus(direction: DisplayDirection.allCases[value % 4]))
    default: .windowServer(.secureInputChanged(enabled: value.isMultiple(of: 2)))
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DesktopInvariantTests {
    private static let actions = zip(Gen.int(in: 0...25), Gen.int(in: 0...999)).array(of: 0...40)

    private func play(_ actions: [(Int, Int)], checking check: (Screen, DesktopEvent) -> Void) {
        var policy = DesktopPolicy.standard
        policy.makeDraggedWindowTransparent = true
        var screen = Screen(desktop: DesktopFixtures.makeState(policy: policy))
        screen.perform(.windowsObserved((1...3).map { id in window(id) }))
        screen.perform(.focusObserved(1))
        actions.forEach { code, value in
            let next = event(code, value)
            screen.perform(next)
            check(screen, next)
        }
    }

    @Test func nothingStandsOverMissionControl() async {
        await propertyCheck(
            input: Self.actions,
            perform: { actions in play(actions) { screen, _ in expectNoDifference(screen.isMissionControlActive ? screen.desktop.overlays : DesktopOverlays(), DesktopOverlays()) } },
            sourceLocation: #Testing::sourceLocation)
    }

    @Test func aDragLeavesEachWindowAsOpaqueAsItWas() async {
        await propertyCheck(
            input: Self.actions,
            perform: { actions in
                play(actions) { screen, _ in
                    let faded = screen.opacity.filter { id, alpha in screen.desktop.windows[id].map { window in window.opacity != alpha } == true }
                    #expect(screen.desktop.interactionMode.is(\.dragging) || faded.isEmpty)
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aWindowTheDesktopShowsIsNotParked() async {
        await propertyCheck(
            input: Self.actions,
            perform: { actions in
                play(actions) { screen, _ in
                    let hidden = screen.desktop.layoutParkedWindows.filter { id in screen.desktop.windows[id].map { window in screen.desktop.isProjectedVisible(window) } == true }
                    expectNoDifference(hidden, [])
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func nothingRefersToAWindowThatIsGone() async {
        await propertyCheck(input: Self.actions, perform: { actions in play(actions) { screen, _ in expectNoDifference(screen.strays, []) } }, sourceLocation: #Testing::sourceLocation)
    }
}
