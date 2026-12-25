internal import Algorithms
internal import CoreGraphics
internal import Desktop
internal import IdentifiedCollections
internal import OrderedCollections
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum StashReveal: Sendable {
    case hidden
    case pending
    case revealed
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [STASHING]

    mutating func stashWindow(_ target: WindowTarget, at edge: DisplayDirection) -> [DesktopEffect] {
        let destination = resolveWindow(for: target).flatMap { window in (displays.outermost(toward: edge, from: window.displayID) ?? display(for: window)).map { display in (window, display) } }
        return destination.map { (window: WindowSnapshot, display: Display) -> [DesktopEffect] in
            switch self.display(for: window).flatMap({ source in activeSpaceByDisplay[source.uuid] }) {
            case let space? where space != window.spaceID:
                deferredStashEdges[window.id] = edge
                return []
            case .some, nil:
                let evicted = stash.stash(
                    StashedWindow(id: window.id, edge: edge, restoredFrame: stash[id: window.id]?.restoredFrame ?? window.frame, displayID: display.id), in: display.usableBounds,
                    policy: policy.stash.geometry)
                deferredStashEdges[window.id] = nil
                deferredUnstashFrames[window.id] = nil
                let timers = ([window.id] + evicted.ids.sorted()).compactMap { id in cancelReveal(id) }
                return timers + release(evicted.restoredFrames, parking: window.id)
            }
        } ?? []
    }

    mutating func unstashWindows(at edge: DisplayDirection) -> [DesktopEffect] {
        let released = stash.filter { stashed in stashed.edge == edge }.restoredFrames
        deferredStashEdges = deferredStashEdges.filter { _, pendingEdge in pendingEdge != edge }
        let timers = forgetStash(released.keys.sorted())
        return timers + release(released)
    }

    private mutating func release(_ frames: [WindowSnapshot.ID: CGRect], parking parked: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        let homes = OrderedSet(([parked].compactMap(\.self) + frames.keys.sorted()).compactMap { id in windowMembership[id] })
        let arranged = homes.filter(isWorkspaceVisible).compactMap { key in projection(for: key) }.map(\.frames)
        let loose = frames.filter { id, _ in !arranged.contains { shown in shown[id] != nil } }
        let parking = parked.map { id in park(id, animates: false) } ?? nil
        let writes = [parking] + settle(loose, animates: true, within: Set(activeSpaceByDisplay.values))
        return written(writes) + homes.flatMap { key in reconcile(key) }
    }

    mutating func forgetStash(_ ids: [WindowSnapshot.ID]) -> [DesktopEffect] {
        ids.forEach { id in stash.remove(id: id) }
        deferredStashEdges = deferredStashEdges.filter { id, _ in !ids.contains(id) }
        deferredUnstashFrames = deferredUnstashFrames.filter { id, _ in !ids.contains(id) }
        return ids.compactMap { id in cancelReveal(id) }
    }

    mutating func restoreDeferredStash() -> [DesktopEffect] {
        let active = Set(activeSpaceByDisplay.values)
        let writes = settle(deferredUnstashFrames, animates: true, within: active)
        let replay = deferredStashEdges.sorted { lhs, rhs in lhs.key < rhs.key }.filter { id, _ in windows[id].map { window in active.contains(window.spaceID) } == true }
        let restashed = replay.flatMap { id, edge in stashWindow(.window(id: id), at: edge) }
        return written(writes) + restashed
    }

    mutating func restoreStashOnShutdown() -> [DesktopEffect] {
        let timers = pendingStashReveals.sorted().compactMap { id in cancelReveal(id) }
        let restored = policy.stash.restoreOnShutdown ? exchange(&stash, with: []).restoredFrames : nil
        let writes = restored.map { frames in settle(frames.merging(deferredUnstashFrames) { stashed, _ in stashed }, animates: false, within: nil) }
        return timers + written(writes ?? [])
    }

    private mutating func settle(_ frames: [WindowSnapshot.ID: CGRect], animates: Bool, within spaces: Set<Tagged<Space, UInt64>>?) -> [FrameWriteRequest?] {
        let (due, waiting) = frames.sorted { lhs, rhs in lhs.key < rhs.key }.partitioned { id, _ in
            switch (windows[id]?.spaceID, spaces) {
            case (let windowSpace?, let active?) where !active.isEmpty: !active.contains(windowSpace)
            case (_?, _?): false
            case (nil, _), (_, nil): false
            }
        }
        deferredUnstashFrames = deferredUnstashFrames.filter { id, _ in frames[id] == nil }.merging(waiting.map { id, frame in (id, frame) }) { _, waiting in waiting }
        return due.map { id, frame in move(id, to: frame, animates: animates) }
    }

    mutating func park(_ id: WindowSnapshot.ID, animates: Bool) -> FrameWriteRequest? {
        stash[id: id].flatMap { stashed in
            display(holding: stashed).flatMap { display in move(id, to: stashed.frame(in: display.usableBounds, policy: policy.stash.geometry), on: display, animates: animates) }
        }
    }

    private func display(holding stashed: StashedWindow<WindowSnapshot.ID>) -> Display? { display(id: stashed.displayID) ?? windows[stashed.id].flatMap { window in display(for: window) } }

    // --- [REVEAL]

    mutating func hoverStash(at cursor: CGPoint, time: Duration) -> [DesktopEffect] {
        let admitted: Duration? = lastStashHoverTimestamp.map { last in (last..<last + policy.stash.hoverThrottle).contains(time) ? nil : time } ?? time
        return admitted.map { time in
            lastStashHoverTimestamp = time
            let approach: StashReveal = policy.stash.hoverRevealDebounce > .zero ? .pending : .revealed
            return revealStash(
                stash.sorted { lhs, rhs in lhs.id < rhs.id }.compactMap { stashed in
                    display(holding: stashed).map { display in (stashed.id, stashed.isHovered(at: cursor, in: display.usableBounds, policy: policy.stash.geometry) ? approach : .hidden) }
                })
        } ?? []
    }

    mutating func revealDueStash(_ id: WindowSnapshot.ID) -> [DesktopEffect] { pendingStashReveals.remove(id).map { id in revealStash([(id, .revealed)]) } ?? [] }

    func stashedWindow(at cursor: CGPoint) -> WindowSnapshot.ID? {
        let reach = policy.stash.geometry.revealHysteresis
        return stash.filter { stashed in
            display(holding: stashed).map { display in stashed.frame(in: display.usableBounds, policy: policy.stash.geometry).insetBy(dx: -reach, dy: -reach).contains(cursor) } == true
        }.ids.min()
    }

    mutating func dropOnStash(_ id: WindowSnapshot.ID) -> [DesktopEffect] { revealStash([(id, .revealed)]) + focus(id) }

    mutating func revealStash(of pid: pid_t, bundleID: String?) -> [DesktopEffect] {
        revealStash(
            stash.ids.sorted().compactMap { id in windows[id] }.compactMap { (window: WindowSnapshot) -> (WindowSnapshot.ID, StashReveal)? in
                switch (window.pid == pid || bundleID == window.bundleID, policy.stash.revealOnApplicationActivate) {
                case (true, true): (window.id, .revealed)
                case (false, _): (window.id, .hidden)
                case (true, false): nil
                }
            })
    }

    mutating func revealStash(_ targets: [(WindowSnapshot.ID, StashReveal)]) -> [DesktopEffect] {
        let steps = targets.map { id, target in transition(id, to: target) }
        return steps.compactMap(\.timer) + written(steps.map(\.write))
    }

    private mutating func transition(_ id: WindowSnapshot.ID, to target: StashReveal) -> (timer: DesktopEffect?, write: FrameWriteRequest?) {
        let current: StashReveal =
            switch (stash[id: id]?.isRevealed, pendingStashReveals.contains(id)) {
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

    private mutating func place(_ id: WindowSnapshot.ID, revealed: Bool) -> FrameWriteRequest? {
        stash[id: id]?.isRevealed = revealed
        return park(id, animates: true)
    }

    private mutating func scheduleReveal(_ id: WindowSnapshot.ID) -> DesktopEffect {
        pendingStashReveals.insert(id)
        return .scheduleStashReveal(windowID: id, delay: policy.stash.hoverRevealDebounce)
    }

    private mutating func cancelReveal(_ id: WindowSnapshot.ID) -> DesktopEffect? { pendingStashReveals.remove(id).map(DesktopEffect.cancelStashReveal(windowID:)) }
}

extension IdentifiedArrayOf<StashedWindow<WindowSnapshot.ID>> {
    fileprivate var restoredFrames: [WindowSnapshot.ID: CGRect] { Dictionary(uniqueKeysWithValues: map { stashed in (stashed.id, stashed.restoredFrame) }) }
}
