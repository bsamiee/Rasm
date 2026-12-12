internal import CasePathsCore
internal import Desktop
internal import Foundation
internal import Keyboard
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    // --- [EVENTS]

    mutating func reduce(_ event: DesktopEvent) -> [DesktopEffect] {
        switch event {
        case .execute(let command, let target, let shiftHeld): cancelStripSwipe() + execute(command, on: target, shiftHeld: shiftHeld)
        case .input(let input): reduce(input)
        case .windowServer(let serverEvent): observe(serverEvent) + refreshSwitcher()
        case .windowObserved(let snapshot, let confirmed): observe(snapshot, nativeMembershipConfirmed: confirmed) + refreshSwitcher()
        case .applicationsObserved(let applications): (exchange(&self.applications, with: applications) == applications ? [] : refreshSwitcher())
        case .keyboardLayoutChanged: (interactionMode[case: \.switcher]?.input.hold == nil ? [] : cancelSwitcher()) + [.reconcileHotKeys]
        case .frontmostChanged(let pid): exchange(&frontmostPID, with: pid) == pid ? [] : refreshSwitcher()
        case .focusObserved(let windowID): observeFocus(windowID) + refreshSwitcher()
        case .displaysChanged(let displays, let activeDisplayID, let spacesByDisplay):
            cancelStripSwipe() + updateDisplays(displays, active: activeDisplayID, spaces: spacesByDisplay) + refreshSwitcher()
        case .radialCycleAdvance: advanceRadial()
        case .cooperativeResize(let windowID, let proposedFrame): cooperativeResize(windowID, to: proposedFrame)
        case .switcherInteraction(let session, let action): switcherInteraction(action, in: session)
        case .stripMotionTick(let key, let motion, let elapsed): advanceStripMotion(for: key, expected: motion, elapsed: elapsed)
        case .stripCentered(let key, let columnID): isWorkspaceVisible(key) ? cancelStripSwipe() + centerStripColumn(columnID, in: key) : []
        case .workspaceSelected(let key): activateWorkspace(key)
        case .tabSelected(let key, let member): selectTab(member, in: key)
        case .zoneEditUpdate(let layout, let selectedIndices): updateZoneEditing(layout: layout, selectedIndices: selectedIndices)
        case .zoneEditCommit: commitZoneEditing()
        case .zoneEditCancel: cancelZoneEditing()
        case .workspaceCaptureCancel: cancelWorkspaceCapture()
        case .stashRevealDue(let windowID): revealDueStash(windowID)
        case .shutdown: exitInteractionMode() + restoreStashOnShutdown() + [.hideFocusBorder, .hideWorkspaceNavigation]
        }
    }

    // --- [INPUT]

    private mutating func reduce(_ input: InputEvent) -> [DesktopEffect] {
        switch (input, interactionMode) {
        case (.hotKey(let id, let shortcut, .pressed), _):
            bindings.link(for: shortcut).flatMap { link in link.id == id ? link : nil }.map { link in
                switch link.command {
                case .switcherOpen where !shortcut.modifiers.isEmpty: []
                case .switcherMove where interactionMode[case: \.switcher]?.input.hold != nil, .switcherAction where interactionMode[case: \.switcher]?.input.hold != nil: []
                default: executeKey(link)
                }
            } ?? []
        case (.hotKey(let id, let shortcut, .cancelled), .switcher(let current)): current.input.hold?.bindingID == id && current.input.hold?.shortcut == shortcut ? cancelSwitcher() : []
        case (.hotKey, _): []
        case (.keyChord(let shortcut), _): bindings.link(for: shortcut).map { link in executeKey(link) } ?? []
        case (.switcherKey(let event), _): switcherKey(event)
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
            (.pointerMoved, .zoneEditing), (.trackpadGesture, .capturingWorkspace), (.pointerMoved, .capturingWorkspace):
            []
        case (.dragHover(let hover), _): dragHover(hover)
        }
    }

    private mutating func executeKey(_ link: BindingLink<SystemShortcut>) -> [DesktopEffect] {
        cancelStripSwipe() + execute(link.command, on: .focused, shiftHeld: link.trigger.modifiers.contains(.shift), sequenceOrigin: link.sequenceOriginID)
    }

    private mutating func performBinding(of gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        switch (gesture.kind, gesture.phase, gesture.kind.binding.flatMap { binding in policy.gestureBindings[binding] }) {
        case (.swipe(let direction, _), .began, .stripViewport): beginStripSwipe(gesture, sign: Double(direction.step.dx + direction.step.dy) * -1)
        case (_, .ended, .execute(let command)), (_, .ended, .stripViewport(let command?)): execute(command, on: .focused)
        case (_, .began, _), (_, .changed, _), (_, .cancelled, _), (_, .ended, .stripViewport(nil)), (_, .ended, nil): []
        }
    }
}
