internal import CoreGraphics
internal import Foundation
internal import KeyLayout
internal import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum WindowControlReducer: Sendable {
    // --- [EVENT_ROUTING]

    public static func reduce(
        state: inout DesktopState,
        event: DesktopEvent,
    ) -> [DesktopEffect] {
        switch event {
            case .execute(let command, let target, let shiftHeld):
                cancelStripSwipe(state: &state)
                    + PlacementTransitions.execute(command, on: target, state: &state, shiftHeld: shiftHeld)

            case .input(let inputEvent):
                reduceInput(inputEvent, state: &state)

            case .windowServer(let serverEvent):
                cancelStripSwipe(on: serverEvent, state: &state)
                    + TilingTransitions.handleWindowServerEvent(serverEvent, state: &state)
                    + PlacementTransitions.refreshSwitcher(state: &state)

            case .windowObserved(let snapshot):
                TilingTransitions.handleWindowObserved(snapshot, state: &state)
                    + PlacementTransitions.refreshSwitcher(state: &state)

            case .focusObserved(let windowID):
                observeFocus(windowID, state: &state) + PlacementTransitions.refreshSwitcher(state: &state)

            case .displaysChanged(let displays, let activeDisplayID, let spacesByDisplay):
                cancelStripSwipe(state: &state)
                    + ZoneTransitions.handleDisplaysChanged(
                        displays: displays,
                        activeDisplayID: activeDisplayID,
                        spacesByDisplay: spacesByDisplay,
                        state: &state,
                    )
                    + PlacementTransitions.refreshSwitcher(state: &state)

            case .radialMoved(let pointer):
                PlacementTransitions.updateRadial(pointer: pointer, state: &state)

            case .radialMultitouch(let delta, let magnification):
                PlacementTransitions.updateRadialMultitouch(delta: delta, magnification: magnification, state: &state)

            case .radialCycleAdvance:
                PlacementTransitions.advanceRadialCycle(state: &state)

            case .radialCommit:
                PlacementTransitions.commitRadial(state: &state)

            case .radialCancel:
                PlacementTransitions.cancelRadial(state: &state)

            case .dragUpdated(let dragEvent, let modifiers):
                cancelStripSwipe(state: &state) + PlacementTransitions.handleDragHover(dragEvent, modifiers: modifiers, state: &state)

            case .cooperativeResize(let windowID, let proposedFrame):
                PlacementTransitions.applyCooperativeResize(windowID: windowID, proposedFrame: proposedFrame, state: &state)

            case .switcherOpen(let slot):
                cancelStripSwipe(state: &state) + PlacementTransitions.openSwitcher(slot: slot, state: &state)

            case .switcherQueryChanged(let query):
                PlacementTransitions.updateSwitcherQuery(query, state: &state)

            case .switcherSelect(let windowID):
                PlacementTransitions.selectSwitcherWindow(windowID, state: &state)

            case .switcherCommit:
                PlacementTransitions.commitSwitcher(state: &state)

            case .switcherCancel:
                PlacementTransitions.cancelSwitcher(state: &state)

            case .stripCentered(let columnID):
                cancelStripSwipe(state: &state) + centerStripColumn(columnID, state: &state)

            case .zoneQuickSwitch(let hotkey, let displayID):
                ZoneTransitions.quickSwitchLayout(hotkey: hotkey, displayID: displayID, state: &state)

            case .zoneAssignLayout(let layout, let surface):
                ZoneTransitions.assignLayout(layout, to: surface, state: &state)

            case .zoneEditBegin(let surface):
                cancelStripSwipe(state: &state) + ZoneTransitions.beginEditing(surface: surface, state: &state)

            case .zoneEditUpdate(let layout, let selectedIndices):
                ZoneTransitions.updateEditing(layout: layout, selectedIndices: selectedIndices, state: &state)

            case .zoneEditCommit:
                ZoneTransitions.commitEditing(state: &state)

            case .zoneEditCancel:
                ZoneTransitions.cancelEditing(state: &state)

            case .zoneCycleTab(let surface, let zoneIndex, let forward):
                ZoneTransitions.cycleZoneTab(surface: surface, zoneIndex: zoneIndex, forward: forward, state: &state)

            case .stashHover(let cursor, let timestamp):
                StashTransitions.handleHover(cursor: cursor, at: timestamp, state: &state)

            case .stashRevealDue(let windowID):
                StashTransitions.revealDue(windowID: windowID, state: &state)

            case .stashDrop(let windowID, let ontoWindowID):
                StashTransitions.handleDrop(windowID: windowID, ontoWindowID: ontoWindowID, state: &state)

            case .applicationActivated(let pid, let bundleID):
                StashTransitions.handleApplicationActivated(pid: pid, bundleID: bundleID, state: &state)

            case .workspaceLayoutCapture(let name, let id):
                WorkspaceTransitions.captureCurrentDesktop(name: name, state: &state, id: id)

            case .workspaceLayoutApply(let id):
                WorkspaceTransitions.applyLayout(id: id, state: &state)

            case .workspaceLayoutSave(let layout):
                WorkspaceTransitions.saveLayout(layout, state: &state)

            case .workspaceLayoutDelete(let id):
                WorkspaceTransitions.deleteLayout(id: id, state: &state)

            case .virtualWorkspaceSwitch(let slot):
                TilingTransitions.switchVirtualWorkspace(to: slot, state: &state)

            case .toggleScratchpad(let name):
                TilingTransitions.toggleScratchpad(named: name, state: &state)

            case .setSpaceLayoutMode(let spaceID, let mode):
                cancelStripSwipe(state: &state) + TilingTransitions.setLayoutMode(mode, for: spaceID, state: &state)

            case .shutdown:
                cancelStripSwipe(state: &state)
                    + PlacementTransitions.exitCurrentMode(state: &state)
                    + StashTransitions.restoreAllOnShutdown(state: &state)
                    + [.hideFocusBorder, .hideStripEdgePeeks]
        }
    }

    private static func observeFocus(_ windowID: CGWindowID?, state: inout DesktopState) -> [DesktopEffect] {
        guard state.focusedWindowID != windowID else { return [] }
        state.focusedWindowID = windowID
        return [state.focusedBorderOrHideEffect]
    }

    // --- [INPUT_ROUTING]

    private static func reduceInput(_ input: InputEvent, state: inout DesktopState) -> [DesktopEffect] {
        switch input {
            case .hotKey(_, let event) where event.kind == .pressed:
                executeBinding(for: event.shortcut, state: &state)
            case .hotKey:
                []
            case .keyChord(let shortcut):
                executeBinding(for: shortcut, state: &state)

            case .modifierTrigger(let trigger):
                switch trigger.phase {
                    case .began:
                        cancelStripSwipe(state: &state) + PlacementTransitions.beginRadial(at: trigger.cursorLocation, state: &state)
                    case .changed:
                        PlacementTransitions.updateRadial(pointer: trigger.cursorLocation, state: &state)
                    case .ended:
                        PlacementTransitions.commitRadial(state: &state, shiftHeld: trigger.activeModifiers.contains(.shift))
                    case .cancelled:
                        PlacementTransitions.cancelRadial(state: &state)
                }

            case .mouseTrigger(let mouse):
                switch (state.interactionMode, mouse.buttonNumber, mouse.phase) {
                    case (.radial, 0, .began):
                        PlacementTransitions.advanceRadialCycle(state: &state)
                    case (.radial, 0, .changed), (.radial, 0, .ended), (.radial, 0, .cancelled):
                        []
                    case (_, _, .began):
                        cancelStripSwipe(state: &state) + PlacementTransitions.beginRadial(at: mouse.location, state: &state)
                    case (_, _, .changed):
                        PlacementTransitions.updateRadial(pointer: mouse.location, state: &state, movement: mouse.delta)
                    case (_, _, .ended):
                        PlacementTransitions.commitRadial(state: &state, shiftHeld: mouse.modifiers.contains(.shift))
                    case (_, _, .cancelled):
                        PlacementTransitions.cancelRadial(state: &state)
                }

            case .trackpadGesture(let gesture):
                reduceTrackpadGesture(gesture, state: &state)

            case .pointerMoved(let location, let timestamp):
                switch state.interactionMode {
                    case .radial:
                        PlacementTransitions.updateRadial(pointer: location, state: &state)
                    case .idle:
                        StashTransitions.handleHover(cursor: location, at: timestamp, state: &state)
                    case .dragging, .switcher, .zoneEditing:
                        []
                }

            case .dragHover(let hover):
                cancelStripSwipe(state: &state) + PlacementTransitions.handleDragHover(hover, modifiers: hover.modifiers, state: &state)

            case .secureInputChanged(let enabled):
                enabled ? cancelStripSwipe(state: &state) + PlacementTransitions.exitCurrentMode(state: &state) : []
        }
    }

    private static func executeBinding(for shortcut: SystemShortcut, state: inout DesktopState) -> [DesktopEffect] {
        guard let link = state.bindings.link(for: shortcut) else { return [] }
        return cancelStripSwipe(state: &state)
            + PlacementTransitions.execute(
                link.command,
                on: .focused,
                state: &state,
                shiftHeld: shortcut.modifiers.contains(.shift),
                sequenceOriginID: link.sequenceOriginID?.uuidString,
            )
    }

    private static func reduceTrackpadGesture(
        _ gesture: TrackpadGestureEvent,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        switch (state.interactionMode, gesture.kind, gesture.phase) {
            case (.radial, .swipe(let direction, _), .began), (.radial, .swipe(let direction, _), .changed):
                let step = state.policy.radialMetrics.swipeStepThreshold
                let delta: CGVector =
                    switch direction {
                        case .left: CGVector(dx: -step, dy: 0)
                        case .right: CGVector(dx: step, dy: 0)
                        case .up: CGVector(dx: 0, dy: -step)
                        case .down: CGVector(dx: 0, dy: step)
                    }
                return PlacementTransitions.updateRadialMultitouch(delta: delta, magnification: 0, state: &state)

            case (.radial, .pinch, .began), (.radial, .pinch, .changed):
                guard gesture.pinchSteps != 0 else { return [] }
                return PlacementTransitions.updateRadialMultitouch(
                    delta: .zero,
                    magnification: Double(gesture.pinchSteps.signum()) * state.policy.radialMetrics.magnifyStepThreshold,
                    state: &state,
                    stepCount: gesture.pinchSteps.magnitude,
                )

            case (.radial, _, .ended):
                return PlacementTransitions.commitRadial(state: &state)

            case (.radial, _, .cancelled):
                return PlacementTransitions.cancelRadial(state: &state)

            case (.radial, .rotation, .began), (.radial, .rotation, .changed):
                return []

            case (.idle, _, _):
                return routeIdleGesture(gesture, state: &state)

            case (.dragging, _, _), (.switcher, _, _), (.zoneEditing, _, _):
                return []
        }
    }

    private static func routeIdleGesture(_ gesture: TrackpadGestureEvent, state: inout DesktopState) -> [DesktopEffect] {
        if let swipe = state.stripSwipe {
            guard swipe.deviceID == gesture.deviceID else { return [] }
            switch gesture.kind {
                case .swipe(.left, _), .swipe(.right, _):
                    return updateStripSwipe(gesture, swipe: swipe, state: &state)
                case .pinch, .rotation, .swipe(.up, _), .swipe(.down, _):
                    return cancelStripSwipe(state: &state)
            }
        }

        guard
            let binding = GestureBinding(gesture.kind),
            let action = state.policy.gestureBindings[binding]
        else { return [] }
        switch (action, gesture.phase) {
            case (.stripViewport, .began):
                return beginStripSwipe(gesture, state: &state)
            case (.execute(let command), .ended), (.stripViewport(let command?), .ended):
                return PlacementTransitions.execute(command, on: .focused, state: &state)
            case (.execute, _), (.stripViewport, _):
                return []
        }
    }

    // --- [STRIP_GESTURES]

    private static func beginStripSwipe(_ gesture: TrackpadGestureEvent, state: inout DesktopState) -> [DesktopEffect] {
        guard
            let spaceID = state.activeSpaceID,
            state.layoutMode(for: spaceID) == .strip,
            let strip = state.stripWorkspaces[spaceID],
            !strip.columns.isEmpty,
            let display = state.activeDisplay
        else { return [] }
        let sign: Double =
            switch gesture.kind {
                case .swipe(.left, _): 1
                case .swipe(.right, _): -1
                case .swipe(.up, _), .swipe(.down, _), .pinch, .rotation: 0
            }
        guard sign != 0 else { return [] }
        let width = display.paddedBounds(using: state.policy.padding).width
        state.stripSwipe = StripSwipeState(
            deviceID: gesture.deviceID,
            spaceID: spaceID,
            initialViewport: strip.viewport,
            originCentroid: gesture.centroid,
            latestCentroid: gesture.centroid,
            velocity: sign * gesture.velocity * width,
        )
        return []
    }

    private static func updateStripSwipe(
        _ gesture: TrackpadGestureEvent,
        swipe: StripSwipeState,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard
            state.activeSpaceID == swipe.spaceID,
            state.layoutMode(for: swipe.spaceID) == .strip,
            let strip = state.stripWorkspaces[swipe.spaceID],
            !strip.columns.isEmpty,
            let display = state.activeDisplay
        else { return cancelStripSwipe(state: &state) }

        let width = display.paddedBounds(using: state.policy.padding).width
        let gap = state.policy.padding.windowGap
        switch gesture.phase {
            case .began:
                return []
            case .changed:
                let dx = swipe.latestCentroid.x - gesture.centroid.x
                let dy = swipe.latestCentroid.y - gesture.centroid.y
                let distance = hypot(dx, dy)
                let velocity = distance > 0 ? gesture.velocity * width * dx / distance : 0
                let proposed = swipe.initialViewport.viewOffset + (swipe.originCentroid.x - gesture.centroid.x) * width
                let upper = strip.focusingColumn(strip.columns.count - 1, viewportWidth: width, gap: gap, alignment: .leading).viewport.viewOffset
                let offset = StripOverscroll.rubberBand(offset: proposed, within: 0...upper, policy: state.policy.stripDynamics)
                state.stripSwipe?.latestCentroid = gesture.centroid
                state.stripSwipe?.velocity = velocity
                state.stripWorkspaces[swipe.spaceID] = StripWorkspace(
                    columns: strip.columns,
                    viewport: ViewportState(activeColumnIndex: strip.viewport.activeColumnIndex, viewOffset: offset),
                    axisSolveRevision: strip.axisSolveRevision,
                )
                return TilingTransitions.reconcileSpace(swipe.spaceID, state: &state)
            case .ended:
                state.stripSwipe = nil
                let snap = strip.momentumPlan(
                    velocity: swipe.velocity,
                    viewportWidth: width,
                    gap: gap,
                    decelerationRate: state.policy.stripDynamics.decelerationRate,
                ).snap
                state.stripWorkspaces[swipe.spaceID] = StripWorkspace(
                    columns: strip.columns,
                    viewport: ViewportState(
                        activeColumnIndex: snap.targetColumnIndex,
                        viewOffset: snap.targetOffset,
                        transition: .spring(target: snap.targetOffset, initialVelocity: swipe.velocity),
                    ),
                    axisSolveRevision: strip.axisSolveRevision,
                )
                return reconcileAndFocusStripColumn(in: swipe.spaceID, state: &state)
            case .cancelled:
                return cancelStripSwipe(state: &state)
        }
    }

    private static func cancelStripSwipe(state: inout DesktopState) -> [DesktopEffect] {
        guard let swipe = state.stripSwipe.take(), let strip = state.stripWorkspaces[swipe.spaceID] else { return [] }
        let index = min(swipe.initialViewport.activeColumnIndex, max(0, strip.columns.count - 1))
        state.stripWorkspaces[swipe.spaceID] = StripWorkspace(
            columns: strip.columns,
            viewport: ViewportState(activeColumnIndex: index, viewOffset: swipe.initialViewport.viewOffset),
            axisSolveRevision: strip.axisSolveRevision,
        )
        return state.activeSpaceByDisplay.values.contains(swipe.spaceID) ? TilingTransitions.reconcileSpace(swipe.spaceID, state: &state) : []
    }

    private static func cancelStripSwipe(on event: WindowServerEvent, state: inout DesktopState) -> [DesktopEffect] {
        switch event {
            case .activeSpaceChanged, .missionControlChanged(active: true), .secureInputChanged(enabled: true):
                cancelStripSwipe(state: &state)
            case .windowDestroyed, .windowMoved, .windowResized, .windowReordered, .windowCreated, .windowShown, .windowHidden,
                .windowTitleChanged, .windowAddedToSpace, .windowRemovedFromSpace, .missionControlChanged(active: false),
                .frontmostApplicationChanged, .applicationUnresponsive, .applicationResponsive, .secureInputChanged(enabled: false):
                []
        }
    }

    private static func centerStripColumn(_ columnID: UUID, state: inout DesktopState) -> [DesktopEffect] {
        guard
            let (spaceID, strip) = state.stripWorkspaces.first(where: { _, strip in strip.columns.contains { column in column.id == columnID } }),
            state.layoutMode(for: spaceID) == .strip,
            let index = strip.columns.firstIndex(where: { column in column.id == columnID }),
            let display = state.displays.first(where: { display in state.activeSpaceByDisplay[display.uuid] == spaceID })
        else { return [] }
        let width = display.paddedBounds(using: state.policy.padding).width
        state.stripWorkspaces[spaceID] = strip.focusingColumn(index, viewportWidth: width, gap: state.policy.padding.windowGap, alignment: .center)
        return reconcileAndFocusStripColumn(in: spaceID, state: &state)
    }

    private static func reconcileAndFocusStripColumn(in spaceID: UInt64, state: inout DesktopState) -> [DesktopEffect] {
        let effects = TilingTransitions.reconcileSpace(spaceID, state: &state)
        guard
            let strip = state.stripWorkspaces[spaceID],
            strip.columns.indices.contains(strip.viewport.activeColumnIndex)
        else { return effects }
        let column = strip.columns[strip.viewport.activeColumnIndex]
        guard
            column.members.indices.contains(column.activeMemberIndex),
            let window = state.windows[column.members[column.activeMemberIndex]]
        else { return effects }
        return effects + PlacementTransitions.focusWindow(window, state: &state)
    }
}
