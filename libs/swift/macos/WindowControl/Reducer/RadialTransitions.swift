public import CoreGraphics
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PlacementTransitions {
    // --- [GESTURE]

    public static func beginRadial(at cursor: CGPoint, state: inout DesktopState) -> [DesktopEffect] {
        guard let display = state.display(containing: cursor) else { return [] }
        let origin =
            state.policy.lockRadialMenuToCenter
            ? display.center
            : RadialGeometry.clampedOrigin(cursor, outerRadius: state.policy.radialMetrics.outerRadius, in: display.bounds)
        let radial = RadialState(origin: origin, slotCount: state.policy.radialSlotCount, pointer: cursor)
        let teardown = exitCurrentMode(state: &state)
        state.interactionMode = .radial(radial)
        return teardown + radialPresentation(radial, on: display, state: state)
    }

    public static func updateRadial(
        pointer: CGPoint,
        state: inout DesktopState,
        movement: CGVector? = nil,
    ) -> [DesktopEffect] {
        guard case .radial(let current) = state.interactionMode, let display = state.display(containing: current.origin) else {
            return []
        }
        let (next, _) = RadialGeometry.step(current, pointer: pointer, movement: movement, metrics: state.policy.radialMetrics)
        state.interactionMode = .radial(next)
        return radialPresentation(next, on: display, state: state)
    }

    public static func updateRadialMultitouch(
        delta: CGVector,
        magnification: Double,
        state: inout DesktopState,
        stepCount: UInt = 1,
    ) -> [DesktopEffect] {
        guard case .radial(let current) = state.interactionMode, let display = state.display(containing: current.origin) else {
            return []
        }
        let metrics = state.policy.radialMetrics
        let next = (0..<stepCount).reduce(current) { radial, _ in
            RadialGeometry.stepMultitouch(radial, delta: delta, magnification: magnification, metrics: metrics)
        }
        state.interactionMode = .radial(next)
        return radialPresentation(next, on: display, state: state)
    }

    public static func advanceRadialCycle(state: inout DesktopState) -> [DesktopEffect] {
        guard
            case .radial(let current) = state.interactionMode,
            !current.cancelled,
            let display = state.display(containing: current.origin),
            let window = state.resolveWindow(for: .focused),
            case .cycle(let cycleID, let steps, _) = selectedRadialCommand(for: current, policy: state.policy),
            !steps.isEmpty
        else { return [] }
        switch current.ringIndex {
            case 0:
                _ = stepCycleCommand(cycleID: cycleID, steps: steps, transition: .resumeCurrent, windowID: window.id, state: &state)
                _ = stepCycleCommand(cycleID: cycleID, steps: steps, transition: .advance, windowID: window.id, state: &state)
                return radialPresentation(current, on: display, state: state)
            default:
                let next = RadialGeometry.stepMultitouch(
                    current,
                    delta: .zero,
                    magnification: state.policy.radialMetrics.magnifyStepThreshold,
                    metrics: state.policy.radialMetrics,
                )
                state.interactionMode = .radial(next)
                return radialPresentation(next, on: display, state: state)
        }
    }

    public static func commitRadial(state: inout DesktopState, shiftHeld: Bool = false) -> [DesktopEffect] {
        guard case .radial(let current) = state.interactionMode else { return [] }
        let cleanup = cancelRadial(state: &state)
        guard !current.cancelled, let command = selectedRadialCommand(for: current, policy: state.policy) else { return cleanup }
        let focusedWindowID = state.focusedWindowID
        let chosen: WindowCommand? =
            switch command {
                case .cycle(_, let steps, _) where current.ringIndex > 0 && !steps.isEmpty:
                    steps[current.ringIndex % steps.count]
                case .cycle(let id, let steps, let reverseOnShift) where !(reverseOnShift && shiftHeld):
                    focusedWindowID.flatMap { windowID in
                        stepCycleCommand(cycleID: id, steps: steps, transition: .resumeCurrent, windowID: windowID, state: &state)
                    }
                case .cycle, .place, .custom, .snapEdge, .zone, .zoneSpan, .tileFocus, .tileSwap, .tileMove,
                    .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout, .stripMove, .stripResize,
                    .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel, .switcherMove, .switcherAction,
                    .display, .space, .system, .stash, .unstash, .undo, .initial, .paired:
                    command
            }
        return cleanup + (chosen.map { execute($0, on: .focused, state: &state, shiftHeld: shiftHeld) } ?? [])
    }

    public static func cancelRadial(state: inout DesktopState) -> [DesktopEffect] {
        guard case .radial = state.interactionMode else { return [] }
        state.interactionMode = .idle
        return [.hideRadialMenu, .hideZonePreview]
    }

    // --- [PRESENTATION]

    private static func radialPresentation(_ radial: RadialState, on display: DisplayFrame, state: DesktopState) -> [DesktopEffect] {
        let selection = selectedRadialCommand(for: radial, policy: state.policy)
        guard !radial.cancelled, !state.policy.hideOnNoSelection || selection != nil else {
            return [.hideRadialMenu, .hideZonePreview]
        }
        return [
            .presentRadialMenu(
                state: radial,
                pointer: radial.virtualPointer,
                displayBounds: display.bounds,
                isCenterSelected: radial.currentSlot == nil && selection != nil,
            )
        ] + radialPreviewEffect(for: selection, ringIndex: radial.ringIndex, state: state)
    }

    private static func selectedRadialCommand(for radial: RadialState, policy: DesktopPolicy) -> WindowCommand? {
        switch radial.currentSlot {
            case let slot?: policy.radialSlotCommands[slot]
            case nil: policy.radialCenterCommand
        }
    }

    private static func radialPreviewEffect(for command: WindowCommand?, ringIndex: Int, state: DesktopState) -> [DesktopEffect] {
        guard
            let command,
            let window = state.resolveWindow(for: .focused),
            let display = state.display(for: window),
            let preview = resolvePreviewFrame(for: command, ringIndex: ringIndex, window: window, display: display, state: state)
        else { return [.hideZonePreview] }
        return [
            .presentZonePreview(
                snapshot: ZonePreviewSnapshot(displayID: display.id, canvasBounds: display.bounds, zoneRects: [preview], activeIndices: [0]),
                cursor: nil,
            )
        ]
    }

    private static func resolvePreviewFrame(
        for command: WindowCommand,
        ringIndex: Int,
        window: WindowSnapshot,
        display: DisplayFrame,
        state: DesktopState,
    ) -> CGRect? {
        switch command {
            case .place(let action):
                resolveActionFrame(action, for: window, on: display, in: state)
            case .custom(_, let placement):
                resolveActionFrame(.custom(placement: placement), for: window, on: display, in: state)
            case .snapEdge(let edge):
                resolveActionFrame(.snapRegion(rect: halfRegion(for: edge)), for: window, on: display, in: state)
            case .zone(let index):
                state.zones.layout(for: state.surfaceKey(for: display))?.combinedZonesRect([index], in: display.usableBounds)
            case .zoneSpan(let start, let end):
                zoneSpanFrame(from: start, to: end, on: display, state: state)
            case .cycle(let cycleID, let steps, _):
                cyclePreview(cycleID: cycleID, steps: steps, ringIndex: ringIndex, window: window, display: display, state: state)
            case .undo:
                state.ledger.entries[window.id]?.undoStack.last
            case .initial:
                state.ledger.initialFrame(for: window.id, mappedTo: display)
            case .paired(let primary, _):
                resolvePreviewFrame(for: primary, ringIndex: ringIndex, window: window, display: display, state: state)
            case .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout,
                .stripMove, .stripResize, .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel,
                .switcherMove, .switcherAction, .display, .space, .system, .stash, .unstash:
                nil
        }
    }

    private static func zoneSpanFrame(from start: Int, to end: Int, on display: DisplayFrame, state: DesktopState) -> CGRect? {
        guard let layout = state.zones.layout(for: state.surfaceKey(for: display)) else { return nil }
        let indices = layout.combinedZoneRange(from: start, to: end, in: display.usableBounds)
        return layout.combinedZonesRect(indices, in: display.usableBounds)
    }

    private static func cyclePreview(
        cycleID: String,
        steps: [WindowCommand],
        ringIndex: Int,
        window: WindowSnapshot,
        display: DisplayFrame,
        state: DesktopState,
    ) -> CGRect? {
        guard !steps.isEmpty else { return nil }
        let stepIndex: Int =
            switch (ringIndex > 0, state.cycles.cursors[CycleKey(windowID: window.id, cycleID: cycleID)]) {
                case (true, _): ringIndex % steps.count
                case (false, let cursor?) where steps.indices.contains(cursor.lastKnownIndex): cursor.lastKnownIndex
                case (false, _): 0
            }
        return resolvePreviewFrame(for: steps[stepIndex], ringIndex: 0, window: window, display: display, state: state)
    }
}
