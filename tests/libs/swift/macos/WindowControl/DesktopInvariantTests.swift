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
private let windows = (1...4).map { id in
    WindowSnapshot(.init(rawValue: CGWindowID(id)), pid: pid_t(100 + id), bundleID: "com.example.\(id)", frame: CGRect(x: 100 * id, y: 100, width: 600, height: 500), mruRank: id)
}

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Screen {
    var desktop: DesktopState
    var opacity: [WindowSnapshot.ID: (creationRank: Int, alpha: Float)] = [:]
    var isMissionControlActive = false

    var strays: Set<WindowSnapshot.ID> {
        let layouts = desktop.layoutWorkspaces.values.flatMap { workspace in [workspace.layout] + workspace.undo + workspace.redo }
        let tiled = layouts.flatMap { layout in Set(layout.strip.columns.flatMap(\.members)).union(layout.tiling.states.keys).union(layout.tiling.root?.windowIDs ?? []) }
        let held = Array(desktop.managed.keys) + desktop.edgeHidden.ids + desktop.zoneTabs.values.flatMap(\.members)
        let focused = [desktop.focusedWindowID].compactMap(\.self) + desktop.layoutWorkspaces.values.compactMap(\.focused)
        return Set(tiled + held + focused).subtracting(desktop.windows.keys)
    }

    mutating func perform(_ event: DesktopEvent) {
        isMissionControlActive =
            switch event[case: \.windowServer] {
            case .missionControlChanged(let active): active
            case .window, .application, .frontmostApplicationChanged, .activeSpaceChanged, .secureInputChanged, nil: isMissionControlActive
            }
        desktop.reduce(event).forEach { effect in
            switch effect {
            case .setWindowAlpha(let window, let alpha): opacity[window.id] = (window.creationRank, alpha)
            case .hideWindow(let window, _, _): desktop.managed[window.id, default: ManagedWindow()].isHiddenByWorkspace = true
            case .restoreWindow(let window, _): desktop.managed[window.id]?.isHiddenByWorkspace = false
            default: ()
            }
        }
    }
}

private func window(_ value: Int) -> WindowSnapshot { windows[value % windows.count] }

private func drag(_ value: Int) -> DesktopEvent {
    let source = window(value)
    let cursor = CGPoint(x: source.frame.minX + 20 + CGFloat(value % 90), y: 120)
    return source.hover(at: cursor, phase: phases[value % phases.count], kind: value.isMultiple(of: 3) ? .resize(edges: [.right]) : .move, isModifierDrag: true)
}

private func trigger(_ value: Int) -> DesktopEvent {
    let action: RadialInput.Action =
        switch phases[value % phases.count] {
        case .began: .open(target: windows[0])
        case .changed: .move()
        case .ended: .release
        case .cancelled: .cancel
        }
    return .input(.radial(RadialInput(invocation: primaryDisplay.uuid, action: action, location: CGPoint(x: 400 + value % 80, y: 400))))
}

private func swipe(_ value: Int) -> DesktopEvent {
    let transition: TouchRecognizer.Transition =
        switch phases[value % phases.count] {
        case .began: .began
        case .changed: .changed
        case .ended: .ended(.lifted)
        case .cancelled: .cancelled(.interrupted)
        }
    return .swipe(transition, at: CGFloat(value % 100) / 100, time: .milliseconds(value), session: value < 500 ? primaryDisplay.uuid : secondaryDisplay.uuid)
}

private func missionControl(_ value: Int) -> DesktopEvent { .windowServer(.missionControlChanged(active: value.isMultiple(of: 2))) }

private let events: [@Sendable (Int) -> DesktopEvent] = [
    { .execute(command: .place(.half(Direction.allCases[$0 % Direction.allCases.count]))) },
    { .execute(command: .workspace(.setLayoutMode(mode: LayoutMode.allCases[$0 % LayoutMode.allCases.count]))) }, { .execute(command: .workspace(.switchTo(slot: .init(rawValue: $0 % 3 + 1)))) },
    { value in .execute(command: .workspace(.moveWindow(workspace: LogicalWorkspaceKey(surface: primarySurface, slot: .init(rawValue: value % 3 + 1)))), target: .window(id: window(value).id)) },
    { .execute(command: .switcher(.open(slot: $0 % 3 + 1))) }, { .input(.switcher(.acted($0.isMultiple(of: 2) ? .cancel : .commit, from: .panel(UInt64($0 % 4))))) }, trigger, trigger, drag, drag,
    { _ in .execute(command: .zones(.edit())) }, { _ in .interactionCancelled }, { _ in .execute(command: .workspace(.editCapture(name: "Desk", id: .init(primaryDisplay.uuid)))) }, { _ in .shutdown },
    swipe, missionControl, missionControl, { value in .windowsObserved([window(value).with { $0.frame.origin.x += CGFloat(10 * (value % 20)) }]) },
    { value in .windowsObserved([window(value).with { $0.isMinimized = value.isMultiple(of: 3) }]) }, { .windowServer(.window(window($0).id.rawValue, .destroyed)) },
    { .focusObserved(.success(window($0).id)) }, { .execute(command: $0.isMultiple(of: 2) ? .hideAtEdge(edge: .left) : .restoreFromEdge()) },
    { .windowServer(.application(window($0).pid, isResponsive: !$0.isMultiple(of: 2))) }, { _ in .windowServer(.activeSpaceChanged) },
    { .execute(command: .tile(.focus(direction: Direction.allCases[$0 % Direction.allCases.count]))) }, { .windowServer(.secureInputChanged(enabled: $0.isMultiple(of: 2))) }
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DesktopInvariantTests {
    private func play(sourceLocation: SourceLocation = #Testing::sourceLocation, _ inspect: (Screen) -> Void) async {
        var policy = DesktopPolicy.standard
        policy.makeDraggedWindowTransparent = true
        let initial = Screen(desktop: DesktopState([], policy: policy))
        await propertyCheck(
            input: zip(Gen.int(in: 0...(events.count - 1)), Gen.int(in: 0...999)).array(of: 0...40),
            perform: { sequence in
                var screen = initial
                screen.perform(.windowsObserved(Array(windows.prefix(3))))
                screen.perform(.focusObserved(.success(windows[0].id)))
                sequence.forEach { code, value in
                    screen.perform(events[code](value))
                    inspect(screen)
                }
            }, sourceLocation: sourceLocation)
    }

    @Test func nothingStandsOverMissionControl() async { await play { screen in expectNoDifference(screen.isMissionControlActive ? screen.desktop.overlays : DesktopOverlays(), DesktopOverlays()) } }

    @Test func aDragLeavesEachWindowAsOpaqueAsItWas() async {
        await play { screen in
            let faded = screen.opacity.filter { id, applied in screen.desktop.windows[id].map { window in window.creationRank == applied.creationRank && window.opacity != applied.alpha } == true }
            #expect(screen.desktop.interactionMode.is(\.dragging) || faded.isEmpty)
        }
    }

    @Test func aWindowTheDesktopShowsIsNotHiddenByItsWorkspace() async {
        await play { screen in
            let hidden = screen.desktop.workspaceHiddenWindows.filter { id in screen.desktop.windows[id].map { window in screen.desktop.isProjectedVisible(window) } == true }
            expectNoDifference(hidden, [])
        }
    }

    @Test func nothingRefersToAWindowThatIsGone() async { await play { screen in expectNoDifference(screen.strays, []) } }
}
