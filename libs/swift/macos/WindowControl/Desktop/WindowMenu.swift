internal import CasePaths
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import Keyboard
internal import Pointer
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

struct WindowMenu: Editable, Equatable, Sendable {
    let invocation: UUID
    let target: WindowSnapshot?
    let display: Display
    let commands: [Int: WindowCommand]
    let center: WindowCommand?
    let canvasSize: CGSize?
    var menu: RadialMenuSession<Int>.Tracking
    var modifiers: Set<Modifier>
    var cycles: CycleProgress<String, WindowCommand, UUID>

    var choice: CommandSelection? {
        let selected = menu.selected
        let isLeaf = !menu.isCancelled && selected?.hasSubmenu != true
        let command = menu.isCentered ? center : selected.flatMap { sector in commands[sector.id] }
        return command.flatMap { command in
            let allowed = isLeaf && permits(command)
            return allowed ? CommandSelection(command, shiftHeld: modifiers.contains(.shift), ring: menu.ringIndex, from: cycles) : nil
        }
    }

    func permits(_ command: WindowCommand) -> Bool { target != nil || !command.requiresTargetWindow(shiftHeld: modifiers.contains(.shift)) }

    func advancing() -> Self {
        let current = choice.flatMap { choice in choice.advances ? choice : nil }
        let command = menu.selected.flatMap { selected in commands[selected.id] } ?? center
        let advanced = current.flatMap { current in command.flatMap { command in CommandSelection(command, shiftHeld: modifiers.contains(.shift), cycling: .advance, from: current.progress)?.progress }
        }
        return with { next in
            next.cycles = menu.ringIndex == 0 ? advanced ?? cycles : cycles
            next.menu = current != nil && command != nil && menu.ringIndex > 0 ? menu.steering(rings: 1) : menu
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopPolicy {
    func windowMenu(at origin: CGPoint = .zero, pointer: CGPoint? = nil) -> RadialMenuSession<Int>.Tracking {
        let items: [RadialItem<Int>?] = radialPlacements ?? radialSlotCommands.keys.sorted().map { RadialItem($0) }
        let targeting: RadialMenuStyle.Targeting = items.contains { $0?.hasSubmenu == true } ? .nearest() : .sector
        let style = RadialMenuStyle(metrics: radialMetrics, targeting: targeting, submenu: .sector, commit: radialCommit, parentPreference: 0)
        let positions: (count: Int, index: (Int) -> Int)? = radialPlacements == nil ? (radialSlotCount, { $0 }) : nil
        return .init(items, style: style, origin: origin, pointer: pointer, positions: positions)
    }
}

extension DesktopState {
    mutating func steerRadial(_ input: RadialInput) -> [DesktopEffect] {
        switch (input.action, interactionMode[case: \.radial]) {
        case (.open(let target, _), _): return openRadial(input, on: target.flatMap(current))
        case (let action, var session?) where session.invocation == input.invocation:
            session.modifiers = input.modifiers
            return steer(session, by: action, at: input.location)
        case (_, _): return []
        }
    }

    private mutating func steer(_ session: WindowMenu, by action: RadialInput.Action, at location: CGPoint?) -> [DesktopEffect] {
        var next = session
        let input: RadialMenuSession<Int>.Input
        switch action {
        case .open: return []
        case .move(let movement): input = .move(by: movement)
        case .release: input = .release
        case .click: input = .click
        case .advance: return show(.radial(next.advancing()))
        case .step(let order): input = .step(order == .forward ? 1 : -1)
        case .activate(let id): input = id.map(RadialMenuSession<Int>.Input.activate) ?? .confirm
        case .cancel: input = .cancel
        }
        switch next.menu.receive(input, at: location, where: { id in session.commands[id].map(session.permits) == true }) {
        case .cancelled: return exitInteractionMode()
        case .pending: return show(.radial(next))
        case .selected:
            let recipient = next.target.flatMap(current)
            let accepts = !next.display.isRetired && display(id: next.display.id) == next.display && (next.target == nil || recipient != nil)
            interactionMode = .idle
            return accepts ? next.choice.map { choice in perform(choice, on: recipient) } ?? [] : []
        }
    }

    mutating func steerRadial(_ session: WindowMenu, with gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch gesture.phase {
        case .began, .changed:
            let menu = session.menu
            return show(
                .radial(
                    session.with { next in
                        next.menu =
                            switch gesture.recognized.gesture {
                            case .swipe: GestureBinding(gesture.recognized)?.edge.map { edge in menu.steering(by: edge.displacement(menu.metrics.swipeStepThreshold)) } ?? menu
                            case .pinch: menu.magnifying(to: gesture.recognized.scale, maxSteps: settings.input.multitouch.maximumPinchSteps)
                            case .rotation: menu
                            }
                    }))
        case .ended: return steer(session, by: .activate(nil), at: nil)
        case .cancelled: return exitInteractionMode()
        }
    }

    private mutating func openRadial(_ input: RadialInput, on target: WindowSnapshot?) -> [DesktopEffect] {
        let opened = input.location.flatMap { location in display(containing: location).flatMap { display in display.isRetired ? nil : (location: location, display: display) } }
        return opened.map { location, display in
            let size = radialExtents[display.id]
            let origin = policy.lockRadialMenuToCenter ? display.center : policy.radialMetrics.origin(for: location, in: display.bounds, fitting: size ?? .zero)
            let teardown = exitInteractionMode()
            interactionMode = .radial(
                WindowMenu(
                    invocation: input.invocation, target: target, display: display, commands: policy.radialSlotCommands, center: policy.radialCenterCommand, canvasSize: size,
                    menu: policy.windowMenu(at: origin, pointer: location), modifiers: input.modifiers, cycles: cycles[target?.id, default: .init()]))
            return teardown
        } ?? []
    }

    // --- [OVERLAY]

    func radialOverlay(_ session: WindowMenu) -> (panel: DesktopOverlays.Panel?, preview: ZonePreviewSnapshot?) {
        switch session.choice?.command {
        case .place(let placement):
            let target: WindowSnapshot? = session.target.flatMap(current)
            let preview = target.flatMap { window -> ZonePreviewSnapshot? in
                let display = self.display(for: window)
                let frame = placement == .undo ? managed[window.id]?.history?.undoFrame : display.flatMap { solution(for: placement, window: window, on: $0)?.frame }
                return frame.flatMap { frame in
                    let destination = placement == .undo ? displays.display(holding: frame, preferring: window.displayID) ?? display : display
                    return destination.map { target in
                        ZonePreviewSnapshot(on: target, zoneRects: [frame], activeIndices: [0], window: window).with { snapshot in
                            snapshot.displays = displays
                            snapshot.cursor = session.menu.virtualPointer
                        }
                    }
                }
            }
            return (.radial(session), preview)
        case nil where session.menu.isCancelled || policy.hideOnNoSelection: return (nil, nil)
        case .some, nil: return (.radial(session), nil)
        }
    }
}
