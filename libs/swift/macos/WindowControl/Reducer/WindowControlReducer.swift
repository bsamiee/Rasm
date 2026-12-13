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
        case .windowServer(let serverEvent): observe(serverEvent) + reconcileWorkspacePlacement() + refreshSwitcher()
        case .windowObserved(let snapshot): observe(snapshot) + refreshSwitcher()
        case .windowsObserved(let snapshots): observe(snapshots) + refreshSwitcher()
        case .applicationsObserved(let applications): (exchange(&self.applications, with: applications) == applications ? [] : refreshSwitcher())
        case .settingsChanged(let settings): reconfigure(settings)
        case .keyboardLayoutChanged: (interactionMode[case: \.switcher]?.input.hold == nil ? [] : cancelSwitcher()) + [.reconcileHotKeys]
        case .frontmostChanged(let pid): observeFrontmost(pid)
        case .focusObserved(let windowID): observeFocus(windowID) + refreshSwitcher()
        case .displaysChanged(let displays, let activeDisplayID, let spacesByDisplay, let managed):
            cancelStripSwipe() + updateDisplays(displays, active: activeDisplayID, spaces: spacesByDisplay, managed: managed) + reconcileWorkspacePlacement() + refreshSwitcher()
        case .radialCycleAdvance: advanceRadial()
        case .cooperativeResize(let windowID, let proposedFrame): cooperativeResize(windowID, to: proposedFrame)
        case .switcherInteraction(let session, let action): switcherInteraction(action, in: session)
        case .stripMotionTick(let key, let motion, let elapsed): advanceStripMotion(for: key, expected: motion, elapsed: elapsed)
        case .stripCentered(let key, let columnID): isWorkspaceVisible(key) ? cancelStripSwipe() + centerStripColumn(columnID, in: key) : []
        case .tabSelected(let key, let member): selectTab(member, in: key)
        case .zoneEditUpdate(let layout, let selectedIndices): updateZoneEditing(layout: layout, selectedIndices: selectedIndices)
        case .zoneEditCommit: commitZoneEditing()
        case .zoneEditCancel: cancelZoneEditing()
        case .workspaceCaptureCancel: cancelWorkspaceCapture()
        case .stashRevealDue(let windowID): revealDueStash(windowID)
        case .workspacePlacementExpired(let revision): expireWorkspacePlacement(revision: revision)
        case .shutdown: shutdown()
        }
    }

    private mutating func observeFrontmost(_ pid: pid_t?) -> [DesktopEffect] {
        let previous = exchange(&frontmostPID, with: pid)
        let clear = focusedWindowID.flatMap { windows[$0]?.pid } == pid ? [] : observeFocus(nil)
        return clear + (previous == pid ? [] : refreshSwitcher())
    }

    private mutating func shutdown() -> [DesktopEffect] {
        pendingWorkspacePlacement = nil
        activeGesture = nil
        pendingActivation = nil
        return exitInteractionMode() + restoreStashOnShutdown() + [.hideFocusBorder, .hideWorkspaceNavigation]
    }

    // --- [SETTINGS]

    private mutating func reconfigure(_ next: WindowSettings) -> [DesktopEffect] {
        let previous = exchange(&settings, with: next)
        let prior = previous.policy
        let policy = next.policy
        let layoutChanged =
            prior.maximumTileStack != policy.maximumTileStack || prior.stripLayout != policy.stripLayout || prior.defaultLayoutMode != policy.defaultLayoutMode || prior.padding != policy.padding
            || previous.zones != zones
        let steering = layoutChanged ? cancelStripSwipe() : []
        (layoutChanged ? Array(layoutWorkspaces.keys) : []).forEach { key in
            layoutWorkspaces[key] = layoutWorkspaces[key].map { workspace in
                let width = display(uuid: key.surface.displayUUID).map { $0.paddedBounds(using: policy.padding) }
                let refresh = { (layout: LogicalWorkspace.Layout) -> LogicalWorkspace.Layout in
                    let tiling = layout.tiling
                    let rebuilt =
                        tiling.maxLeafMembers == policy.maximumTileStack
                        ? tiling : TilingWorkspace(root: tiling.root, maxLeafMembers: policy.maximumTileStack, states: tiling.states, frozenFocus: tiling.frozenFocus)
                    let strip = layout.strip
                    let updated = StripWorkspace(columns: strip.columns, viewport: strip.viewport, policy: policy.stripLayout, axis: strip.axis)
                    let shift =
                        width.map { bounds in
                            let length = bounds.size[keyPath: strip.axis.lanes.length]
                            let index = strip.viewport.activeColumnIndex
                            let original = strip.columnTracks(viewportWidth: length, gap: prior.padding.windowGap).dropFirst(index).first?.start ?? 0
                            let current = updated.columnTracks(viewportWidth: length, gap: policy.padding.windowGap).dropFirst(index).first?.start ?? 0
                            return current - original
                        } ?? 0
                    return LogicalWorkspace.Layout(mode: layout.mode, tiling: rebuilt, strip: updated.scrolling(to: strip.viewport.rebased(by: shift)))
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
        let accentChanged = previous.overlays.accent != next.overlays.accent
        let navigation =
            !layoutChanged && (accentChanged || previous.overlays.navigation != next.overlays.navigation)
            ? displays.map { display in DesktopEffect.refreshWorkspaceNavigation(workspaceKey(on: surfaceKey(for: display))) } : []
        let border = accentChanged || previous.overlays.focusBorder != next.overlays.focusBorder ? [focusBorder] : []
        let preview = interactionMode[case: \.radial].map { showRadial($0) } ?? []
        let switcher = previous.policy == next.policy ? [] : refreshSwitcher(force: true)
        return steering + layout + navigation + border + preview + switcher
    }

    // --- [INPUT]

    private mutating func reduce(_ input: InputEvent) -> [DesktopEffect] {
        switch (input, interactionMode) {
        case (.hotKey(let id, let shortcut, .pressed), _):
            bindings.link(for: shortcut).flatMap { link in link.id == id ? link : nil }.map { link in
                switch link.command {
                case .switcherMove where interactionMode[case: \.switcher]?.input.hold != nil, .switcherAction where interactionMode[case: \.switcher]?.input.hold != nil: []
                default: executeKey(link)
                }
            } ?? []
        case (.hotKey(let id, let shortcut, .cancelled), .switcher(let current)): current.input.hold?.bindingID == id && current.input.hold?.shortcut == shortcut ? cancelSwitcher() : []
        case (.hotKey, _), (.hotKeyAvailabilityChanged, _): []
        case (.keyChord(let shortcut), _): bindings.link(for: shortcut).map { link in executeKey(link) } ?? []
        case (.switcherKey(let event), _): switcherKey(event)
        case (.modifierTrigger(let trigger), _): steerRadial(trigger.phase, at: trigger.cursorLocation, movement: nil, modifiers: trigger.activeModifiers)
        case (.mouseTrigger(let mouse), .radial) where mouse.buttonNumber == 0 && mouse.phase == .began: advanceRadial()
        case (.mouseTrigger(let mouse), .radial) where mouse.buttonNumber == 0: []
        case (.mouseTrigger(let mouse), _): steerRadial(mouse.phase, at: mouse.location, movement: mouse.delta, modifiers: mouse.modifiers)
        case (.trackpadGesture(let gesture), _): steer(gesture)
        case (.pointerMoved(let location, _), .radial): moveRadial(to: location)
        case (.pointerMoved(let location, let timestamp), .idle), (.pointerMoved(let location, let timestamp), .swiping): hoverStash(at: location, time: timestamp)
        case (.pointerMoved, .dragging), (.pointerMoved, .switcher), (.pointerMoved, .zoneEditing), (.pointerMoved, .capturingWorkspace): []
        case (.dragHover(let hover), _): dragHover(hover)
        }
    }

    private mutating func executeKey(_ link: BindingLink<SystemShortcut>) -> [DesktopEffect] {
        cancelStripSwipe() + execute(link.command, on: .focused, shiftHeld: link.trigger.modifiers.contains(.shift), sequenceOrigin: link.sequenceOriginID)
    }

    func claims(_ kind: TrackpadGestureEvent.Kind) -> Bool {
        switch (activeGesture, interactionMode, kind) {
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
