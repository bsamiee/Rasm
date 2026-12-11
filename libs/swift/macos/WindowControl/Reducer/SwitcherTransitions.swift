public import CoreGraphics
public import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PlacementTransitions {
    // --- [SESSION]

    public static func openSwitcher(slot: Int, state: inout DesktopState) -> [DesktopEffect] {
        guard let profile = state.policy.switcherProfiles.first(where: { profile in profile.slot == slot }) ?? state.policy.switcherProfiles.first else {
            return []
        }
        let resolved = resolveSwitcher(profile: profile, query: "", selectedID: state.focusedWindowID, state: state)
        let teardown: [DesktopEffect] =
            if case .switcher = state.interactionMode { [] } else { exitCurrentMode(state: &state) }
        state.interactionMode = .switcher(resolved)
        return teardown + [.presentSwitcher(resolved)]
    }

    public static func updateSwitcherQuery(_ query: String, state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher(let current) = state.interactionMode else { return [] }
        let updated = resolveSwitcher(profile: current.profile, query: query, selectedID: current.selectedCandidate?.id, state: state)
        state.interactionMode = .switcher(updated)
        return [.presentSwitcher(updated)]
    }

    public static func selectSwitcherWindow(_ windowID: CGWindowID, state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher(let current) = state.interactionMode else { return [] }
        let updated = resolveSwitcher(profile: current.profile, query: current.query, selectedID: windowID, state: state)
        state.interactionMode = .switcher(updated)
        return [.presentSwitcher(updated)]
    }

    public static func stepSwitcher(direction: SwitcherNavigation, state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher(let current) = state.interactionMode else { return openSwitcher(slot: 1, state: &state) }
        let updated = current.navigating(direction, columns: state.policy.switcherColumns)
        state.interactionMode = .switcher(updated)
        return [.presentSwitcher(updated)]
    }

    public static func commitSwitcher(state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher(let current) = state.interactionMode else { return [] }
        let cleanup = cancelSwitcher(state: &state)
        guard let candidate = current.selectedCandidate, let window = state.windows[candidate.id] else { return cleanup }
        return cleanup + focusWindow(window, state: &state)
    }

    public static func cancelSwitcher(state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher = state.interactionMode else { return [] }
        state.interactionMode = .idle
        return [.hideSwitcher]
    }

    // --- [CANDIDATES]

    public static func applySwitcherInlineAction(_ action: SwitcherInlineAction, state: inout DesktopState) -> [DesktopEffect] {
        guard
            case .switcher(let current) = state.interactionMode,
            let candidate = current.selectedCandidate,
            let window = state.windows[candidate.id]
        else { return [] }
        let systemCommand: SystemWindowCommand =
            switch action {
                case .close: .close
                case .toggleMinimize: .minimize
                case .toggleFullscreen: .fullscreen
                case .hideApp: .hide
                case .quitApp: .quit
            }
        return [.performSystemCommand(windowID: window.id, pid: window.pid, bundleID: window.bundleID, command: systemCommand)]
    }

    static func refreshSwitcher(state: inout DesktopState) -> [DesktopEffect] {
        guard case .switcher(let current) = state.interactionMode else { return [] }
        let updated = resolveSwitcher(profile: current.profile, query: current.query, selectedID: current.selectedCandidate?.id, state: state)
        guard updated != current else { return [] }
        state.interactionMode = .switcher(updated)
        return [.presentSwitcher(updated)]
    }

    private static func resolveSwitcher(
        profile: SwitcherProfile,
        query: String,
        selectedID: CGWindowID?,
        state: DesktopState,
    ) -> SwitcherState<CGWindowID> {
        SwitcherState.resolve(
            profile: profile,
            candidates: state.switcherCandidates,
            activeAppBundleID: state.focusedWindowID.flatMap { state.windows[$0]?.bundleID },
            activeSpaceID: state.activeSpaceID,
            activeDisplayID: state.activeDisplayID,
            query: query,
            selectedID: selectedID,
        )
    }
}
