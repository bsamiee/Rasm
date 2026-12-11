public import CoreGraphics
public import WindowLayout
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum StashTransitions: Sendable {
    // --- [STASH_AND_UNSTASH]

    public static func stash(
        target: WindowTarget,
        edge: LayoutEdge,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        guard let window = state.resolveWindow(for: target) else { return [] }
        let targetDisplay =
            DisplayFrame.outerEdgeDisplay(for: edge.rectEdge, from: window.displayID, in: state.displays)
            ?? state.display(for: window)
        guard let display = targetDisplay else { return [] }

        state.deferredUnstashFrames.removeValue(forKey: window.id)
        let cancelPending: [DesktopEffect] = state.pendingStashReveals.remove(window.id) != nil ? [.cancelStashReveal(windowID: window.id)] : []

        let updated = state.stash.stashingWithEvictions(
            window.id,
            edge: edge,
            restoredFrame: state.stash.entries[window.id]?.restoredFrame ?? window.frame,
            on: display,
            peekSize: state.policy.stash.peekSize,
            lastCommand: .stash(edge: edge),
            policy: state.policy.stash.geometry,
        )
        state.stash = updated.ledger

        let evictedIDs = updated.evicted.keys.sorted()
        let evictedCancels: [DesktopEffect] = evictedIDs.compactMap { id in
            state.pendingStashReveals.remove(id).map { _ in .cancelStashReveal(windowID: id) }
        }
        let evictedRequests: [FrameWriteRequest] = evictedIDs.compactMap { evictedID in
            guard let prior = updated.evicted[evictedID], let evictedWindow = state.windows[evictedID] else { return nil }
            return restoreFrame(prior.restoredFrame, for: evictedWindow, lane: .ordinary, state: &state)
        }

        let stashedRequest: [FrameWriteRequest] =
            updated.ledger.stashedFrame(for: window.id, in: display.usableBounds, policy: state.policy.stash.geometry).map { frame in
                state.windows[window.id] = window.with { next in
                    next.frame = frame
                    next.displayID = display.id
                }
                return [FrameWriteRequest(windowID: window.id, pid: window.pid, targetFrame: frame, lane: .park)]
            } ?? []

        let allRequests = evictedRequests + stashedRequest
        return cancelPending + evictedCancels + (allRequests.isEmpty ? [] : [.writeFrames(allRequests)])
    }

    public static func unstash(edge: LayoutEdge, state: inout DesktopState) -> [DesktopEffect] {
        let matchingIDs = state.stash.entries.values
            .filter { entry in entry.edge == edge }
            .map(\.windowID)
            .sorted()
        let activeSpace = state.activeSpaceID
        let steps = matchingIDs.map { windowID in
            unstashEntry(windowID, activeSpace: activeSpace, state: &state)
        }
        let cancels = steps.compactMap(\.cancel)
        let requests = steps.compactMap(\.request)
        let borderEffect = state.focusBorderEffects(affecting: Set(requests.map(\.windowID)))
        return cancels + (requests.isEmpty ? [] : [.writeFrames(requests)]) + borderEffect
    }

    // --- [HOVER_REVEAL_AND_DROP]

    public static func handleHover(
        cursor: CGPoint,
        at timestamp: Duration,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        if let lastTimestamp = state.lastStashHoverTimestamp,
            timestamp >= lastTimestamp,
            timestamp - lastTimestamp < state.policy.stash.hoverThrottle
        {
            return []
        }
        state.lastStashHoverTimestamp = timestamp

        let hasDebounce = state.policy.stash.hoverRevealDebounce > .zero
        let steps = state.stash.entries.keys.sorted().map { windowID in
            stepHover(for: windowID, cursor: cursor, hasDebounce: hasDebounce, state: &state)
        }
        let requests = steps.compactMap(\.request)
        let timers = steps.compactMap(\.timer)
        return (requests.isEmpty ? [] : [.writeFrames(requests)]) + timers
    }

    public static func revealDue(windowID: CGWindowID, state: inout DesktopState) -> [DesktopEffect] {
        guard state.pendingStashReveals.remove(windowID) != nil else { return [] }
        return revealWindow(windowID, state: &state)
    }

    public static func hoveredStashedWindow(at cursor: CGPoint, state: DesktopState) -> CGWindowID? {
        state.stash.entries.keys.sorted().first { windowID in
            guard
                let entry = state.stash.entries[windowID],
                let display = state.display(id: entry.displayID) ?? state.activeDisplay,
                let rect = state.stash.stashedFrame(for: windowID, in: display.usableBounds, policy: state.policy.stash.geometry)
            else { return false }
            let hitRect = rect.insetBy(dx: -state.policy.stash.geometry.revealHysteresis, dy: -state.policy.stash.geometry.revealHysteresis)
            return hitRect.contains(cursor)
        }
    }

    public static func revealWindow(_ windowID: CGWindowID, state: inout DesktopState) -> [DesktopEffect] {
        transitionReveal(true, for: windowID, state: &state)
    }

    public static func hideWindow(_ windowID: CGWindowID, state: inout DesktopState) -> [DesktopEffect] {
        transitionReveal(false, for: windowID, state: &state)
    }

    public static func handleDrop(
        windowID _: CGWindowID,
        ontoWindowID stashedWindowID: CGWindowID,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let revealEffects = revealWindow(stashedWindowID, state: &state)
        let focusEffects: [DesktopEffect] =
            state.windows[stashedWindowID].map { target in
                PlacementTransitions.focusWindow(target, state: &state)
            } ?? []
        return revealEffects + focusEffects
    }

    // --- [ACTIVATION_AND_LIFECYCLE]

    public static func handleApplicationActivated(
        pid: pid_t,
        bundleID: String?,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        state.stash.entries.keys.sorted().flatMap { windowID -> [DesktopEffect] in
            guard let window = state.windows[windowID] else { return [] }
            let matches = window.pid == pid || (bundleID != nil && window.bundleID == bundleID)
            return switch (matches, state.policy.stash.revealOnApplicationActivate) {
                case (true, true): revealWindow(windowID, state: &state)
                case (false, _): hideWindow(windowID, state: &state)
                case (true, false): []
            }
        }
    }

    public static func restoreDeferredOnSpaceChange(state: inout DesktopState) -> [DesktopEffect] {
        guard let activeSpace = state.activeSpaceID else { return [] }
        let windows = state.windows
        let deferredRequests = drainDeferredFrames(
            matching: { windowID in windows[windowID]?.spaceID == activeSpace },
            lane: .ordinary,
            state: &state,
        )
        let commandCandidates = state.stash.persistedCommands.keys.sorted().filter { windowID in
            guard let window = state.windows[windowID] else { return false }
            return window.spaceID == activeSpace && state.stash.entries[windowID] == nil
        }
        let commandEffects = commandCandidates.flatMap { windowID -> [DesktopEffect] in
            guard let command = state.stash.persistedCommand(for: windowID) else { return [] }
            state.stash = state.stash.clearingPersistedCommand(for: windowID)
            return PlacementTransitions.execute(command, on: .window(id: windowID), state: &state)
        }
        return (deferredRequests.isEmpty ? [] : [.writeFrames(deferredRequests)]) + commandEffects
    }

    public static func restoreAllOnShutdown(state: inout DesktopState) -> [DesktopEffect] {
        let cancelEffects: [DesktopEffect] = state.pendingStashReveals.sorted().map { windowID in
            .cancelStashReveal(windowID: windowID)
        }
        state.pendingStashReveals.removeAll()
        guard state.policy.stash.restoreOnShutdown else { return cancelEffects }

        let stashedRequests: [FrameWriteRequest] = state.stash.entries.keys.sorted().compactMap { windowID in
            let result = state.stash.unstashing(windowID)
            state.stash = result.ledger.clearingPersistedCommand(for: windowID)
            state.deferredUnstashFrames.removeValue(forKey: windowID)
            guard let frame = result.restoredFrame, let window = state.windows[windowID] else { return nil }
            return restoreFrame(frame, for: window, lane: .closing, state: &state)
        }
        let deferredRequests = drainDeferredFrames(matching: { _ in true }, lane: .closing, state: &state)
        let allRequests = stashedRequests + deferredRequests
        return cancelEffects + (allRequests.isEmpty ? [] : [.writeFrames(allRequests)])
    }

    // --- [REVEAL_AND_RESTORE]

    private static func unstashEntry(
        _ windowID: CGWindowID,
        activeSpace: UInt64?,
        state: inout DesktopState,
    ) -> (request: FrameWriteRequest?, cancel: DesktopEffect?) {
        let cancel: DesktopEffect? =
            state.pendingStashReveals.remove(windowID) != nil ? .cancelStashReveal(windowID: windowID) : nil
        let result = state.stash.unstashing(windowID)
        state.stash = result.ledger.clearingPersistedCommand(for: windowID)
        guard let frame = result.restoredFrame, let window = state.windows[windowID] else {
            return (nil, cancel)
        }
        if let activeSpace, window.spaceID != activeSpace {
            state.deferredUnstashFrames[windowID] = frame
            return (nil, cancel)
        }
        state.deferredUnstashFrames.removeValue(forKey: windowID)
        return (restoreFrame(frame, for: window, lane: .ordinary, state: &state), cancel)
    }

    private static func stepHover(
        for windowID: CGWindowID,
        cursor: CGPoint,
        hasDebounce: Bool,
        state: inout DesktopState,
    ) -> (request: FrameWriteRequest?, timer: DesktopEffect?) {
        guard
            let before = state.stash.entries[windowID],
            let window = state.windows[windowID],
            let display = state.display(id: before.displayID) ?? state.display(for: window),
            let currentFrame = state.stash.stashedFrame(for: windowID, in: display.usableBounds, policy: state.policy.stash.geometry)
        else { return (nil, nil) }

        let triggerRect =
            before.isRevealed
            ? currentFrame.insetBy(dx: -state.policy.stash.geometry.revealHysteresis, dy: -state.policy.stash.geometry.revealHysteresis)
            : currentFrame
        let cursorInside = triggerRect.contains(cursor)
        let isPending = state.pendingStashReveals.contains(windowID)

        switch (before.isRevealed, cursorInside, hasDebounce, isPending) {
            case (false, true, false, _):
                state.pendingStashReveals.remove(windowID)
                return (setRevealState(true, for: windowID, window: window, display: display, state: &state), nil)
            case (false, true, true, false):
                state.pendingStashReveals.insert(windowID)
                return (nil, .scheduleStashReveal(windowID: windowID, delay: state.policy.stash.hoverRevealDebounce))
            case (false, false, _, true):
                state.pendingStashReveals.remove(windowID)
                return (nil, .cancelStashReveal(windowID: windowID))
            case (true, false, _, _):
                state.pendingStashReveals.remove(windowID)
                return (setRevealState(false, for: windowID, window: window, display: display, state: &state), nil)
            case (false, true, true, true), (false, false, _, false), (true, true, _, _):
                return (nil, nil)
        }
    }

    private static func drainDeferredFrames(
        matching predicate: (CGWindowID) -> Bool,
        lane: WriteLane,
        state: inout DesktopState,
    ) -> [FrameWriteRequest] {
        state.deferredUnstashFrames.keys.sorted().filter(predicate).compactMap { windowID in
            guard let frame = state.deferredUnstashFrames.removeValue(forKey: windowID), let window = state.windows[windowID] else {
                return nil
            }
            return restoreFrame(frame, for: window, lane: lane, state: &state)
        }
    }

    private static func restoreFrame(
        _ frame: CGRect,
        for window: WindowSnapshot,
        lane: WriteLane,
        state: inout DesktopState,
    ) -> FrameWriteRequest {
        let display = DisplayFrame.greatestOverlap(for: frame, in: state.displays)
        state.windows[window.id] = window.with { next in
            next.frame = frame
            next.displayID = display?.id ?? next.displayID
        }
        return FrameWriteRequest(windowID: window.id, pid: window.pid, targetFrame: frame, lane: lane)
    }

    private static func transitionReveal(
        _ revealed: Bool,
        for windowID: CGWindowID,
        state: inout DesktopState,
    ) -> [DesktopEffect] {
        let cancelPending: [DesktopEffect] = state.pendingStashReveals.remove(windowID) != nil ? [.cancelStashReveal(windowID: windowID)] : []
        guard
            let entry = state.stash.entries[windowID],
            entry.isRevealed != revealed,
            let window = state.windows[windowID],
            let display = state.display(id: entry.displayID) ?? state.display(for: window),
            let request = setRevealState(revealed, for: windowID, window: window, display: display, state: &state)
        else { return cancelPending }
        return cancelPending + [.writeFrames([request])]
    }

    private static func setRevealState(
        _ revealed: Bool,
        for windowID: CGWindowID,
        window: WindowSnapshot,
        display: DisplayFrame,
        state: inout DesktopState,
    ) -> FrameWriteRequest? {
        state.stash = state.stash.settingRevealed(revealed, for: windowID)
        guard let frame = state.stash.stashedFrame(for: windowID, in: display.usableBounds, policy: state.policy.stash.geometry) else {
            return nil
        }
        state.windows[windowID] = window.with { next in
            next.frame = frame
            next.displayID = display.id
        }
        return FrameWriteRequest(windowID: windowID, pid: window.pid, targetFrame: frame, lane: .ordinary)
    }
}
