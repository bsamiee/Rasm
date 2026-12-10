internal import CoreGraphics
internal import DesktopInput
internal import Foundation
internal import KeyLayout
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum WindowControlReducer: Sendable {
    public static func reduce(
        state: inout DesktopState,
        event: DesktopEvent,
    ) -> [DesktopEffect] {
        switch event {
            case .execute(let command, let target, let shiftHeld):
                PlacementTransitions.execute(command, on: target, state: &state, shiftHeld: shiftHeld)

            case .input(let inputEvent):
                reduceInput(inputEvent, state: &state)

            case .windowServer(let serverEvent):
                TilingTransitions.handleWindowServerEvent(serverEvent, state: &state)

            case .windowObserved(let snapshot):
                TilingTransitions.handleWindowObserved(snapshot, state: &state)

            case .displaysChanged(let displays, let activeDisplayID, let spacesByDisplay):
                ZoneTransitions.handleDisplaysChanged(
                    displays: displays,
                    activeDisplayID: activeDisplayID,
                    spacesByDisplay: spacesByDisplay,
                    state: &state,
                )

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
                PlacementTransitions.handleDragHover(dragEvent, modifiers: modifiers, state: &state)

            case .cooperativeResize(let windowID, let proposedFrame):
                PlacementTransitions.applyCooperativeResize(windowID: windowID, proposedFrame: proposedFrame, state: &state)

            case .switcherOpen(let slot):
                PlacementTransitions.openSwitcher(slot: slot, state: &state)

            case .switcherQueryChanged(let query):
                PlacementTransitions.updateSwitcherQuery(query, state: &state)

            case .switcherSelect(let windowID):
                PlacementTransitions.selectSwitcherWindow(windowID, state: &state)

            case .switcherCommit:
                PlacementTransitions.commitSwitcher(state: &state)

            case .switcherCancel:
                PlacementTransitions.cancelSwitcher(state: &state)

            case .zoneQuickSwitch(let hotkey, let displayID):
                ZoneTransitions.quickSwitchLayout(hotkey: hotkey, displayID: displayID, state: &state)

            case .zoneAssignLayout(let layout, let surface):
                ZoneTransitions.assignLayout(layout, to: surface, state: &state)

            case .zoneEditBegin(let surface):
                ZoneTransitions.beginEditing(surface: surface, state: &state)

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
                TilingTransitions.setLayoutMode(mode, for: spaceID, state: &state)

            case .shutdown:
                PlacementTransitions.exitCurrentMode(state: &state)
                    + StashTransitions.restoreAllOnShutdown(state: &state)
                    + [.hideFocusBorder, .hideStripEdgePeeks]
        }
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
                        PlacementTransitions.beginRadial(at: trigger.cursorLocation, state: &state)
                    case .changed:
                        PlacementTransitions.updateRadial(pointer: trigger.cursorLocation, state: &state)
                    case .ended:
                        PlacementTransitions.commitRadial(state: &state, shiftHeld: trigger.activeModifiers.contains(.shift))
                    case .cancelled:
                        PlacementTransitions.cancelRadial(state: &state)
                }

            case .mouseTrigger(let mouse):
                switch (state.interactionMode.kind, mouse.buttonNumber, mouse.phase) {
                    case (.radial, 0, .began):
                        PlacementTransitions.advanceRadialCycle(state: &state)
                    case (.radial, 0, .changed), (.radial, 0, .ended), (.radial, 0, .cancelled):
                        []
                    case (_, _, .began):
                        PlacementTransitions.beginRadial(at: mouse.location, state: &state)
                    case (_, _, .changed):
                        PlacementTransitions.updateRadial(pointer: mouse.location, state: &state)
                    case (_, _, .ended):
                        PlacementTransitions.commitRadial(state: &state, shiftHeld: mouse.modifiers.contains(.shift))
                    case (_, _, .cancelled):
                        PlacementTransitions.cancelRadial(state: &state)
                }

            case .trackpadGesture(let gesture):
                reduceTrackpadGesture(gesture, state: &state)

            case .dragHover(let hover):
                PlacementTransitions.handleDragHover(hover, modifiers: [], state: &state)

            case .secureInputChanged(let enabled):
                enabled ? PlacementTransitions.exitCurrentMode(state: &state) : []
        }
    }

    private static func executeBinding(for shortcut: SystemShortcut, state: inout DesktopState) -> [DesktopEffect] {
        guard let link = state.bindings.link(for: shortcut) else { return [] }
        return PlacementTransitions.execute(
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
        switch (state.interactionMode.kind, gesture.kind, gesture.phase) {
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

            case (.radial, .pinch(let scale, _), .began), (.radial, .pinch(let scale, _), .changed):
                return PlacementTransitions.updateRadialMultitouch(delta: .zero, magnification: scale - 1, state: &state)

            case (.radial, _, .ended):
                return PlacementTransitions.commitRadial(state: &state)

            case (.radial, _, .cancelled):
                return PlacementTransitions.cancelRadial(state: &state)

            case (.radial, .rotation, .began), (.radial, .rotation, .changed):
                return []

            case (.idle, .swipe(let direction, let fingers), .ended) where fingers >= 3:
                return TilingTransitions.execute(.tileFocus(direction: direction), target: .focused, state: &state)

            case (.idle, _, _), (.dragging, _, _), (.switcher, _, _), (.zoneEditing, _, _):
                return []
        }
    }
}
