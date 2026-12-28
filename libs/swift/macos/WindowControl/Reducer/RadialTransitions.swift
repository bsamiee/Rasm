internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Interface
internal import Keyboard
internal import Pointer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [STEERING]

    mutating func steerRadial(_ phase: GesturePhase, at location: CGPoint, movement: CGVector?, modifiers: Set<Modifier>) -> [DesktopEffect] {
        switch phase {
        case .began: beginRadial(at: location)
        case .changed: moveRadial(to: location, by: movement == .zero ? nil : movement)
        case .ended: moveRadial(to: location) + commitRadial(shiftHeld: modifiers.contains(.shift))
        case .cancelled: cancelRadial()
        }
    }

    mutating func steerRadial(_ gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch (gesture.phase, interactionMode) {
        case (.cancelled, _): return cancelRadial()
        case (_, .radial(let radial)):
            let metrics = policy.radialMetrics
            let next =
                switch gesture.kind {
                case .swipe(let direction, _): radial.steering(by: direction.displacement(metrics.swipeStepThreshold), metrics: metrics)
                case .pinch(let scale, _): radial.magnifying(to: scale, maxRings: settings.input.multitouch.maximumPinchRing, metrics: metrics)
                case .rotation: radial
                }
            return showRadial(next) + (gesture.phase == .ended ? commitRadial() : [])
        default: return []
        }
    }

    // --- [LIFECYCLE]

    private mutating func beginRadial(at cursor: CGPoint) -> [DesktopEffect] {
        display(containing: cursor).map { (display: Display) -> [DesktopEffect] in
            let size = settings.overlays.radial.canvasSize(for: policy.radialMetrics, pixelLength: 1 / display.scale)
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
                let progress = managed[window.id, default: ManagedWindow()].cycle
                let (stepped, next) =
                    radial.ringIndex == 0
                    ? (progress.stepping(id, through: steps, transition: .resumeCurrent).progress.stepping(id, through: steps).progress, radial)
                    : (progress, radial.steering(rings: 1, metrics: policy.radialMetrics))
                managed[window.id, default: ManagedWindow()].cycle = stepped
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
        interactionMode = interactionMode.is(\.radial) ? .idle : interactionMode
        return []
    }

    // --- [SELECTION]

    private mutating func showRadial(_ radial: RadialState) -> [DesktopEffect] {
        interactionMode = .radial(radial)
        return []
    }

    func radialOverlay(_ radial: RadialState) -> (panel: DesktopOverlays.Panel?, preview: ZonePreviewSnapshot?) {
        let target = locate(.focused)
        let command = radialCommand(radial)
        let selection = command.map { command in
            let selected = Self.radialStep(command, ring: radial.ringIndex)
            let cycling = Self.radialCycle(selected).flatMap { id, steps in
                target.flatMap { window, _ in managed[window.id, default: ManagedWindow()].cycle.stepping(id, through: steps, transition: .retainCurrent).step }
            }
            return cycling ?? selected
        }
        let preview = target.flatMap { window, display in
            selection.flatMap { command in frame(of: command, for: window, on: display) }.map { rect in
                ZonePreviewSnapshot(
                    displayID: display.id, canvasBounds: display.bounds, zoneRects: [rect], activeIndices: [0], windowFrame: window.frame, windowCornerRadii: window.cornerRadii, displays: displays,
                    cursor: radial.virtualPointer)
            }
        }
        let canAdvance = target != nil && command.flatMap(Self.radialCycle) != nil
        let isHidden = selection == nil && (radial.cancelled || policy.hideOnNoSelection)
        return isHidden ? (nil, nil) : (.radial(radial, selection: selection, canAdvance: canAdvance), preview)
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
        default: nil
        }
    }
}
