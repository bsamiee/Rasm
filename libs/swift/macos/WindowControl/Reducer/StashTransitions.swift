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

    mutating func stashWindow(_ target: WindowTarget, at edge: Direction) -> [DesktopEffect] {
        let destination = resolveWindow(for: target).flatMap { window in (displays.outermost(toward: edge, from: window.displayID) ?? display(for: window)).map { display in (window, display) } }
        return destination.map { (window: WindowSnapshot, display: Display) -> [DesktopEffect] in
            switch self.display(for: window).flatMap({ source in activeSpaceByDisplay[source.uuid] }) {
            case window.spaceID where window.nativeMembershipConfirmed:
                let evicted = stash.stash(
                    StashedWindow(id: window.id, edge: edge, restoredFrame: stash[id: window.id]?.restoredFrame ?? window.frame, displayID: display.id), in: display.usableBounds,
                    policy: policy.stash.geometry)
                managed[window.id]?.pendingEdge = nil
                managed[window.id]?.releaseFrame = nil
                ([window.id] + evicted.ids).forEach { id in managed[id]?.awaitsReveal = false }
                return release(evicted.restoredFrames, parking: window.id)
            default:
                managed[window.id, default: ManagedWindow()].pendingEdge = edge
                return []
            }
        } ?? []
    }

    mutating func unstashWindows(at edge: Direction) -> [DesktopEffect] {
        let released = stash.filter { stashed in stashed.edge == edge }.restoredFrames
        managed.filter { _, window in window.pendingEdge == edge }.keys.forEach { id in managed[id]?.pendingEdge = nil }
        forgetStash(Array(released.keys))
        return release(released)
    }

    private mutating func release(_ frames: [WindowSnapshot.ID: CGRect], parking parked: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        let homes = OrderedSet(([parked].compactMap(\.self) + frames.keys.sorted()).compactMap { id in managed[id]?.home })
        let arranged = homes.filter(isWorkspaceVisible).compactMap { key in projection(for: key) }.map(\.frames)
        let loose = frames.filter { id, _ in !arranged.contains { shown in shown[id] != nil } }
        let parking = parked.flatMap { id in park(id, animates: false) }
        let writes = [parking] + settle(loose, animates: true, within: Set(activeSpaceByDisplay.values))
        return written(writes) + homes.flatMap { key in reconcile(key) }
    }

    mutating func forgetStash(_ ids: [WindowSnapshot.ID]) {
        ids.forEach { id in
            stash.remove(id: id)
            managed[id]?.pendingEdge = nil
            managed[id]?.releaseFrame = nil
            managed[id]?.awaitsReveal = false
        }
    }

    mutating func restoreDeferredStash() -> [DesktopEffect] {
        let active = Set(activeSpaceByDisplay.values)
        let writes = settle(releaseFrames, animates: true, within: active)
        let replay = managed.compactMapValues(\.pendingEdge).filter { id, _ in windows[id].map { window in window.nativeMembershipConfirmed && active.contains(window.spaceID) } == true }.sorted {
            lhs, rhs in lhs.key < rhs.key
        }
        let restashed = replay.flatMap { id, edge in stashWindow(.window(id: id), at: edge) }
        return written(writes) + restashed
    }

    mutating func restoreStashOnShutdown() -> [DesktopEffect] {
        managed.keys.forEach { id in managed[id]?.awaitsReveal = false }
        let restored = policy.stash.restoreOnShutdown ? exchange(&stash, with: []).restoredFrames : nil
        let writes = restored.map { frames in settle(frames.merging(releaseFrames) { stashed, _ in stashed }, animates: false, within: nil) }
        return written(writes ?? [])
    }

    private mutating func settle(_ frames: [WindowSnapshot.ID: CGRect], animates: Bool, within spaces: Set<Tagged<Space, UInt64>>?) -> [FrameWriteRequest?] {
        let (due, waiting) = frames.sorted { lhs, rhs in lhs.key < rhs.key }.partitioned { id, _ in
            switch (windows[id], spaces) {
            case (let window?, let active?): !window.nativeMembershipConfirmed || !active.contains(window.spaceID)
            case (nil, _), (_, nil): false
            }
        }
        frames.keys.forEach { id in managed[id]?.releaseFrame = nil }
        waiting.forEach { id, frame in managed[id, default: ManagedWindow()].releaseFrame = frame }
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

    mutating func revealDueStash(_ id: WindowSnapshot.ID) -> [DesktopEffect] { managed[id]?.awaitsReveal == true ? revealStash([(id, .revealed)]) : [] }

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

    mutating func revealStash(_ targets: [(WindowSnapshot.ID, StashReveal)]) -> [DesktopEffect] { written(targets.map { id, target in transition(id, to: target) }) }

    private mutating func transition(_ id: WindowSnapshot.ID, to target: StashReveal) -> FrameWriteRequest? {
        let current: StashReveal =
            switch (stash[id: id]?.isRevealed, managed[id]?.awaitsReveal == true) {
            case (true?, _): .revealed
            case (false?, true), (nil, true): .pending
            case (false?, false), (nil, false): .hidden
            }
        switch target {
        case .pending where current == .hidden: managed[id, default: ManagedWindow()].awaitsReveal = true
        case .hidden, .revealed: managed[id]?.awaitsReveal = false
        case .pending: ()
        }
        return switch (current, target) {
        case (.hidden, .revealed), (.pending, .revealed): place(id, revealed: true)
        case (.revealed, .hidden): place(id, revealed: false)
        case (.hidden, .hidden), (.hidden, .pending), (.pending, .hidden), (.pending, .pending), (.revealed, .pending), (.revealed, .revealed): nil
        }
    }

    private mutating func place(_ id: WindowSnapshot.ID, revealed: Bool) -> FrameWriteRequest? {
        stash[id: id]?.isRevealed = revealed
        return park(id, animates: true)
    }
}

extension IdentifiedArrayOf<StashedWindow<WindowSnapshot.ID>> {
    fileprivate var restoredFrames: [WindowSnapshot.ID: CGRect] { Dictionary(uniqueKeysWithValues: map { stashed in (stashed.id, stashed.restoredFrame) }) }
}
