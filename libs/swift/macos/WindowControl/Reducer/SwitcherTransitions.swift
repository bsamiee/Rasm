internal import CasePathsCore
internal import Desktop
internal import Keyboard

// --- [MODELS] --------------------------------------------------------------------------

extension DesktopState {
    // --- [SESSION]

    mutating func openSwitcher(slot: Int) -> [DesktopEffect] {
        let current = interactionMode[case: \.switcher]
        return switcherProfile(slot).map { profile in
            let teardown = current == nil ? exitInteractionMode() : []
            let input = current.map { state in SwitcherState.Input(session: state.id, focus: .search) } ?? nextSwitcherInput(hold: nil)
            return teardown + show(SwitcherState(profile, query: current?.query ?? "", input: input, displayID: current?.displayID ?? activeDisplayID, in: self, previous: current))
        } ?? []
    }

    mutating func refreshSwitcher() -> [DesktopEffect] {
        interactionMode[case: \.switcher].map { current in show(SwitcherState(current.profile, query: current.query, input: current.input, displayID: current.displayID, in: self, previous: current)) }
            ?? []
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
        case (.switcher(let state), _) where state.id != session: []
        case (.switcher(var state), .query(let text)):
            state.input = SwitcherState.Input(session: state.id, focus: .search)
            return show(SwitcherState(state.profile, query: text, input: state.input, displayID: state.displayID, in: self, previous: state))
        case (.switcher(let state), .profile(let slot)):
            switcherProfile(slot).map { profile in show(SwitcherState(profile, query: state.query, input: state.input, displayID: state.displayID, in: self, previous: state)) } ?? []
        case (.switcher(var state), .search):
            state.input = SwitcherState.Input(session: state.id, focus: .search)
            return show(state)
        case (.switcher, .navigate(let direction)): stepSwitcher(direction)
        case (.switcher(let state), .commit): activateSwitcher(state.selectedCandidate)
        case (.switcher(let state), .activate(let target)): state.candidate(target).map { candidate in activateSwitcher(candidate) } ?? []
        case (.switcher(let state), .perform(let command, let target)): performSwitcherAction(command, on: state.candidate(target))
        case (.switcher, .cancel): cancelSwitcher()
        case (.idle, _), (.radial, _), (.dragging, _), (.zoneEditing, _), (.capturingWorkspace, _), (.swiping, _): []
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
                switch target {
                case .window(let window): focus(window.id)
                case .application(let app): [.activateApplication(pid: app.pid)]
                }
            } ?? [])
    }

    // --- [RESOLUTION]

    private func switcherProfile(_ slot: Int) -> SwitcherProfile? { policy.switcherProfiles.first { profile in profile.slot == slot } ?? policy.switcherProfiles.first }

    private mutating func nextSwitcherInput(hold: SwitcherHold?) -> SwitcherState.Input {
        switcherGeneration &+= 1
        return SwitcherState.Input(session: switcherGeneration, focus: hold.map(SwitcherState.Input.Focus.navigation) ?? .search)
    }

    private mutating func show(_ next: SwitcherState) -> [DesktopEffect] {
        let previous = exchange(&interactionMode, with: .switcher(next))
        return previous == .switcher(next) ? [] : [.presentSwitcher(next)]
    }
}
