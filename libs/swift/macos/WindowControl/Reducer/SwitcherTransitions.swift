internal import CasePathsCore
internal import Desktop
internal import Keyboard
internal import Tagged
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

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

    mutating func refreshSwitcher(force: Bool = false) -> [DesktopEffect] {
        interactionMode[case: \.switcher].map { current in
            switcherProfile(current.profile.slot).map { profile in
                let next = SwitcherState(profile, query: current.query, input: current.input, displayID: current.displayID, in: self, previous: current)
                return show(next, force: force)
            } ?? cancelSwitcher()
        } ?? []
    }

    mutating func stepSwitcher(_ direction: SwitcherNavigation) -> [DesktopEffect] { interactionMode[case: \.switcher].map { current in show(current.navigating(direction)) } ?? openSwitcher(slot: 1) }

    mutating func cancelSwitcher() -> [DesktopEffect] {
        interactionMode[case: \.switcher].map { (_: SwitcherState) -> [DesktopEffect] in
            interactionMode = .idle
            return [.hideSwitcher]
        } ?? []
    }

    // --- [INPUT]

    mutating func switcherKey(_ event: SwitcherKeyEvent) -> [DesktopEffect] {
        let current = interactionMode[case: \.switcher]
        return switch event {
        case .begin(let hold, let link, let direction) where bindings.link(for: link.trigger) == link:
            switch link.command {
            case .switcherOpen(let slot):
                switcherProfile(slot).map { profile in
                    pendingActivation = nil
                    let teardown = current == nil ? exitInteractionMode() : []
                    let input = nextSwitcherInput(hold: hold)
                    return teardown + show(SwitcherState(profile, query: "", input: input, displayID: activeDisplayID, in: self, starting: direction))
                } ?? []
            default: []
            }
        case .cycle(let hold, let link, let direction) where bindings.link(for: link.trigger) == link && current?.input.hold == hold:
            switch link.command {
            case .switcherOpen(let slot):
                current.map { state in
                    let profile = switcherProfile(slot) ?? state.profile
                    let next = profile == state.profile ? state : SwitcherState(profile, query: state.query, input: state.input, displayID: state.displayID, in: self, previous: state)
                    return show(next.navigating(direction))
                } ?? []
            default: []
            }
        case .move(let hold, let direction) where current?.input.hold == hold: stepSwitcher(direction)
        case .perform(let hold, let command) where current?.input.hold == hold: performSwitcherAction(command)
        case .commit(let hold) where current?.input.hold == hold, .release(let hold) where current?.input.hold == hold: activateSwitcher(current?.selectedCandidate)
        case .latch(let hold) where current?.input.hold == hold: current.map { state in switcherInteraction(.search, in: state.id) } ?? []
        case .cancel(let hold) where current?.input.hold == hold: cancelSwitcher()
        case .begin, .cycle, .move, .perform, .commit, .release, .latch, .cancel: []
        }
    }

    mutating func switcherInteraction(_ action: SwitcherInteraction, in session: UInt64) -> [DesktopEffect] {
        switch (interactionMode, action) {
        case (.switcher(let state), _) where state.id != session: return []
        case (.switcher(var state), .columns(let columns)):
            state.columns = columns
            interactionMode = .switcher(state)
            return []
        case (.switcher(let state), .query(let text)): return show(SwitcherState(state.profile, query: text, input: state.input, displayID: state.displayID, in: self, previous: state).searching())
        case (.switcher(let state), .profile(let slot)):
            return switcherProfile(slot).map { profile in show(SwitcherState(profile, query: state.query, input: state.input, displayID: state.displayID, in: self, previous: state)) } ?? []
        case (.switcher(let state), .search): return show(state.searching())
        case (.switcher, .navigate(let direction)): return stepSwitcher(direction)
        case (.switcher(let state), .commit): return activateSwitcher(state.selectedCandidate)
        case (.switcher(let state), .activate(let target)): return state.candidate(target).map { candidate in activateSwitcher(candidate) } ?? []
        case (.switcher(let state), .perform(let command, let target)): return performSwitcherAction(command, on: state.candidate(target))
        case (.switcher, .cancel): return cancelSwitcher()
        case (.idle, _), (.radial, _), (.dragging, _), (.zoneEditing, _), (.capturingWorkspace, _), (.swiping, _): return []
        }
    }

    // --- [ACTION]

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
                let effects: [DesktopEffect] =
                    switch activation.target {
                    case let target?: switcherWindow(target).flatMap { window in workspaceKey(for: window) == key ? revealSwitcherWindow(window, in: key) : nil } ?? []
                    case nil: activateWorkspace(key)
                    }
                return (effects.contains(.refreshWorkspaceNavigation(key)) ? key.surface : nil, effects)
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

    private mutating func revealSwitcherWindow(_ window: WindowSnapshot, in key: LogicalWorkspaceKey?) -> [DesktopEffect] {
        windows[window.id]?.isHidden = false
        windows[window.id]?.isMinimized = false
        let scratch = scratchpads.values.contains(window.id)
        let stashed = stash.entries[window.id] != nil
        let dedicated = key.flatMap { key in !scratch && !stashed && isWorkspaceVisible(workspaceKey(on: key.surface)) ? key : nil }
        return dedicated.map { key in
            let tabs = zoneTabs.filter { slot, group in slot.surface == key.surface && group.windowIDs.contains(window.id) }
            tabs.forEach { slot, group in zoneTabs[slot] = group.adding(window.id) }
            return activateWorkspace(key, selecting: window.id)
        }
            ?? (revealStash([(window.id, .revealed)]) + (layoutParkedWindows.contains(window.id) ? [.unparkWindow(windowID: window.id, targetSpaceID: key?.surface.spaceID ?? activeSpaceID)] : [])
                + focus(window.id))
    }

    // --- [RESOLUTION]

    private func switcherProfile(_ slot: Int) -> SwitcherProfile? { policy.switcherProfiles.first { profile in profile.slot == slot } ?? policy.switcherProfiles.first }

    private mutating func nextSwitcherInput(hold: SwitcherHold?) -> SwitcherState.Input {
        switcherGeneration &+= 1
        return SwitcherState.Input(session: switcherGeneration, focus: hold.map(SwitcherState.Input.Focus.navigation) ?? .search)
    }

    private mutating func show(_ next: SwitcherState, force: Bool = false) -> [DesktopEffect] {
        let previous = exchange(&interactionMode, with: .switcher(next))
        return !force && previous == .switcher(next) ? [] : [.presentSwitcher(next)]
    }
}
