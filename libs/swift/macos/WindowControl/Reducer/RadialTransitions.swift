internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Interface
internal import Keyboard

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [STEERING]

    mutating func steerRadial(_ phase: InputTriggerPhase, at location: CGPoint, movement: CGVector?, modifiers: Set<Modifier>) -> [DesktopEffect] {
        switch phase {
        case .began: beginRadial(at: location)
        case .changed: moveRadial(to: location, by: movement)
        case .ended: commitRadial(shiftHeld: modifiers.contains(.shift))
        case .cancelled: cancelRadial()
        }
    }

    mutating func steerRadial(_ gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch (gesture.kind, gesture.phase) {
        case (.swipe(let direction, _), .began), (.swipe(let direction, _), .changed): stepRadial(by: direction.displacement(policy.radialMetrics.swipeStepThreshold))
        case (.pinch(let scale, _), .began), (.pinch(let scale, _), .changed):
            interactionMode[case: \.radial].map { (radial: RadialState) in showRadial(radial.magnifying(to: scale, maxRings: settings.input.multitouch.maximumPinchRing, metrics: policy.radialMetrics))
            } ?? []
        case (.rotation, .began), (.rotation, .changed): []
        case (_, .ended): commitRadial()
        case (_, .cancelled): cancelRadial()
        }
    }

    private mutating func stepRadial(by delta: CGVector = .zero, rings: Int = 0) -> [DesktopEffect] {
        interactionMode[case: \.radial].map { radial in showRadial(radial.steering(by: delta, rings: rings, metrics: policy.radialMetrics)) } ?? []
    }

    // --- [LIFECYCLE]

    private mutating func beginRadial(at cursor: CGPoint) -> [DesktopEffect] {
        display(containing: cursor).map { (display: Display) -> [DesktopEffect] in
            let size = settings.overlays.radial.canvasSize(for: policy.radialMetrics, pixelScale: display.scale)
            let origin = policy.lockRadialMenuToCenter ? display.center : policy.radialMetrics.origin(for: cursor, in: display.bounds, fitting: size)
            return exitInteractionMode() + showRadial(RadialState(origin: origin, slotCount: policy.radialSlotCount, pointer: cursor))
        } ?? []
    }

    mutating func moveRadial(to pointer: CGPoint, by movement: CGVector? = nil) -> [DesktopEffect] {
        interactionMode[case: \.radial].map { radial in showRadial(radial.moving(to: pointer, by: movement, metrics: policy.radialMetrics).state) } ?? []
    }

    mutating func advanceRadial() -> [DesktopEffect] {
        switch (interactionMode[case: \.radial], resolveWindow(for: .focused)) {
        case (let radial?, let window?):
            radialCommand(radial).flatMap(Self.radialCycle).map { (id: String, steps: [WindowCommand]) -> [DesktopEffect] in
                let progress = cycles[window.id, default: CycleProgress()]
                let (stepped, next) =
                    radial.ringIndex == 0
                    ? (progress.stepping(id, through: steps, transition: .resumeCurrent).progress.stepping(id, through: steps).progress, radial)
                    : (progress, radial.steering(rings: 1, metrics: policy.radialMetrics))
                cycles[window.id] = stepped
                return showRadial(next)
            } ?? []
        case (nil, _), (_, nil): []
        }
    }

    private mutating func commitRadial(shiftHeld: Bool = false) -> [DesktopEffect] {
        interactionMode[case: \.radial].map { (radial: RadialState) -> [DesktopEffect] in
            let choice = radialCommand(radial).map { command in Self.radialStep(command, ring: radial.ringIndex) }
            return cancelRadial() + (choice.map { command in execute(command, on: .focused, shiftHeld: shiftHeld, cycling: .resumeCurrent) } ?? [])
        } ?? []
    }

    mutating func cancelRadial() -> [DesktopEffect] {
        interactionMode[case: \.radial].map { (_: RadialState) -> [DesktopEffect] in
            interactionMode = .idle
            return [.hideRadialMenu, .hideZonePreview]
        } ?? []
    }

    // --- [SELECTION]

    mutating func showRadial(_ radial: RadialState) -> [DesktopEffect] {
        interactionMode = .radial(radial)
        let target = locate(.focused)
        let command = radialCommand(radial)
        let selection = command.map { command in
            let selected = Self.radialStep(command, ring: radial.ringIndex)
            let cycling = Self.radialCycle(selected).flatMap { id, steps in
                target.flatMap { window, _ in cycles[window.id, default: CycleProgress()].stepping(id, through: steps, transition: .retainCurrent).step }
            }
            return cycling ?? selected
        }
        let preview = target.flatMap { window, display in
            selection.flatMap { command in frame(of: command, for: window, on: display) }.map { rect in
                DesktopEffect.presentZonePreview(
                    snapshot: ZonePreviewSnapshot(
                        displayID: display.id, canvasBounds: display.bounds, zoneRects: [rect], activeIndices: [0], windowFrame: window.frame, windowCornerRadii: window.cornerRadii, displays: displays
                    ), cursor: radial.virtualPointer)
            }
        }
        let canAdvance = target != nil && command.flatMap(Self.radialCycle) != nil
        return selection == nil && (radial.cancelled || policy.hideOnNoSelection)
            ? [.hideRadialMenu, .hideZonePreview] : [.presentRadialMenu(state: radial, selection: selection, canAdvance: canAdvance), preview ?? .hideZonePreview]
    }

    private func radialCommand(_ radial: RadialState) -> WindowCommand? {
        switch radial.currentSlot {
        case _ where radial.cancelled: nil
        case let slot?: policy.radialSlotCommands[slot]
        case nil: policy.radialCenterCommand
        }
    }

    private static func radialStep(_ command: WindowCommand, ring: Int) -> WindowCommand { radialCycle(command).flatMap { cycle in ring > 0 ? cycle.steps[ring % cycle.steps.count] : nil } ?? command }

    private static func radialCycle(_ command: WindowCommand) -> (id: String, steps: [WindowCommand])? {
        switch command {
        case .cycle(let id, let steps, _) where !steps.isEmpty: (id, steps)
        case .cycle, .place, .custom, .snapEdge, .zone, .zoneSpan, .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout, .tileAll, .cascadeAll,
            .stripMove, .stripResize, .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel, .switcherMove, .switcherAction, .switcherOpen, .editZones, .zones, .workspace, .display, .space,
            .system, .stash, .unstash, .undo, .initial, .paired:
            nil
        }
    }
}
