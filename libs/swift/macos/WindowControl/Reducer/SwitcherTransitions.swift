internal import CasePathsCore
internal import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

extension DesktopState {
    // --- [SESSION]

    mutating func openSwitcher(slot: Int) -> [DesktopEffect] {
        (policy.switcherProfiles.first { profile in profile.slot == slot } ?? policy.switcherProfiles.first).map { (profile: SwitcherProfile) -> [DesktopEffect] in
            let (query, selection, teardown): (String, WindowSnapshot.ID?, [DesktopEffect]) =
                switch interactionMode {
                case .switcher(let current): (current.query, nil, [])
                case .idle, .radial, .dragging, .zoneEditing, .swiping: ("", focusedWindowID, exitInteractionMode())
                }
            return teardown + show(SwitcherState(profile, query: query, selecting: selection, in: self))
        } ?? []
    }

    mutating func refreshSwitcher(query: String? = nil, selecting selection: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        interactionMode[case: \.switcher].map { current in show(SwitcherState(current.profile, query: query ?? current.query, selecting: selection ?? current.selectedCandidate?.id, in: self)) } ?? []
    }

    mutating func stepSwitcher(_ direction: SwitcherNavigation) -> [DesktopEffect] {
        interactionMode[case: \.switcher].map { current in show(current.navigating(direction, columns: policy.switcherColumns)) } ?? openSwitcher(slot: 1)
    }

    mutating func commitSwitcher() -> [DesktopEffect] {
        let selection = interactionMode[case: \.switcher]?.selectedCandidate?.id
        return cancelSwitcher() + focus(selection)
    }

    mutating func cancelSwitcher() -> [DesktopEffect] {
        interactionMode[case: \.switcher].map { (_: SwitcherState) -> [DesktopEffect] in
            interactionMode = .idle
            return [.hideSwitcher]
        } ?? []
    }

    mutating func performSwitcherAction(_ command: SystemWindowCommand) -> [DesktopEffect] {
        interactionMode[case: \.switcher]?.selectedCandidate.map { window in execute(.system(command: command), on: .window(id: window.id)) } ?? []
    }

    // --- [RESOLUTION]

    private mutating func show(_ next: SwitcherState) -> [DesktopEffect] {
        let previous = exchange(&interactionMode, with: .switcher(next))
        return previous == .switcher(next) ? [] : [.presentSwitcher(next)]
    }
}
