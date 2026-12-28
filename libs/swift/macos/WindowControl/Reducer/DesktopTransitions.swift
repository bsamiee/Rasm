internal import CasePathsCore
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Pointer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [EVENTS]

    mutating func reduce(_ event: DesktopEvent) -> [DesktopEffect] {
        let effects = transition(on: event)
        switch event {
        case .input, .stripMotionTick, .execute: ()
        default: refreshSwitcher()
        }
        return effects
    }

    private mutating func transition(on event: DesktopEvent) -> [DesktopEffect] {
        switch event {
        case .execute(let command, let target, let shiftHeld): cancelStripSwipe() + execute(command, on: target, shiftHeld: shiftHeld)
        case .input(let input): reduce(input)
        case .windowServer(let serverEvent): observe(serverEvent) + reconcileWorkspacePlacement()
        case .windowObserved(let snapshot): observe(snapshot)
        case .windowsObserved(let snapshots): observe(snapshots)
        case .windowsReordered(let front): restack(front)
        case .applicationsObserved(let applications): observe(applications)
        case .settingsChanged(let settings): reconfigure(settings)
        case .keyboardLayoutChanged: (interactionMode[case: \.switcher]?.input.hold == nil ? [] : cancelSwitcher()) + [.reconcileHotKeys]
        case .frontmostChanged(let pid): observeFrontmost(pid)
        case .focusObserved(let windowID): observeFocus(windowID)
        case .displaysChanged(let displays, let activeDisplayID, let spacesByDisplay, let managed, _):
            cancelStripSwipe() + updateDisplays(displays, active: activeDisplayID, spaces: spacesByDisplay, managed: managed) + reconcileWorkspacePlacement()
        case .stripMotionTick(let key, let motion, let elapsed): advanceStripMotion(for: key, expected: motion, elapsed: elapsed)
        case .stripCentered(let key, let columnID): isWorkspaceVisible(key) ? cancelStripSwipe() + centerStripColumn(columnID, in: key) : []
        case .tabSelected(let key, let member): selectTab(member, in: key)
        case .interactionCancelled: interruptInput()
        case .stashRevealDue(let windowID): revealDueStash(windowID)
        case .hoverFocusDue(let windowID, let isReachable): focusHovered(windowID, isReachable: isReachable)
        case .workspacePlacementExpired(let revision): expireWorkspacePlacement(revision: revision)
        case .shutdown: shutdown()
        }
    }

    private mutating func reconfigure(_ next: WindowSettings) -> [DesktopEffect] {
        let previous = exchange(&settings, with: next)
        let prior = previous.policy
        let policy = next.policy
        let layoutChanged =
            prior.maximumTileStack != policy.maximumTileStack || prior.stripLayout != policy.stripLayout || prior.defaultLayoutMode != policy.defaultLayoutMode || prior.padding != policy.padding
            || previous.zones != zones
        let steering: [DesktopEffect] =
            switch interactionMode {
            case .radial
            where prior.radialSlotCount != policy.radialSlotCount || prior.radialMetrics != policy.radialMetrics || prior.radialSlotCommands != policy.radialSlotCommands
                || prior.radialCenterCommand != policy.radialCenterCommand || prior.lockRadialMenuToCenter != policy.lockRadialMenuToCenter:
                cancelRadial()
            case .swiping where layoutChanged: cancelStripSwipe()
            case .dragging(let session) where layoutChanged || previous.input.eventTap.drag != next.input.eventTap.drag: cancelDrag(session)
            default: []
            }
        hover = prior.hoverFocus == policy.hoverFocus ? hover : HoveredWindow()
        (layoutChanged ? Array(layoutWorkspaces.keys) : []).forEach { key in
            layoutWorkspaces[key] = layoutWorkspaces[key].map { workspace in
                let bounds = display(uuid: key.surface.displayUUID).map { display in display.paddedBounds(using: policy.padding) }
                let refresh = { (layout: LogicalWorkspace.Layout) -> LogicalWorkspace.Layout in
                    LogicalWorkspace.Layout(
                        mode: layout.mode, tiling: TilingWorkspace(root: layout.tiling.root, states: layout.tiling.states, stackLimit: policy.maximumTileStack),
                        strip: bounds.map { bounds in layout.strip.fitted(to: bounds.size, policy: policy.strip) } ?? layout.strip)
                }
                var updated = workspace
                updated.stripMotion = nil
                updated.layout = refresh(workspace.layout)
                updated.undo = workspace.undo.map(refresh)
                updated.redo = workspace.redo.map(refresh)
                return updated
            }
            seed(workspaceMembers(key), in: key)
        }
        let layout = layoutChanged ? reconcileVisibleWorkspaces() : []
        return steering + layout
    }

    private mutating func observe(_ applications: [SwitcherApplication]) -> [DesktopEffect] {
        self.applications = applications
        return []
    }

    private mutating func observeFrontmost(_ pid: pid_t?) -> [DesktopEffect] {
        frontmostPID = pid
        return focusedWindowID.flatMap { windows[$0]?.pid } == pid ? [] : observeFocus(nil)
    }

    private mutating func shutdown() -> [DesktopEffect] {
        pendingWorkspacePlacement = nil
        activeGesture = nil
        pendingActivation = nil
        hover = HoveredWindow()
        let restored = exitInteractionMode() + restoreStashOnShutdown()
        layoutWorkspaces.keys.forEach { key in layoutWorkspaces[key]?.stripMotion = nil }
        return restored
    }

    // --- [INPUT]

    private mutating func reduce(_ input: InputEvent) -> [DesktopEffect] {
        switch (input, interactionMode) {
        case (.hotKey(let id, let shortcut, .pressed), _):
            bindings.link(for: shortcut).flatMap { link in link.id == id ? link : nil }.map { link in
                switch link.command {
                case .switcher(.move) where interactionMode[case: \.switcher]?.input.hold != nil, .switcher(.perform) where interactionMode[case: \.switcher]?.input.hold != nil: []
                default: executeKey(link)
                }
            } ?? []
        case (.hotKey(let id, let shortcut, .cancelled), .switcher(let current)): current.input.hold?.bindingID == id && current.input.hold?.shortcut == shortcut ? cancelSwitcher() : []
        case (.hotKey, _), (.hotKeyAvailabilityChanged, _), (.eventTapCutOff, _), (.eventTapRestored, _): []
        case _ where isMissionControlActive: []
        case (.keyChord(let shortcut), _): bindings.link(matching: shortcut).map { link in executeKey(link) } ?? []
        case (.switcher(let event), _): steerSwitcher(event)
        case (.modifierTrigger(let trigger), _): steerRadial(trigger.phase, at: trigger.cursorLocation, movement: nil, modifiers: trigger.activeModifiers)
        case (.radialCycleAdvance, _): advanceRadial()
        case (.mouseTrigger(let mouse), _): steerRadial(mouse.phase, at: mouse.location, movement: mouse.delta, modifiers: mouse.modifiers)
        case (.trackpadGesture(let gesture), _): steer(gesture)
        case (.pointerMoved(let location, _), .radial): moveRadial(to: location)
        case (.pointerMoved(let location, let timestamp), .idle): hoverStash(at: location, time: timestamp) + hoverWindow(at: location)
        case (.pointerMoved(let location, let timestamp), .swiping): hoverStash(at: location, time: timestamp)
        case (.pointerMoved, .dragging), (.pointerMoved, .switcher), (.pointerMoved, .zoneEditing), (.pointerMoved, .capturingWorkspace): []
        case (.dragHover(let hover), _): dragHover(hover)
        }
    }

    private mutating func executeKey(_ link: BindingLink<SystemShortcut>) -> [DesktopEffect] {
        cancelStripSwipe() + execute(link.command, on: .focused, shiftHeld: link.trigger.modifiers.contains(.shift), sequenceOrigin: link.sequenceOriginID)
    }

    func claims(_ kind: TrackpadGestureEvent.Kind) -> Bool {
        switch (activeGesture, interactionMode, kind) {
        case _ where isMissionControlActive: false
        case (nil, .radial, .swipe), (nil, .radial, .pinch): true
        case (nil, .idle, _): kind.binding.flatMap { policy.gestureBindings[$0] } != nil
        default: false
        }
    }

    private mutating func steer(_ gesture: TrackpadGestureEvent) -> [DesktopEffect] {
        let action = gesture.kind.binding.flatMap { policy.gestureBindings[$0] }
        switch gesture.phase {
        case .began where claims(gesture.kind):
            let effects: [DesktopEffect]
            switch (interactionMode, gesture.kind, action) {
            case (.radial, _, _): effects = steerRadial(gesture)
            case (.idle, .swipe(let direction, _), .stripViewport(let fallback)):
                effects = beginStripSwipe(gesture, sign: -Double(direction.step.dx + direction.step.dy))
                switch (interactionMode, fallback) {
                case (.idle, nil): return []
                default: ()
                }
            case (.idle, _, .execute), (.idle, _, .stripViewport(.some)): effects = []
            default: return []
            }
            activeGesture = gesture
            return effects
        case .began: return []
        case .changed, .ended, .cancelled:
            switch activeGesture {
            case let start? where start.deviceID == gesture.deviceID && start.session?.id == gesture.session?.id:
                activeGesture = gesture.phase == .changed ? start : nil
                switch (interactionMode, gesture.phase, action) {
                case (.radial, _, _): return steerRadial(gesture)
                case (.swiping(let swipe), _, _): return steerStrip(swipe, with: gesture)
                case (.idle, .ended, .execute(let command)), (.idle, .ended, .stripViewport(let command?)): return execute(command, on: .focused)
                default: return []
                }
            default: return []
            }
        }
    }
}
