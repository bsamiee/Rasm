internal import Foundation
internal import KeyLayout
internal import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    // --- [EVENTS]

    mutating func reduce(_ event: DesktopEvent) -> [DesktopEffect] {
        switch event {
        case .execute(let command, let target, let shiftHeld): cancelStripSwipe() + execute(command, on: target, shiftHeld: shiftHeld)
        case .input(let input): reduce(input)
        case .windowServer(let serverEvent): observe(serverEvent) + refreshSwitcher()
        case .windowObserved(let snapshot): observe(snapshot) + refreshSwitcher()
        case .focusObserved(let windowID): (exchange(&focusedWindowID, with: windowID) == windowID ? [] : [focusBorder]) + refreshSwitcher()
        case .displaysChanged(let displays, let activeDisplayID, let spacesByDisplay):
            cancelStripSwipe() + updateDisplays(displays, active: activeDisplayID, spaces: spacesByDisplay) + refreshSwitcher()
        case .radialCycleAdvance: advanceRadial()
        case .cooperativeResize(let windowID, let proposedFrame): cooperativeResize(windowID, to: proposedFrame)
        case .switcherOpen(let slot): openSwitcher(slot: slot)
        case .switcherQueryChanged(let query): refreshSwitcher(query: query)
        case .switcherSelect(let windowID): refreshSwitcher(selecting: windowID)
        case .switcherCommit: commitSwitcher()
        case .switcherCancel: cancelSwitcher()
        case .stripCentered(let columnID): cancelStripSwipe() + centerStripColumn(columnID)
        case .zoneQuickSwitch(let hotkey, let displayID): switchZoneLayout(hotkey: hotkey, on: displayID)
        case .zoneAssignLayout(let layout, let surface): assignZoneLayout(layout, to: surface)
        case .zoneEditBegin(let surface): beginZoneEditing(surface)
        case .zoneEditUpdate(let layout, let selectedIndices): updateZoneEditing(layout: layout, selectedIndices: selectedIndices)
        case .zoneEditCommit: commitZoneEditing()
        case .zoneEditCancel: cancelZoneEditing()
        case .zoneCycleTab(let surface, let zoneIndex, let order): cycleZoneTab(on: surface, zone: zoneIndex, order: order)
        case .stashRevealDue(let windowID): revealDueStash(windowID)
        case .workspaceLayoutCapture(let name, let id): captureWorkspaceLayout(named: name, id: id)
        case .workspaceLayoutApply(let id): workspaceLayouts[id].map { layout in applyWorkspaceLayout(layout) } ?? []
        case .workspaceLayoutSave(let layout): saveWorkspaceLayout(layout)
        case .workspaceLayoutDelete(let id): workspaceLayouts.removeValue(forKey: id).map { _ in [DesktopEffect.deleteWorkspaceLayout(id: id)] } ?? []
        case .virtualWorkspaceSwitch(let slot): switchVirtualWorkspace(to: slot)
        case .toggleScratchpad(let name): toggleScratchpad(named: name)
        case .setSpaceLayoutMode(let spaceID, let mode): cancelStripSwipe() + setLayoutMode(mode, for: spaceID)
        case .shutdown: exitInteractionMode() + restoreStashOnShutdown() + [.hideFocusBorder, .hideStripEdgePeeks]
        }
    }

    // --- [INPUT]

    private mutating func reduce(_ input: InputEvent) -> [DesktopEffect] {
        switch (input, interactionMode) {
        case (.hotKey(_, let shortcut, .pressed), _), (.keyChord(let shortcut), _):
            bindings.link(for: shortcut).map { link in cancelStripSwipe() + execute(link.command, on: .focused, shiftHeld: shortcut.modifiers.contains(.shift), sequenceOrigin: link.sequenceOriginID) }
                ?? []
        case (.hotKey, _): []
        case (.modifierTrigger(let trigger), _): steerRadial(trigger.phase, at: trigger.cursorLocation, movement: nil, modifiers: trigger.activeModifiers)
        case (.mouseTrigger(let mouse), .radial) where mouse.buttonNumber == 0 && mouse.phase == .began: advanceRadial()
        case (.mouseTrigger(let mouse), .radial) where mouse.buttonNumber == 0: []
        case (.mouseTrigger(let mouse), _): steerRadial(mouse.phase, at: mouse.location, movement: mouse.delta, modifiers: mouse.modifiers)
        case (.trackpadGesture(let gesture), .radial): steerRadial(gesture)
        case (.trackpadGesture(let gesture), .swiping(let swipe)) where gesture.deviceID == swipe.deviceID: steerStrip(swipe, with: gesture)
        case (.trackpadGesture(let gesture), .idle): performBinding(of: gesture)
        case (.pointerMoved(let location, _), .radial): moveRadial(to: location)
        case (.pointerMoved(let location, let timestamp), .idle), (.pointerMoved(let location, let timestamp), .swiping): hoverStash(at: location, time: timestamp)
        case (.trackpadGesture, .swiping), (.trackpadGesture, .dragging), (.trackpadGesture, .switcher), (.trackpadGesture, .zoneEditing), (.pointerMoved, .dragging), (.pointerMoved, .switcher),
            (.pointerMoved, .zoneEditing):
            []
        case (.dragHover(let hover), _): dragHover(hover)
        }
    }

    private mutating func performBinding(of gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch (gesture.kind, gesture.phase, gesture.kind.binding.flatMap { binding in policy.gestureBindings[binding] }) {
        case (.swipe(.left, _), .began, .stripViewport): beginStripSwipe(gesture, sign: 1)
        case (.swipe(.right, _), .began, .stripViewport): beginStripSwipe(gesture, sign: -1)
        case (_, .ended, .execute(let command)), (_, .ended, .stripViewport(let command?)): execute(command, on: .focused)
        case (_, .began, _), (_, .changed, _), (_, .cancelled, _), (_, .ended, .stripViewport(nil)), (_, .ended, nil): []
        }
    }
}
