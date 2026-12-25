internal import CasePathsCore
internal import Desktop
internal import IdentifiedCollections
internal import Tagged

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SwitcherState {
    fileprivate func showing(_ profile: SwitcherProfile, in desktop: DesktopState) -> Self {
        profile == self.profile ? self : Self(profile, query: query, input: input, displayID: displayID, in: desktop, previous: self)
    }
}

extension DesktopState {

    // --- [SESSION]

    mutating func openSwitcher(slot: Int) -> [DesktopEffect] {
        let current = interactionMode[case: \.switcher]
        return switcherProfile(slot).map { profile in
            pendingActivation = nil
            let teardown = current == nil ? exitInteractionMode() : []
            let input = current.map { state in SwitcherState.Input(session: state.id, focus: .search) } ?? nextSwitcherInput(hold: nil)
            return teardown + show(SwitcherState(profile, query: current?.query ?? "", input: input, displayID: current?.displayID ?? activeDisplayID, in: self, previous: current))
        } ?? []
    }

    mutating func refreshSwitcher() {
        interactionMode =
            interactionMode[case: \.switcher].map { current in
                switcherProfile(current.profile.slot).map { profile in
                    .switcher(SwitcherState(profile, query: current.query, input: current.input, displayID: current.displayID, in: self, previous: current))
                } ?? .idle
            } ?? interactionMode
    }

    mutating func stepSwitcher(_ direction: SwitcherNavigation) -> [DesktopEffect] { interactionMode[case: \.switcher].map { current in show(current.navigating(direction)) } ?? openSwitcher(slot: 1) }

    mutating func cancelSwitcher() -> [DesktopEffect] {
        interactionMode = interactionMode.is(\.switcher) ? .idle : interactionMode
        return []
    }

    private func switcherProfile(_ slot: Int) -> SwitcherProfile? { policy.switcherProfiles.first { profile in profile.slot == slot } ?? policy.switcherProfiles.first }

    private mutating func nextSwitcherInput(hold: SwitcherHold?) -> SwitcherState.Input {
        switcherGeneration &+= 1
        return SwitcherState.Input(session: switcherGeneration, focus: hold.map(SwitcherState.Input.Focus.navigation) ?? .search)
    }

    private mutating func show(_ next: SwitcherState) -> [DesktopEffect] {
        interactionMode = .switcher(next)
        return []
    }

    // --- [INPUT]

    mutating func steerSwitcher(_ event: SwitcherEvent) -> [DesktopEffect] {
        let current = interactionMode[case: \.switcher]
        return switch event {
        case .began(let hold, let slot, let direction) where bindings.link(for: hold.shortcut)?.id == hold.bindingID:
            switcherProfile(slot).map { profile in
                pendingActivation = nil
                let teardown = current == nil ? exitInteractionMode() : []
                let input = nextSwitcherInput(hold: hold)
                return teardown + show(SwitcherState(profile, query: "", input: input, displayID: activeDisplayID, in: self, starting: direction))
            } ?? []
        case .began: []
        case .acted(let action, let origin): current.flatMap { state in state.input.accepts(origin) ? act(action, in: state) : nil } ?? []
        }
    }

    private mutating func act(_ action: SwitcherEvent.Action, in state: SwitcherState) -> [DesktopEffect] {
        switch action {
        case .columns(let columns):
            var next = state
            next.columns = columns
            return show(next)
        case .query(let text): return show(SwitcherState(state.profile, query: text, input: state.input, displayID: state.displayID, in: self, previous: state).searching())
        case .profile(let slot): return show(state.showing(switcherProfile(slot) ?? state.profile, in: self))
        case .cycle(let slot, let direction): return show(state.showing(switcherProfile(slot) ?? state.profile, in: self).navigating(direction))
        case .search: return show(state.searching())
        case .navigate(let direction): return show(state.navigating(direction))
        case .commit: return activateSwitcher(state.selectedCandidate)
        case .activate(let target): return state.candidate(target).map { candidate in activateSwitcher(candidate) } ?? []
        case .perform(let command, let target): return performSwitcherAction(command, on: target.map(state.candidate) ?? state.selectedCandidate)
        case .cancel: return cancelSwitcher()
        }
    }

    // --- [ACTIONS]

    mutating func performSwitcherAction(_ command: SystemWindowCommand) -> [DesktopEffect] { performSwitcherAction(command, on: interactionMode[case: \.switcher]?.selectedCandidate) }

    private mutating func performSwitcherAction(_ command: SystemWindowCommand, on candidate: SwitcherCandidate?) -> [DesktopEffect] {
        switch (candidate, command) {
        case (.window(let window), _): execute(.system(command: command), on: .window(id: window.id))
        case (.application(let app), .hide): [.hideApplication(pid: app.pid)]
        case (.application(let app), .quit): [.quitApplication(pid: app.pid)]
        case (.application, .minimize), (.application, .minimizeOthers), (.application, .fullscreen), (.application, .close), (nil, _): []
        }
    }

    private mutating func activateSwitcher(_ candidate: SwitcherCandidate?) -> [DesktopEffect] {
        let teardown = cancelSwitcher()
        return teardown
            + (candidate.map { target in
                switch target.target {
                case .window:
                    switcherWindow(target.target).map { window in
                        let key = workspaceKey(for: window)
                        let native = key.flatMap { key in
                            !window.isSticky && activeSpaceByDisplay[key.surface.displayUUID].map { $0 != key.surface.spaceID } == true && key.surface.spaceID != 0 ? key : nil
                        }
                        return native.map { key in requestSpace(for: key, selecting: target.target) } ?? revealSwitcherWindow(window, in: key)
                    } ?? []
                case .application(let pid, let launchDate): applications.contains { app in app.pid == pid && app.launchDate == launchDate } ? [.activateApplication(pid: pid)] : []
                }
            } ?? [])
    }

    mutating func completeWorkspaceActivation() -> (surface: ZoneSurfaceKey?, effects: [DesktopEffect]) {
        switch pendingActivation {
        case let activation? where accepts(activation.destination):
            let key = activation.destination
            switch activeSpaceByDisplay[key.surface.displayUUID] {
            case key.surface.spaceID:
                pendingActivation = nil
                let window = activation.target.flatMap(switcherWindow).flatMap { window in workspaceKey(for: window) == key ? window : nil }
                let reconciles = activation.target == nil ? workspaceKey(on: key.surface) != key : window.map { window in !isSetAside(window) } == true
                let effects = activation.target == nil ? activateWorkspace(key) : window.map { window in revealSwitcherWindow(window, in: key) } ?? []
                return (reconciles ? key.surface : nil, effects)
            default: return (nil, [])
            }
        case .some, nil:
            pendingActivation = nil
            return (nil, [])
        }
    }

    private func switcherWindow(_ target: SwitcherCandidate.Target) -> WindowSnapshot? {
        switch target {
        case .window(let id, let pid, let rank): windows[id].flatMap { window in window.pid == pid && window.creationRank == rank ? window : nil }
        case .application: nil
        }
    }

    private func isSetAside(_ window: WindowSnapshot) -> Bool { scratchpads.values.contains(window.id) || stash[id: window.id] != nil }

    private mutating func revealSwitcherWindow(_ window: WindowSnapshot, in key: LogicalWorkspaceKey?) -> [DesktopEffect] {
        windows[window.id]?.isHidden = false
        windows[window.id]?.isMinimized = false
        let dedicated = key.flatMap { key in !isSetAside(window) && isWorkspaceVisible(workspaceKey(on: key.surface)) ? key : nil }
        return dedicated.map { key in
            let tabs = zoneTabs.filter { slot, group in slot.surface == key.surface && group.windowIDs.contains(window.id) }
            tabs.forEach { slot, group in zoneTabs[slot] = group.adding(window.id) }
            return activateWorkspace(key, selecting: window.id)
        }
            ?? (revealStash([(window.id, .revealed)]) + (layoutParkedWindows.contains(window.id) ? [.unparkWindow(windowID: window.id, targetSpaceID: key?.surface.spaceID ?? activeSpaceID)] : [])
                + focus(window.id))
    }
}
