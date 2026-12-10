public import CoreGraphics
public import DesktopInput
public import KeyLayout
internal import WindowHUD
public import WindowLayout
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum FrameHistoryPolicy: Sendable {
    case record
    case skip
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum PlacementTransitions: Sendable {
    // --- [COMMAND_EXECUTION]

    public static func execute(
        _ command: WindowCommand,
        on target: WindowTarget,
        state: inout DesktopState,
        shiftHeld: Bool = false,
        sequenceOriginID: String? = nil,
    ) -> [DesktopEffect] {
        switch command {
            case .place(let action):
                applyWindowAction(action, to: target, state: &state)

            case .custom(_, let placement):
                applyWindowAction(.custom(placement: placement), to: target, state: &state)

            case .snapEdge(let edge):
                applyWindowAction(.snapRegion(rect: halfRegion(for: edge)), to: target, state: &state)

            case .cycle(let cycleID, let steps, let reverseOnShift):
                applyCycle(
                    cycleID: cycleID,
                    steps: steps,
                    reverseOnShift: reverseOnShift,
                    shiftHeld: shiftHeld,
                    sequenceOriginID: sequenceOriginID,
                    target: target,
                    state: &state,
                )

            case .zone(let index):
                ZoneTransitions.snapWindow(target: target, zoneIndices: [index], state: &state)

            case .zoneSpan(let start, let end):
                ZoneTransitions.snapWindowRange(target: target, start: start, end: end, state: &state)

            case .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout,
                .stripMove, .stripResize, .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel:
                TilingTransitions.execute(command, target: target, state: &state)

            case .switcherMove(let direction):
                stepSwitcher(direction: direction, state: &state)

            case .switcherAction(let inlineAction):
                applySwitcherInlineAction(inlineAction, state: &state)

            case .display(let selector):
                moveWindowToDisplay(selector: selector, target: target, state: &state)

            case .space(let selector):
                switchSpace(selector: selector)

            case .system(let systemCommand):
                performSystemCommand(systemCommand, target: target, state: &state)

            case .stash(let edge):
                StashTransitions.stash(target: target, edge: edge, state: &state)

            case .unstash(let edge):
                StashTransitions.unstash(edge: edge, state: &state)

            case .undo:
                undoWindowFrame(target: target, state: &state)

            case .initial:
                restoreInitialFrame(target: target, state: &state)

            case .paired(let primary, let opposite):
                execute(
                    shiftHeld ? opposite : primary,
                    on: target,
                    state: &state,
                    shiftHeld: false,
                    sequenceOriginID: sequenceOriginID,
                )
        }
    }

    // --- [SINGLE_WINDOW_ACTIONS]

    public static func applyWindowAction(
        _ action: WindowAction,
        to target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard
            let window = state.resolveWindow(for: target),
            let display = state.display(for: window),
            let frame = resolveActionFrame(action, for: window, on: display, in: state)
        else { return [] }

        return commitWindowFrame(
            frame,
            for: window,
            display: display,
            lane: .ordinary,
            state: &state,
        )
    }

    public static func applyGridTileAll(
        in spaceID: SpaceID,
        state: inout DesktopState,
        columns: Int? = nil,
    ) -> [DesktopEffect] {
        guard let display = state.activeDisplay else { return [] }
        let entries = tileEntries(in: spaceID, state: state)
        let bounds = display.paddedBounds(using: state.policy.padding)
        let solved = GridTileSolver.tileAll(entries, in: bounds, columns: columns, gap: state.policy.padding.windowGap)
        return commitBatchFrames(solved, display: display, history: .record, state: &state)
    }

    public static func applyCascadeAll(
        in spaceID: SpaceID,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let display = state.activeDisplay else { return [] }
        let entries = tileEntries(in: spaceID, state: state)
        let bounds = display.paddedBounds(using: state.policy.padding)
        let solved = GridTileSolver.cascadeAll(entries, in: bounds)
        return commitBatchFrames(solved, display: display, history: .record, state: &state)
    }

    public static func applyCooperativeResize(
        windowID: CGWindowID,
        proposedFrame: CGRect,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let anchor = state.windows[windowID], let display = state.display(for: anchor) else {
            return []
        }
        let siblingWindows = state.windows.values.filter { window in
            window.spaceID == anchor.spaceID && window.displayID == display.id && !window.isMinimized && !window.isHidden
        }
        let frames = Dictionary(uniqueKeysWithValues: siblingWindows.map { window in (window.id, window.frame) })
        let bounds = display.paddedBounds(using: state.policy.padding)
        let solved = CooperativeResizeSolver.resize(
            anchorID: windowID,
            to: proposedFrame,
            among: frames,
            in: bounds,
            tolerance: state.policy.cooperativeResizeTolerance,
            minSize: state.policy.minimumWindowSize,
        )
        return commitBatchFrames(solved, display: display, history: .record, state: &state)
    }

    // --- [RADIAL_MODE]

    public static func beginRadial(at cursor: CGPoint, state: inout DesktopState) -> [DesktopEffect] {
        guard let display = state.display(containing: cursor) else { return [] }
        let origin = RadialGeometry.clampedOrigin(cursor, outerRadius: state.policy.radialMetrics.outerRadius, in: display.bounds)
        let radial = RadialState(origin: origin, slotCount: state.policy.radialSlotCount)
        let teardown = exitCurrentMode(state: &state)
        state.interactionMode = .radial(radial)
        return teardown
            + [.presentRadialMenu(state: radial, pointer: cursor, displayBounds: display.bounds, isCenterSelected: true)]
            + radialPreviewEffect(for: state.policy.radialCenterCommand, ringIndex: 0, state: state)
    }

    public static func updateRadial(pointer: CGPoint, state: inout DesktopState) -> [DesktopEffect] {
        guard case .radial(let current) = state.interactionMode, let display = state.display(containing: current.origin) else {
            return []
        }
        let (next, outcome) = RadialGeometry.step(current, pointer: pointer, metrics: state.policy.radialMetrics)
        state.interactionMode = .radial(next)
        let isCenter = outcome == .center
        let previewEffect: [DesktopEffect] =
            switch outcome {
                case .slot(let index, let ring):
                    radialPreviewEffect(for: state.policy.radialSlotCommands[index], ringIndex: ring, state: state)
                case .center:
                    radialPreviewEffect(for: state.policy.radialCenterCommand, ringIndex: 0, state: state)
                case .resumeCurrent:
                    radialPreviewEffect(for: selectedRadialCommand(for: next, policy: state.policy), ringIndex: next.ringIndex, state: state)
                case .cancelled:
                    [.hideZonePreview]
            }
        return [.presentRadialMenu(state: next, pointer: pointer, displayBounds: display.bounds, isCenterSelected: isCenter)] + previewEffect
    }

    public static func updateRadialMultitouch(
        delta: CGVector,
        magnification: Double,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard case .radial(let current) = state.interactionMode, let display = state.display(containing: current.origin) else {
            return []
        }
        let next = RadialGeometry.stepMultitouch(
            current,
            delta: delta,
            magnification: magnification,
            metrics: state.policy.radialMetrics,
        )
        state.interactionMode = .radial(next)
        let pointer = CGPoint(x: next.origin.x + delta.dx, y: next.origin.y + delta.dy)
        let previewEffect: [DesktopEffect] =
            next.cancelled
            ? [.hideZonePreview]
            : radialPreviewEffect(for: selectedRadialCommand(for: next, policy: state.policy), ringIndex: next.ringIndex, state: state)
        return [.presentRadialMenu(state: next, pointer: pointer, displayBounds: display.bounds, isCenterSelected: next.currentSlot == nil)]
            + previewEffect
    }

    public static func advanceRadialCycle(state: inout DesktopState) -> [DesktopEffect] {
        guard
            case .radial(let current) = state.interactionMode,
            !current.cancelled,
            let window = state.resolveWindow(for: .focused),
            case .cycle(let cycleID, let steps, _) = selectedRadialCommand(for: current, policy: state.policy),
            let selectedStep = stepCycleCommand(
                cycleID: cycleID,
                steps: steps,
                transition: .advance,
                sequenceOriginID: nil,
                windowID: window.id,
                state: &state,
            )
        else { return [] }
        return radialPreviewEffect(for: selectedStep, ringIndex: 0, state: state)
    }

    public static func commitRadial(state: inout DesktopState, shiftHeld: Bool = false) -> [DesktopEffect] {
        guard case .radial(let current) = state.interactionMode else { return [] }
        state.interactionMode = .idle
        let hideEffects: [DesktopEffect] = [.hideRadialMenu, .hideZonePreview]
        guard !current.cancelled, let selectedCommand = selectedRadialCommand(for: current, policy: state.policy) else {
            return hideEffects
        }
        let commandToExecute: WindowCommand =
            if case .cycle(_, let steps, _) = selectedCommand, current.ringIndex > 0, !steps.isEmpty {
                steps[current.ringIndex % steps.count]
            } else {
                selectedCommand
            }
        return hideEffects + execute(commandToExecute, on: .focused, state: &state, shiftHeld: shiftHeld)
    }

    public static func cancelRadial(state: inout DesktopState) -> [DesktopEffect] {
        guard case .radial = state.interactionMode else { return [] }
        state.interactionMode = .idle
        return [.hideRadialMenu, .hideZonePreview]
    }

    // --- [DRAG_MODE]

    public static func handleDragHover(
        _ event: DragHoverEvent,
        modifiers: Set<Modifier>,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        switch event.phase {
            case .began:
                beginDrag(event, modifiers: modifiers, state: &state)
            case .changed:
                updateDrag(event, modifiers: modifiers, state: &state)
            case .ended:
                commitDrag(event, modifiers: modifiers, state: &state)
            case .cancelled:
                cancelDrag(state: &state)
        }
    }

    // --- [SWITCHER_MODE]

    public static func openSwitcher(slot: Int, state: inout DesktopState) -> [DesktopEffect] {
        let profile =
            state.policy.switcherProfiles.first { item in item.slot == slot }
            ?? state.policy.switcherProfiles[0]
        let resolved = resolveSwitcher(profile: profile, query: "", selectedID: state.focusedWindowID, state: state)
        let teardown: [DesktopEffect] =
            state.interactionMode.kind == .switcher ? [] : exitCurrentMode(state: &state)
        state.interactionMode = .switcher(resolved)
        return teardown + [.presentSwitcher(resolved)]
    }

    public static func updateSwitcherQuery(_ query: String, state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher(let current) = state.interactionMode else { return [] }
        let updated = resolveSwitcher(profile: current.profile, query: query, selectedID: current.selectedCandidate?.id, state: state)
        state.interactionMode = .switcher(updated)
        return [.presentSwitcher(updated)]
    }

    public static func selectSwitcherWindow(_ windowID: CGWindowID, state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher(let current) = state.interactionMode else { return [] }
        let updated = resolveSwitcher(profile: current.profile, query: current.query, selectedID: windowID, state: state)
        state.interactionMode = .switcher(updated)
        return [.presentSwitcher(updated)]
    }

    public static func stepSwitcher(direction: SwitcherNavigation, state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher(let current) = state.interactionMode else {
            return openSwitcher(slot: 1, state: &state)
        }
        let updated = current.navigating(direction, columns: state.policy.switcherColumns)
        state.interactionMode = .switcher(updated)
        return [.presentSwitcher(updated)]
    }

    public static func applySwitcherInlineAction(
        _ action: SwitcherInlineAction,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard
            case .switcher(let current) = state.interactionMode,
            let candidate = current.selectedCandidate,
            let window = state.windows[candidate.id]
        else { return [] }
        let systemCommand: SystemWindowCommand =
            switch action {
                case .close: .close
                case .toggleMinimize: .minimize
                case .toggleFullscreen: .fullscreen
                case .hideApp: .hide
                case .quitApp: .quit
            }
        return [.performSystemCommand(windowID: window.id, pid: window.pid, bundleID: window.bundleID, command: systemCommand)]
    }

    public static func commitSwitcher(state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher(let current) = state.interactionMode else { return [] }
        state.interactionMode = .idle
        guard let candidate = current.selectedCandidate, let window = state.windows[candidate.id] else {
            return [.hideSwitcher]
        }
        return [.hideSwitcher] + focusWindow(window, state: &state)
    }

    public static func cancelSwitcher(state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher = state.interactionMode else { return [] }
        state.interactionMode = .idle
        return [.hideSwitcher]
    }

    // --- [SHARED_HELPERS]

    static func commitWindowFrame(
        _ frame: CGRect,
        for window: WindowSnapshot,
        display: DisplayFrame,
        lane: WriteLane,
        state: inout DesktopState,
        spaceID: SpaceID? = nil,
    ) -> [DesktopEffect] {
        state.ledger = state.ledger.recording(frame, previousFrame: window.frame, for: window.id, in: display)
        state.windows[window.id] = window.updating(frame: frame, displayID: display.id, spaceID: spaceID)
        let request = FrameWriteRequest(windowID: window.id, pid: window.pid, targetFrame: frame, lane: lane)
        return [.writeFrames([request])] + state.focusBorderEffects(affecting: [window.id])
    }

    static func commitBatchFrames(
        _ frames: [CGWindowID: CGRect],
        display: DisplayFrame,
        history: FrameHistoryPolicy,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let requests: [FrameWriteRequest] = frames.keys.sorted().compactMap { id in
            guard let frame = frames[id], let window = state.windows[id] else { return nil }
            if history == .record {
                state.ledger = state.ledger.recording(frame, previousFrame: window.frame, for: id, in: display)
            }
            state.windows[id] = window.updating(frame: frame, displayID: display.id)
            return FrameWriteRequest(windowID: id, pid: window.pid, targetFrame: frame, lane: .ordinary)
        }
        let borderEffect = state.focusBorderEffects(affecting: Set(frames.keys))
        return (requests.isEmpty ? [] : [.writeFrames(requests)]) + borderEffect
    }

    static func focusWindow(_ window: WindowSnapshot, state: inout DesktopState) -> [DesktopEffect] {
        let previousPID = state.focusedWindowID.flatMap { id in state.windows[id]?.pid }
        let sameAppHandoff = previousPID == window.pid && state.focusedWindowID != window.id
        state.focusedWindowID = window.id
        state.nextMRURank += 1
        state.windows[window.id] = window.updating(mruRank: -state.nextMRURank)
        let warpEffect: [DesktopEffect] =
            state.policy.cursorFollowFocus
            ? [.warpCursor(CGPoint(x: window.frame.midX, y: window.frame.midY))]
            : []
        return [.focusWindow(windowID: window.id, pid: window.pid, sameAppHandoff: sameAppHandoff)] + state.focusedBorderEffects + warpEffect
    }

    static func exitCurrentMode(state: inout DesktopState) -> [DesktopEffect] {
        let previous = state.interactionMode
        state.interactionMode = .idle
        return switch previous {
            case .idle:
                []
            case .radial:
                [.hideRadialMenu, .hideZonePreview]
            case .dragging(let session):
                restoreDragOpacityEffects(for: session, state: state) + [.hideZonePreview]
            case .switcher:
                [.hideSwitcher]
            case .zoneEditing:
                [.hideZoneEditor]
        }
    }

    // --- [PRIVATE_TRANSITIONS]

    private static func tileEntries(in spaceID: SpaceID, state: DesktopState) -> [TileEntry<CGWindowID>] {
        state.orderedWindows
            .filter { window in window.spaceID == spaceID && !window.isMinimized && !window.isHidden }
            .map { window in TileEntry(id: window.id, currentFrame: window.frame, minSize: state.policy.minimumWindowSize) }
    }

    private static func populateFillObstaclesIfEmpty(
        _ action: WindowAction,
        for window: WindowSnapshot,
        on display: DisplayFrame,
        in state: DesktopState,
    ) -> WindowAction {
        guard case .fill(let avoiding) = action, avoiding.isEmpty else { return action }
        let obstacles = state.orderedWindows
            .filter { candidate in
                candidate.id != window.id
                    && candidate.spaceID == window.spaceID
                    && candidate.displayID == display.id
                    && !candidate.isMinimized
                    && !candidate.isHidden
                    && state.stash.entries[candidate.id] == nil
            }
            .map(\.frame)
        return .fill(avoiding: obstacles)
    }

    private static func selectedRadialCommand(for radial: RadialState, policy: DesktopPolicy) -> WindowCommand? {
        switch radial.currentSlot {
            case let slot?: policy.radialSlotCommands[slot]
            case nil: policy.radialCenterCommand
        }
    }

    private static func resolveActionFrame(
        _ action: WindowAction,
        for window: WindowSnapshot,
        on display: DisplayFrame,
        in state: DesktopState,
    ) -> CGRect? {
        let resolvedAction = populateFillObstaclesIfEmpty(action, for: window, on: display, in: state)
        let entry = state.ledger.entries[window.id]
        return WindowPlacement.resolve(
            resolvedAction,
            in: display.paddedBounds(using: state.policy.padding),
            currentFrame: window.frame,
            initialFrame: entry?.initialFrame,
            lastAppliedFrame: entry?.lastAppliedFrame,
            padding: state.placementPadding,
            minimumSize: state.policy.minimumWindowSize,
        )?.frame
    }

    private static func resolveSwitcher(
        profile: SwitcherProfile,
        query: String,
        selectedID: CGWindowID?,
        state: DesktopState,
    ) -> SwitcherState<CGWindowID> {
        let focused = state.focusedWindowID.flatMap { id in state.windows[id] }
        return SwitcherState.resolve(
            profile: profile,
            candidates: state.switcherCandidates,
            activeAppBundleID: focused?.bundleID,
            activeSpaceID: state.activeSpaceID,
            activeDisplayID: state.activeDisplayID,
            query: query,
            selectedID: selectedID,
        )
    }

    private static func stepCycleCommand(
        cycleID: String,
        steps: [WindowCommand],
        transition: CycleTransition,
        sequenceOriginID: String?,
        windowID: CGWindowID,
        state: inout DesktopState,
    ) -> WindowCommand? {
        guard !steps.isEmpty else { return nil }
        let actionIDs = steps.indices.map { index in "\(cycleID)#\(index)" }
        let stepped = state.cycles.stepping(
            key: CycleKey(windowID: windowID, cycleID: cycleID),
            actionIDs: actionIDs,
            transition: transition,
            sequenceOriginActionID: sequenceOriginID,
        )
        state.cycles = stepped.store
        guard let selectedIndex = stepped.selectedIndex, steps.indices.contains(selectedIndex) else {
            return nil
        }
        return steps[selectedIndex]
    }

    private static func applyCycle(
        cycleID: String,
        steps: [WindowCommand],
        reverseOnShift: Bool,
        shiftHeld: Bool,
        sequenceOriginID: String?,
        target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard
            let window = state.resolveWindow(for: target),
            let selectedStep = stepCycleCommand(
                cycleID: cycleID,
                steps: steps,
                transition: reverseOnShift && shiftHeld ? .reverse : .advance,
                sequenceOriginID: sequenceOriginID,
                windowID: window.id,
                state: &state,
            )
        else { return [] }
        return execute(selectedStep, on: .window(id: window.id), state: &state, shiftHeld: false)
    }

    private static func moveWindowToDisplay(
        selector: DisplaySelector,
        target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target), let current = state.display(for: window) else {
            return []
        }
        let zOrdered = DisplayFrame.zOrdered(state.displays.filter(\.isUsable))
        guard !zOrdered.isEmpty else { return [] }
        let destination: DisplayFrame? =
            switch selector {
                case .next:
                    zOrdered.firstIndex(where: { display in display.id == current.id })
                        .map { idx in zOrdered[(idx + 1) % zOrdered.count] }
                case .previous:
                    zOrdered.firstIndex(where: { display in display.id == current.id })
                        .map { idx in zOrdered[(idx - 1 + zOrdered.count) % zOrdered.count] }
                case .direction(let direction):
                    DisplayFrame.directionalTarget(from: current.id, direction: direction, in: state.displays)
                case .index(let slot):
                    (1...zOrdered.count).contains(slot) ? zOrdered[slot - 1] : nil
            }
        guard let destination, destination.id != current.id else { return [] }
        state.ledger = state.ledger.retargetingScreen(for: window.id, to: destination)
        let sourceBounds = current.paddedBounds(using: state.policy.padding)
        let targetBounds = destination.paddedBounds(using: state.policy.padding)
        guard
            let resolved = WindowPlacement.resolve(
                .proportional(from: sourceBounds, to: targetBounds),
                in: targetBounds,
                currentFrame: window.frame,
                padding: state.placementPadding,
                minimumSize: state.policy.minimumWindowSize,
            )
        else { return [] }
        let destinationSpace = state.activeSpaceByDisplay[destination.uuid]
        return commitWindowFrame(resolved.frame, for: window, display: destination, lane: .ordinary, state: &state, spaceID: destinationSpace)
    }

    private static func switchSpace(selector: SpaceSelector) -> [DesktopEffect] {
        let target: NativeSpaceTarget =
            switch selector {
                case .next: .next
                case .previous: .previous
                case .index(let slot): .space(slot)
            }
        return [.switchNativeSpace(target)]
    }

    private static func performSystemCommand(
        _ command: SystemWindowCommand,
        target: WindowTarget,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target) else { return [] }
        switch command {
            case .minimizeOthers:
                return state.orderedWindows
                    .filter { candidate in
                        candidate.id != window.id
                            && candidate.spaceID == window.spaceID
                            && !candidate.isMinimized
                            && !candidate.isHidden
                    }
                    .map { candidate in
                        .performSystemCommand(windowID: candidate.id, pid: candidate.pid, bundleID: candidate.bundleID, command: .minimize)
                    }
            case .fullscreen, .hide, .minimize, .close, .quit:
                return [.performSystemCommand(windowID: window.id, pid: window.pid, bundleID: window.bundleID, command: command)]
        }
    }

    private static func undoWindowFrame(target: WindowTarget, state: inout DesktopState) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target), let currentDisplay = state.display(for: window) else {
            return []
        }
        let stepped = state.ledger.undo(for: window.id)
        state.ledger = stepped.ledger
        guard let frame = stepped.frame else { return [] }
        let targetDisplay = DisplayFrame.greatestOverlap(for: frame, in: state.displays) ?? currentDisplay
        state.windows[window.id] = window.updating(frame: frame, displayID: targetDisplay.id)
        return [.writeFrames([FrameWriteRequest(windowID: window.id, pid: window.pid, targetFrame: frame, lane: .ordinary)])]
            + state.focusBorderEffects(affecting: [window.id])
    }

    private static func restoreInitialFrame(target: WindowTarget, state: inout DesktopState) -> [DesktopEffect] {
        guard
            let window = state.resolveWindow(for: target),
            let display = state.display(for: window),
            let initial = state.ledger.initialFrame(for: window.id, mappedTo: display)
        else { return [] }
        return commitWindowFrame(initial, for: window, display: display, lane: .ordinary, state: &state)
    }

    private static func beginDrag(
        _ event: DragHoverEvent,
        modifiers: Set<Modifier>,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let windowID = event.windowID ?? state.focusedWindowID, let window = state.windows[windowID] else {
            return []
        }
        let teardown = exitCurrentMode(state: &state)
        let restoredFrame: CGRect? =
            state.policy.restoreWindowFrameOnDrag
            ? state.display(for: window).flatMap { display in state.ledger.initialFrame(for: windowID, mappedTo: display) }
            : nil
        let restoreEffects: [DesktopEffect] =
            restoredFrame.map { frame in
                let verticalGrabOffset = min(max(0, event.cursor.y - window.frame.minY), frame.height)
                let centered = CGRect(
                    x: event.cursor.x - frame.width * 0.5,
                    y: event.cursor.y - verticalGrabOffset,
                    width: frame.width,
                    height: frame.height,
                )
                state.windows[windowID] = window.updating(frame: centered)
                return [.writeFrames([FrameWriteRequest(windowID: windowID, pid: window.pid, targetFrame: centered, lane: .ordinary)])]
            } ?? []
        let alphaEffects: [DesktopEffect] =
            state.policy.makeDraggedWindowTransparent
            ? [.setWindowAlpha(windowID: windowID, alpha: state.policy.dragOpacity)]
            : []
        let cursorDisplay = state.display(containing: event.cursor)
        let resolvedZone = resolveDragZonePreview(
            event: event,
            modifiers: modifiers,
            anchorZoneIndex: nil,
            anchorDisplayID: nil,
            state: state,
        )
        let session = DragSession(
            windowID: windowID,
            originFrame: window.frame,
            currentCursor: event.cursor,
            velocity: event.velocity,
            activeDisplayID: event.snapPreview?.displayID ?? cursorDisplay?.id ?? window.displayID,
            snapPreview: event.snapPreview,
            zonePreview: resolvedZone,
            anchorZoneIndex: resolvedZone?.zoneIndices.first,
            anchorDisplayID: resolvedZone != nil ? cursorDisplay?.id : nil,
            dropZone: event.dropZone,
            isTransparent: state.policy.makeDraggedWindowTransparent,
            restoredOnDragStart: restoredFrame != nil,
        )
        state.interactionMode = .dragging(session)
        let previewEffects = dragPreviewEffects(zonePreview: resolvedZone, snapPreview: event.snapPreview, cursor: event.cursor, state: state)
        return teardown + restoreEffects + alphaEffects + previewEffects
    }

    private static func updateDrag(
        _ event: DragHoverEvent,
        modifiers: Set<Modifier>,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard case .dragging(let current) = state.interactionMode else {
            return beginDrag(event, modifiers: modifiers, state: &state)
        }
        let hoveredStash = StashTransitions.hoveredStashedWindow(at: event.cursor, state: state)
        let stashTransitionEffects: [DesktopEffect] =
            switch (current.hoveredStashWindowID, hoveredStash) {
                case (let previous?, let next?) where previous == next:
                    []
                case (let previous?, let next?):
                    StashTransitions.hideWindow(previous, state: &state) + StashTransitions.revealWindow(next, state: &state)
                case (let previous?, nil):
                    StashTransitions.hideWindow(previous, state: &state)
                case (nil, let next?):
                    StashTransitions.revealWindow(next, state: &state)
                case (nil, nil):
                    []
            }
        let cursorDisplay = state.display(containing: event.cursor)
        let resolvedZone = resolveDragZonePreview(
            event: event,
            modifiers: modifiers,
            anchorZoneIndex: current.anchorZoneIndex,
            anchorDisplayID: current.anchorDisplayID,
            state: state,
        )
        let nextAnchorIndex = current.anchorZoneIndex ?? resolvedZone?.zoneIndices.first
        let nextAnchorDisplay = current.anchorDisplayID ?? (resolvedZone != nil ? cursorDisplay?.id : nil)
        let updated = DragSession(
            windowID: current.windowID,
            originFrame: current.originFrame,
            currentCursor: event.cursor,
            velocity: event.velocity,
            dragKind: current.dragKind,
            activeDisplayID: event.snapPreview?.displayID ?? cursorDisplay?.id ?? current.activeDisplayID,
            snapPreview: event.snapPreview,
            zonePreview: resolvedZone,
            anchorZoneIndex: nextAnchorIndex,
            anchorDisplayID: nextAnchorDisplay,
            dropZone: event.dropZone,
            isTransparent: current.isTransparent,
            restoredOnDragStart: current.restoredOnDragStart,
            hoveredStashWindowID: hoveredStash,
        )
        state.interactionMode = .dragging(updated)
        return stashTransitionEffects + dragPreviewEffects(zonePreview: resolvedZone, snapPreview: event.snapPreview, cursor: event.cursor, state: state)
    }

    private static func commitDrag(
        _ event: DragHoverEvent,
        modifiers: Set<Modifier>,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard case .dragging(let session) = state.interactionMode else { return [] }
        state.interactionMode = .idle
        let cleanup: [DesktopEffect] = restoreDragOpacityEffects(for: session, state: state) + [.hideZonePreview]
        guard let window = state.windows[session.windowID] else { return cleanup }

        let resolvedZone =
            resolveDragZonePreview(
                event: event,
                modifiers: modifiers,
                anchorZoneIndex: session.anchorZoneIndex,
                anchorDisplayID: session.anchorDisplayID,
                state: state,
            ) ?? session.zonePreview
        let resolvedSnap = event.snapPreview ?? session.snapPreview
        let resolvedDrop = event.dropZone ?? session.dropZone

        let commitEffects: [DesktopEffect] =
            switch (session.hoveredStashWindowID, resolvedZone, resolvedSnap, resolvedDrop) {
                case (let stashedID?, _, _, _):
                    StashTransitions.handleDrop(windowID: window.id, ontoWindowID: stashedID, state: &state)
                case (nil, let zonePreview?, _, _):
                    ZoneTransitions.commitZonePreview(zonePreview, for: window, state: &state)
                case (nil, nil, let snapPreview?, _):
                    (state.display(id: snapPreview.displayID) ?? state.display(for: window)).map { display in
                        commitWindowFrame(snapPreview.previewFrame, for: window, display: display, lane: .ordinary, state: &state)
                    } ?? []
                case (nil, nil, nil, let dropZone?):
                    TilingTransitions.applyDropZone(dropZone, draggedWindowID: window.id, cursor: event.cursor, state: &state)
                case (nil, nil, nil, nil):
                    []
            }
        return cleanup + commitEffects
    }

    private static func cancelDrag(state: inout DesktopState) -> [DesktopEffect] {
        guard case .dragging(let session) = state.interactionMode else { return [] }
        state.interactionMode = .idle
        let hideStashEffects: [DesktopEffect] =
            session.hoveredStashWindowID.map { stashedID in StashTransitions.hideWindow(stashedID, state: &state) } ?? []
        return restoreDragOpacityEffects(for: session, state: state) + hideStashEffects + [.hideZonePreview]
    }

    private static func restoreDragOpacityEffects(for session: DragSession, state: DesktopState) -> [DesktopEffect] {
        guard session.isTransparent else { return [] }
        let restoredAlpha = state.windows[session.windowID]?.opacity ?? 1
        return [.setWindowAlpha(windowID: session.windowID, alpha: restoredAlpha)]
    }

    private static func resolveDragZonePreview(
        event: DragHoverEvent,
        modifiers: Set<Modifier>,
        anchorZoneIndex: Int?,
        anchorDisplayID: DisplayID?,
        state: DesktopState,
    ) -> ZonePreview? {
        let wantsSpan = modifiers.contains(.shift) || modifiers.contains(.control)
        if let provided = event.zonePreview, !wantsSpan || provided.zoneIndices.count > 1 {
            return provided
        }
        guard
            wantsSpan || event.zonePreview != nil,
            let display = state.display(containing: event.cursor),
            let layout = state.zones.layout(for: state.surfaceKey(for: display)),
            let hoveredIndex = event.zonePreview?.zoneIndices.last ?? layout.selectZone(at: event.cursor, in: display.usableBounds)
        else {
            return event.zonePreview
        }
        if wantsSpan, let anchor = anchorZoneIndex,
            let anchorDisplayID, anchorDisplayID != display.id,
            let anchorDisplay = state.display(id: anchorDisplayID),
            let anchorLayout = state.zones.layout(for: state.surfaceKey(for: anchorDisplay)),
            let spannedFrame = ZoneLayout.combinedZonesRect(
                across: [
                    (layout: anchorLayout, bounds: anchorDisplay.usableBounds, indices: [anchor]),
                    (layout: layout, bounds: display.usableBounds, indices: [hoveredIndex]),
                ]
            )
        {
            return ZonePreview(layoutID: layout.id, zoneIndices: [anchor, hoveredIndex], frame: spannedFrame)
        }
        let spanRange =
            wantsSpan
            ? anchorZoneIndex.map { anchor in layout.combinedZoneRange(from: anchor, to: hoveredIndex, in: display.usableBounds) } ?? []
            : []
        let targetIndices = spanRange.isEmpty ? [hoveredIndex] : spanRange
        return layout.combinedZonesRect(targetIndices, in: display.usableBounds).map { frame in
            ZonePreview(layoutID: layout.id, zoneIndices: targetIndices, frame: frame)
        } ?? event.zonePreview
    }

    private static func dragPreviewEffects(
        zonePreview: ZonePreview?,
        snapPreview: EdgeSnapState<DisplayID>?,
        cursor: CGPoint,
        state: DesktopState,
    ) -> [DesktopEffect] {
        switch (zonePreview, snapPreview) {
            case (let preview?, _):
                guard let display = DisplayFrame.greatestOverlap(for: preview.frame, in: state.displays) ?? state.display(containing: cursor) else {
                    return [.hideZonePreview]
                }
                let layout = state.zones.layouts[preview.layoutID]
                let allRects = layout?.resolvedZoneRects(in: display.usableBounds) ?? [preview.frame]
                let indices = Set(preview.zoneIndices)
                let spansMonitors = !display.bounds.contains(preview.frame)
                let canvasBounds = spansMonitors ? display.bounds.union(preview.frame) : display.bounds
                let rects = spansMonitors ? [preview.frame] : allRects
                let active: Set<Int> = spansMonitors ? [0] : indices
                let snapshot = ZonePreviewSnapshot(
                    displayID: display.id,
                    canvasBounds: canvasBounds,
                    zoneRects: rects,
                    activeIndices: active,
                    spannedIndices: indices.count > 1 ? active : [],
                )
                return [.presentZonePreview(snapshot: snapshot, cursor: cursor)]
            case (nil, let snap?):
                guard let display = state.display(id: snap.displayID) ?? state.activeDisplay else {
                    return [.hideZonePreview]
                }
                let snapshot = ZonePreviewSnapshot(
                    displayID: display.id,
                    canvasBounds: display.bounds,
                    zoneRects: [snap.previewFrame],
                    activeIndices: [0],
                )
                return [.presentZonePreview(snapshot: snapshot, cursor: cursor)]
            case (nil, nil):
                return [.hideZonePreview]
        }
    }

    private static func radialPreviewEffect(
        for command: WindowCommand?,
        ringIndex: Int,
        state: DesktopState,
    ) -> [DesktopEffect] {
        guard
            let command,
            let window = state.resolveWindow(for: .focused),
            let display = state.display(for: window),
            let previewFrame = resolvePreviewFrame(for: command, ringIndex: ringIndex, window: window, display: display, state: state)
        else {
            return [.hideZonePreview]
        }
        let snapshot = ZonePreviewSnapshot(
            displayID: display.id,
            canvasBounds: display.bounds,
            zoneRects: [previewFrame],
            activeIndices: [0],
        )
        return [.presentZonePreview(snapshot: snapshot, cursor: nil)]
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
                return resolveActionFrame(action, for: window, on: display, in: state)
            case .custom(_, let placement):
                return resolveActionFrame(.custom(placement: placement), for: window, on: display, in: state)
            case .snapEdge(let edge):
                return resolveActionFrame(.snapRegion(rect: halfRegion(for: edge)), for: window, on: display, in: state)
            case .zone(let index):
                return state.zones.layout(for: state.surfaceKey(for: display))?.combinedZonesRect([index], in: display.usableBounds)
            case .zoneSpan(let start, let end):
                let layout = state.zones.layout(for: state.surfaceKey(for: display))
                let indices = layout?.combinedZoneRange(from: start, to: end, in: display.usableBounds) ?? []
                return layout?.combinedZonesRect(indices, in: display.usableBounds)
            case .cycle(let cycleID, let steps, _):
                guard !steps.isEmpty else { return nil }
                let stepIndex: Int =
                    switch (ringIndex > 0, state.cycles.cursors[CycleKey(windowID: window.id, cycleID: cycleID)]) {
                        case (true, _):
                            ringIndex % steps.count
                        case (false, let cursor?) where steps.indices.contains(cursor.lastKnownIndex):
                            cursor.lastKnownIndex
                        case (false, _):
                            0
                    }
                return resolvePreviewFrame(for: steps[stepIndex], ringIndex: 0, window: window, display: display, state: state)
            case .undo:
                return state.ledger.entries[window.id]?.undoStack.last
            case .initial:
                return state.ledger.initialFrame(for: window.id, mappedTo: display)
            case .paired(let primary, _):
                return resolvePreviewFrame(for: primary, ringIndex: ringIndex, window: window, display: display, state: state)
            case .tileFocus, .tileSwap, .tileMove, .tilePromote, .tileToggleFloat, .tileBalance, .tileFlatten, .tileLayout,
                .stripMove, .stripResize, .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel,
                .switcherMove, .switcherAction, .display, .space, .system, .stash, .unstash:
                return nil
        }
    }

    private static func halfRegion(for edge: LayoutEdge) -> CGRect {
        switch edge {
            case .minX: WindowPlacement.leftHalf
            case .maxX: WindowPlacement.rightHalf
            case .minY: WindowPlacement.topHalf
            case .maxY: WindowPlacement.bottomHalf
        }
    }
}
