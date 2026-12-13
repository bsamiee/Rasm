internal import Algorithms
internal import CoreGraphics
internal import Desktop
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum StashReveal: Sendable {
    case hidden
    case pending
    case revealed
}

// --- [MODELS] --------------------------------------------------------------------------

extension DesktopState {
    // --- [STASHING]

    mutating func stashWindow(_ target: WindowTarget, at edge: DisplayDirection) -> [DesktopEffect] {
        let destination = resolveWindow(for: target).flatMap { window in
            (DisplayFrame.outerEdgeDisplay(for: edge, in: displays, from: window.displayID) ?? display(for: window)).map { display in (window, display) }
        }
        return destination.map { (window: WindowSnapshot, display: DisplayFrame) -> [DesktopEffect] in
            switch self.display(for: window).flatMap({ source in activeSpaceByDisplay[source.uuid] }) {
            case let space? where space != window.spaceID:
                deferredStashEdges[window.id] = edge
                return []
            case .some, nil:
                let stashed = stash.stashing(window.id, edge: edge, restoredFrame: stash.entries[window.id]?.restoredFrame ?? window.frame, on: display, policy: policy.stash.geometry)
                stash = stashed.ledger
                deferredStashEdges[window.id] = nil
                deferredUnstashFrames[window.id] = nil
                let timers = ([window.id] + stashed.evicted.keys.sorted()).compactMap { id in cancelReveal(id) }
                let writes = settle(stashed.evicted.mapValues(\.restoredFrame), lane: .ordinary, within: Set(activeSpaceByDisplay.values)) + [park(window.id, lane: .park)]
                return timers + written(writes)
            }
        } ?? []
    }

    mutating func unstashWindows(at edge: DisplayDirection) -> [DesktopEffect] {
        let released = stash.entries.filter { _, entry in entry.edge == edge }.mapValues(\.restoredFrame)
        deferredStashEdges = deferredStashEdges.filter { _, pendingEdge in pendingEdge != edge }
        let timers = forgetStash(released.keys.sorted())
        let writes = settle(released, lane: .ordinary, within: Set(activeSpaceByDisplay.values))
        return timers + written(writes)
    }

    mutating func forgetStash(_ ids: [WindowSnapshot.ID]) -> [DesktopEffect] {
        stash = ids.reduce(stash) { ledger, id in ledger.unstashing(id).ledger }
        deferredStashEdges = deferredStashEdges.filter { id, _ in !ids.contains(id) }
        deferredUnstashFrames = deferredUnstashFrames.filter { id, _ in !ids.contains(id) }
        return ids.compactMap { id in cancelReveal(id) }
    }

    mutating func restoreDeferredStash() -> [DesktopEffect] {
        let active = Set(activeSpaceByDisplay.values)
        let writes = settle(deferredUnstashFrames, lane: .ordinary, within: active)
        let replay = deferredStashEdges.sorted { lhs, rhs in lhs.key < rhs.key }.filter { id, _ in windows[id].map { window in active.contains(window.spaceID) } == true }
        let restashed = replay.flatMap { id, edge in stashWindow(.window(id: id), at: edge) }
        return written(writes) + restashed
    }

    mutating func restoreStashOnShutdown() -> [DesktopEffect] {
        let timers = pendingStashReveals.sorted().compactMap { id in cancelReveal(id) }
        let lane: WriteLane? = policy.stash.restoreOnShutdown ? .closing : nil
        let writes = lane.map { lane in
            settle(exchange(&stash, with: StashLedger()).entries.mapValues(\.restoredFrame).merging(deferredUnstashFrames) { stashed, _ in stashed }, lane: lane, within: nil)
        }
        return timers + written(writes ?? [])
    }

    mutating func park(_ id: WindowSnapshot.ID, lane: WriteLane) -> FrameWriteRequest? { stashPlacement(id).flatMap { placement in move(id, to: placement.frame, on: placement.display, lane: lane) } }

    // --- [REVEAL]

    mutating func hoverStash(at cursor: CGPoint, time: Duration) -> [DesktopEffect] {
        let admitted: Duration? = lastStashHoverTimestamp.map { last in (last..<last + policy.stash.hoverThrottle).contains(time) ? nil : time } ?? time
        return admitted.map { time in
            lastStashHoverTimestamp = time
            let hysteresis = policy.stash.geometry.revealHysteresis
            let approach: StashReveal = policy.stash.hoverRevealDebounce > .zero ? .pending : .revealed
            return revealStash(
                stash.entries.keys.sorted().compactMap { id in
                    stashPlacement(id).map { placement -> (WindowSnapshot.ID, StashReveal) in
                        let reach = placement.revealed ? hysteresis : 0
                        return (id, placement.frame.insetBy(dx: -reach, dy: -reach).contains(cursor) ? approach : .hidden)
                    }
                })
        } ?? []
    }

    mutating func revealDueStash(_ id: WindowSnapshot.ID) -> [DesktopEffect] { pendingStashReveals.remove(id).map { id in revealStash([(id, .revealed)]) } ?? [] }

    mutating func revealStash(of pid: pid_t, bundleID: String?) -> [DesktopEffect] {
        revealStash(
            stash.entries.keys.sorted().compactMap { id in windows[id] }.compactMap { (window: WindowSnapshot) -> (WindowSnapshot.ID, StashReveal)? in
                switch (window.pid == pid || bundleID == window.bundleID, policy.stash.revealOnApplicationActivate) {
                case (true, true): (window.id, .revealed)
                case (false, _): (window.id, .hidden)
                case (true, false): nil
                }
            })
    }

    mutating func dropOnStash(_ id: WindowSnapshot.ID) -> [DesktopEffect] { revealStash([(id, .revealed)]) + focus(id) }

    func stashedWindow(at cursor: CGPoint) -> WindowSnapshot.ID? {
        let reach = policy.stash.geometry.revealHysteresis
        return stash.entries.keys.sorted().first { id in stashPlacement(id)?.frame.insetBy(dx: -reach, dy: -reach).contains(cursor) == true }
    }

    // --- [TRANSITIONS]

    mutating func revealStash(_ targets: [(WindowSnapshot.ID, StashReveal)]) -> [DesktopEffect] {
        let steps = targets.map { id, target in transition(id, to: target) }
        return steps.compactMap(\.timer) + written(steps.map(\.write))
    }

    private mutating func transition(_ id: WindowSnapshot.ID, to target: StashReveal) -> (timer: DesktopEffect?, write: FrameWriteRequest?) {
        let current: StashReveal =
            switch (stash.entries[id]?.isRevealed, pendingStashReveals.contains(id)) {
            case (true?, _): .revealed
            case (false?, true), (nil, true): .pending
            case (false?, false), (nil, false): .hidden
            }
        return switch (current, target) {
        case (.hidden, .hidden), (.pending, .pending), (.revealed, .revealed), (.revealed, .pending): (nil, nil)
        case (.hidden, .pending): (scheduleReveal(id), nil)
        case (.pending, .hidden): (cancelReveal(id), nil)
        case (.pending, .revealed): (cancelReveal(id), place(id, revealed: true))
        case (.hidden, .revealed): (nil, place(id, revealed: true))
        case (.revealed, .hidden): (nil, place(id, revealed: false))
        }
    }

    private mutating func scheduleReveal(_ id: WindowSnapshot.ID) -> DesktopEffect {
        pendingStashReveals.insert(id)
        return .scheduleStashReveal(windowID: id, delay: policy.stash.hoverRevealDebounce)
    }

    private mutating func cancelReveal(_ id: WindowSnapshot.ID) -> DesktopEffect? { pendingStashReveals.remove(id).map(DesktopEffect.cancelStashReveal(windowID:)) }

    // --- [FRAMES]

    private func stashPlacement(_ id: WindowSnapshot.ID) -> (display: DisplayFrame, frame: CGRect, revealed: Bool)? {
        switch (stash.entries[id], windows[id]) {
        case (let entry?, let window?):
            (display(id: entry.displayID) ?? display(for: window)).flatMap { display in
                stash.stashedFrame(for: id, in: display.usableBounds, policy: policy.stash.geometry).map { frame in (display, frame, entry.isRevealed) }
            }
        case (nil, _), (_, nil): nil
        }
    }

    private mutating func place(_ id: WindowSnapshot.ID, revealed: Bool) -> FrameWriteRequest? {
        stash = stash.settingRevealed(revealed, for: id)
        return park(id, lane: .ordinary)
    }

    private mutating func settle(_ frames: [WindowSnapshot.ID: CGRect], lane: WriteLane, within spaces: Set<Tagged<Space, UInt64>>?) -> [FrameWriteRequest?] {
        let (due, waiting) = frames.sorted { lhs, rhs in lhs.key < rhs.key }.partitioned { id, _ in
            switch (windows[id]?.spaceID, spaces) {
            case (let windowSpace?, let active?) where !active.isEmpty: !active.contains(windowSpace)
            case (_?, _?): false
            case (nil, _), (_, nil): false
            }
        }
        deferredUnstashFrames = deferredUnstashFrames.filter { id, _ in frames[id] == nil }.merging(waiting.map { id, frame in (id, frame) }) { _, waiting in waiting }
        return due.map { id, frame in move(id, to: frame, lane: lane) }
    }
}
