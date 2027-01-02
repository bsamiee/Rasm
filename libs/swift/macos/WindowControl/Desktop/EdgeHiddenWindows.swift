internal import Containers
internal import CoreGraphics
internal import Desktop
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum EdgeReveal: Sendable {
    case hidden
    case pending
    case revealed
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [HIDING]

    mutating func hideAtEdge(_ window: WindowSnapshot, at edge: Direction, on destination: Display.ID? = nil) -> [DesktopEffect] {
        let source = display(for: window)
        let deferred = source.map { !window.nativeMembershipConfirmed || activeSpaceByDisplay[$0.uuid] != window.spaceID } == true
        managed[window.id, default: ManagedWindow()].pendingEdge = deferred ? EdgeDestination(edge: edge, displayID: destination) : nil
        return deferred
            ? []
            : source.map { source in
                let screen = destination.flatMap(display(id:)) ?? displays.outermost(toward: edge, from: window.displayID, minimumOverlap: policy.minimumEdgeOverlap) ?? source
                let entry = EdgeHiddenWindow(id: window.id, edge: edge, restoredFrame: edgeHidden[id: window.id]?.restoredFrame ?? window.frame, displayID: screen.id)
                let evicted = edgeHidden.hide(entry, in: screen.usableBounds, policy: policy.edgeHiding.geometry)
                managed[window.id]?.releaseFrame = nil
                ([window.id] + evicted.ids).forEach { id in managed[id]?.awaitsReveal = false }
                return release(evicted.restoredFrames, hiding: window.id)
            } ?? []
    }

    mutating func restoreFromEdge(_ edge: Direction? = nil, on display: Display.ID? = nil) -> [DesktopEffect] {
        let released = edgeHidden.filter { entry in (edge ?? entry.edge, display ?? entry.displayID) == (entry.edge, entry.displayID) }.restoredFrames
        let deferred = managed.filter { id, window in
            window.pendingEdge.map { pending in (edge ?? pending.edge) == pending.edge && (display == nil || (pending.displayID ?? windows[id]?.displayID) == display) } == true
        }
        deferred.keys.forEach { id in managed[id]?.pendingEdge = nil }
        forgetEdgeHidden(released.keys)
        return release(released)
    }

    private mutating func release(_ frames: [WindowSnapshot.ID: CGRect], hiding id: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        let homes = OrderedSet(([id].compactMap(\.self) + frames.keys.sorted()).compactMap { id in managed[id]?.home })
        let arranged = Set(homes.filter(isWorkspaceVisible).compactMap { key in projection(for: key) }.flatMap(\.frames.keys))
        let loose = frames.filter { id, _ in !arranged.contains(id) }
        let writes = [id.flatMap { id in moveToEdge(id, animates: false) }] + settle(loose, animates: true, within: Set(activeSpaceByDisplay.values))
        return written(writes) + homes.flatMap { key in reconcile(key) }
    }

    mutating func forgetEdgeHidden(_ ids: some Sequence<WindowSnapshot.ID>) {
        ids.forEach { id in
            edgeHidden.remove(id: id)
            managed[id] = managed[id]?.with { window in (window.pendingEdge, window.releaseFrame, window.awaitsReveal) = (nil, nil, false) }
        }
    }

    mutating func restoreDeferredEdgeHidden() -> [DesktopEffect] {
        let active = Set(activeSpaceByDisplay.values)
        let writes = settle(managed.compactMapValues(\.releaseFrame), animates: true, within: active)
        let pending = managed.compactMapValues(\.pendingEdge).sorted { lhs, rhs in lhs.key < rhs.key }
        let ready = pending.compactMap { id, destination in
            windows[id].flatMap { window in window.nativeMembershipConfirmed && active.contains(window.spaceID) ? (window: window, destination: destination) : nil }
        }
        return written(writes) + ready.flatMap { window, destination in hideAtEdge(window, at: destination.edge, on: destination.displayID) }
    }

    mutating func restoreEdgeHiddenOnShutdown() -> [DesktopEffect] {
        managed.keys.forEach { id in managed[id]?.awaitsReveal = false }
        let frames = policy.edgeHiding.restoreOnShutdown ? exchange(&edgeHidden, with: []).restoredFrames : nil
        let restored = frames.map { $0.merging(managed.compactMapValues(\.releaseFrame)) { hidden, _ in hidden } }
        return written(settle(restored ?? [:], animates: false))
    }

    private mutating func settle(_ frames: [WindowSnapshot.ID: CGRect], animates: Bool, within spaces: Set<Tagged<Space, UInt64>>? = nil) -> [FrameWriteRequest?] {
        frames.sorted { lhs, rhs in lhs.key < rhs.key }.map { id, frame in
            let isDeferred = windows[id].flatMap { window in spaces.map { active in !window.nativeMembershipConfirmed || !active.contains(window.spaceID) } } == true
            managed[id, default: ManagedWindow()].releaseFrame = isDeferred ? frame : nil
            return isDeferred ? nil : move(id, to: frame, animates: animates)
        }
    }

    mutating func moveToEdge(_ id: WindowSnapshot.ID, animates: Bool) -> FrameWriteRequest? {
        edgeHidden[id: id].flatMap { entry in
            display(holding: entry).flatMap { display in move(id, to: entry.frame(in: display.usableBounds, policy: policy.edgeHiding.geometry), on: display, animates: animates) }
        }
    }

    private func display(holding entry: EdgeHiddenWindow<WindowSnapshot.ID>) -> Display? { display(id: entry.displayID) ?? windows[entry.id].flatMap { window in display(for: window) } }

    // --- [REVEAL]

    private func isHovered(_ entry: EdgeHiddenWindow<WindowSnapshot.ID>, at cursor: CGPoint) -> Bool {
        display(holding: entry).map { display in entry.isHovered(at: cursor, in: display.usableBounds, policy: policy.edgeHiding.geometry) } == true
    }

    func edgeHiddenWindow(at cursor: CGPoint) -> WindowSnapshot.ID? { edgeHidden.lazy.filter { entry in isHovered(entry, at: cursor) }.map(\.id).min() }

    mutating func hoverAtEdge(at cursor: CGPoint, time: Duration) -> [DesktopEffect] {
        let isThrottled = lastEdgeHoverTimestamp.map { last in (last..<last + policy.edgeHiding.hoverThrottle).contains(time) } == true
        lastEdgeHoverTimestamp = isThrottled ? lastEdgeHoverTimestamp : time
        let approach: EdgeReveal = policy.edgeHiding.hoverRevealDebounce > .zero ? .pending : .revealed
        let entries = isThrottled ? [] : edgeHidden.sorted { lhs, rhs in lhs.id < rhs.id }
        return revealAtEdge(entries.map { entry in (entry.id, isHovered(entry, at: cursor) ? approach : .hidden) })
    }

    mutating func revealDueAtEdge(_ id: WindowSnapshot.ID) -> [DesktopEffect] { revealAtEdge(managed[id]?.awaitsReveal == true ? [(id, .revealed)] : []) }

    mutating func revealAtEdge(of pid: pid_t, process: ProcessInstance? = nil, bundleID: String?) -> [DesktopEffect] {
        let active: EdgeReveal? = policy.edgeHiding.revealOnApplicationActivate ? .revealed : nil
        return revealAtEdge(
            edgeHidden.ids.sorted().compactMap { id in windows[id] }.compactMap { window in
                let isActive = window.pid == pid && (process == nil || window.process == process) || !window.bundleID.isEmpty && bundleID == window.bundleID
                return (isActive ? active : .hidden).map { reveal in (window.id, reveal) }
            })
    }

    mutating func revealAtEdge(_ targets: [(WindowSnapshot.ID, EdgeReveal)]) -> [DesktopEffect] { written(targets.map { id, target in transition(id, to: target) }) }

    private mutating func transition(_ id: WindowSnapshot.ID, to target: EdgeReveal) -> FrameWriteRequest? {
        edgeHidden[id: id].flatMap { entry in
            let isRevealed = target == .revealed || target == .pending && entry.isRevealed
            managed[id, default: ManagedWindow()].awaitsReveal = target == .pending && !isRevealed
            edgeHidden[id: id]?.isRevealed = isRevealed
            return entry.isRevealed == isRevealed ? nil : moveToEdge(id, animates: true)
        }
    }
}

extension IdentifiedArrayOf<EdgeHiddenWindow<WindowSnapshot.ID>> {
    fileprivate var restoredFrames: [WindowSnapshot.ID: CGRect] { Dictionary(uniqueKeysWithValues: map { entry in (entry.id, entry.restoredFrame) }) }
}
