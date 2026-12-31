internal import CasePathsCore
internal import Containers
internal import CoreGraphics
public import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
public import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum LayoutMode: String, Hashable, Codable, Sendable, CaseIterable {
    case float
    case bsp
    case dwindle
    case containers
    case strip
}

public enum VirtualWorkspace: Sendable {}

@MemberwiseInit(.public) public struct LogicalWorkspaceKey: Hashable, Codable, Sendable {
    public let surface: ZoneSurfaceKey
    public let slot: Tagged<VirtualWorkspace, Int>
}

public struct WorkspaceSnapshot: Identifiable, Equatable, Codable, Sendable {
    public let id: LogicalWorkspaceKey
    public let mode: LayoutMode
    public let windowIDs: [WindowSnapshot.ID]
    public let isVisible: Bool
}

struct WorkspaceActivation: Equatable, Sendable {
    let destination: LogicalWorkspaceKey
    let display: Display
    let origin: Tagged<Space, UInt64>?
    let window: WindowSnapshot?
}

enum LayoutHistoryDirection: Sendable {
    case undo
    case redo
}

struct LogicalWorkspace: Editable, Equatable, Sendable {
    struct Layout: Equatable, Sendable {
        var mode: LayoutMode?
        var tiling: TilingWorkspace<WindowSnapshot.ID>
        var strip: StripWorkspace<WindowSnapshot.ID>
    }

    var mode: LayoutMode?
    var tiling: TilingWorkspace<WindowSnapshot.ID>
    var strip: StripWorkspace<WindowSnapshot.ID>
    var undo: [Layout] = []
    var redo: [Layout] = []
    var focused: WindowSnapshot.ID?
    var stripMotion: StripMotion?
    var nextStripColumn: UInt64 = 1
    var motionRevision: UInt64 = 0

    init(policy: DesktopPolicy) {
        tiling = TilingWorkspace(stackLimit: policy.maximumTileStack)
        strip = StripWorkspace(in: .zero, policy: policy.strip)
    }

    var layout: Layout {
        get { Layout(mode: mode, tiling: tiling, strip: strip) }
        set { (mode, tiling, strip) = (newValue.mode, newValue.tiling, newValue.strip) }
    }

    var settled: Self { with { workspace in workspace.stripMotion = nil } }

    func mapLayouts(_ edit: (Layout) -> Layout) -> Self {
        with { workspace in (workspace.layout, workspace.undo, workspace.redo, workspace.stripMotion) = (edit(layout), undo.map(edit), redo.map(edit), nil) }
    }

    func recording(before previous: Layout, depth: Int) -> Self {
        previous == layout ? self : with { workspace in (workspace.undo, workspace.redo) = (Array((undo + [previous]).suffix(max(0, depth))), []) }
    }

    func stepping(_ direction: LayoutHistoryDirection) -> Self? {
        let (source, destination): (WritableKeyPath<Self, [Layout]>, WritableKeyPath<Self, [Layout]>) =
            switch direction {
            case .undo: (\.undo, \.redo)
            case .redo: (\.redo, \.undo)
            }
        return self[keyPath: source].last.map { restored in
            settled.with { next in
                next.layout = restored
                next[keyPath: source].removeLast()
                next[keyPath: destination].append(layout)
            }
        }
    }

    mutating func allocateColumnID() -> UUID {
        defer { nextStripColumn += 1 }
        return unsafe UUID(uuid: unsafeBitCast(SIMD2<UInt64>(0, nextStripColumn.bigEndian), to: uuid_t.self))
    }
}

struct WorkspaceProjection {
    let display: Display
    let bounds: CGRect
    let tree: TilingNode<WindowSnapshot.ID>?
    let solution: TilingNode<WindowSnapshot.ID>.Layout?
    let strip: StripWorkspace<WindowSnapshot.ID>?
    let stripGeometry: StripWorkspace<WindowSnapshot.ID>.Geometry?
    let frames: [WindowSnapshot.ID: CGRect]
    let floatingFrames: [WindowSnapshot.ID: CGRect]
    let backgroundTabs: [WindowSnapshot.ID: WindowSnapshot.ID]
    let nativeTabs: Set<WindowSnapshot.ID>
    let offscreen: Set<WindowSnapshot.ID>

    var temporarilyParked: Set<WindowSnapshot.ID> { offscreen.union(backgroundTabs.keys) }
    subscript(_ id: WindowSnapshot.ID) -> CGRect? { frames[id] ?? floatingFrames[id] }
}

private struct NativeTabGroup: Hashable {
    let pid: pid_t
    let process: ProcessInstance?
    let group: String
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [COMMANDS]

    mutating func perform(_ command: WorkspaceCommand, on window: WindowSnapshot?) -> [DesktopEffect] {
        switch command {
        case .capture(let name, let id): captureWorkspaceLayout(named: name, id: id)
        case .editCapture(let name, let id): beginWorkspaceCapture(named: name, id: id)
        case .apply(let id): workspaceLayouts[id].map { layout in applyWorkspaceLayout(layout) } ?? []
        case .applyNamed(let name): workspaceLayout(named: name).map { layout in applyWorkspaceLayout(layout) } ?? []
        case .save(let layout): saveWorkspaceLayout(layout)
        case .delete(let id): workspaceLayouts.removeValue(forKey: id).map { _ in [DesktopEffect.deleteWorkspaceLayout(id: id)] } ?? []
        case .undoLayout: rewindWorkspaceLayout(.undo)
        case .redoLayout: rewindWorkspaceLayout(.redo)
        case .switchTo(let slot, let surface): (surface ?? activeDisplay.map(surfaceKey(for:))).map { destination in activateWorkspace(LogicalWorkspaceKey(surface: destination, slot: slot)) } ?? []
        case .toggleScratchpad(let name): toggleScratchpad(named: name)
        case .setLayoutMode(let target, let mode): workspaceKey(for: target).map { key in setLayoutMode(mode, for: key) } ?? []
        case .moveWindow(let workspace): window.map { window in moveWorkspaceWindow(window, to: workspace) } ?? []
        }
    }

    // --- [KEYS]

    var activeWorkspace: LogicalWorkspaceKey? {
        activeDisplay.flatMap { display in activeSpaceByDisplay[display.uuid].map { space in workspaceKey(on: ZoneSurfaceKey(displayUUID: display.uuid, spaceID: space)) } }
    }

    var workspaceKeys: Set<LogicalWorkspaceKey> {
        let current = activeSpaceByDisplay.map { display, space in ZoneSurfaceKey(displayUUID: display, spaceID: space) }
        return Set(layoutWorkspaces.keys).union(managed.values.compactMap(\.home)).union(managedSurfaces.union(current).map(workspaceKey(on:)))
    }

    func workspaceKey(for target: WorkspaceTarget) -> LogicalWorkspaceKey? {
        switch target {
        case .active: activeWorkspace
        case .space(let id): workspaceKey(for: id)
        case .logical(let key): key
        }
    }

    func workspaceKey(on surface: ZoneSurfaceKey) -> LogicalWorkspaceKey { LogicalWorkspaceKey(surface: surface, slot: activeWorkspaceSlots[surface] ?? 1) }

    func workspaceKey(for spaceID: Tagged<Space, UInt64>?, on preferred: Display? = nil, slot: Tagged<VirtualWorkspace, Int>? = nil) -> LogicalWorkspaceKey? {
        spaceID.flatMap { id in
            let screen =
                [preferred, activeDisplay].compactMap(\.self).first { display in activeSpaceByDisplay[display.uuid] == id } ?? displays.first { display in activeSpaceByDisplay[display.uuid] == id }
                ?? windows.values.lazy.filter { window in window.spaceID == id }.min(by: Self.precedes).flatMap { window in display(id: window.displayID) }
            let hint = (preferred ?? activeDisplay).map { display in ZoneSurfaceKey(displayUUID: display.uuid, spaceID: id) }
            let known: ZoneSurfaceKey? =
                switch (screen, hint) {
                case (let screen?, _): ZoneSurfaceKey(displayUUID: screen.uuid, spaceID: id)
                case (nil, let hint?) where managedSurfaces.contains(hint): hint
                default: workspaceKeys.lazy.map(\.surface).filter { surface in surface.spaceID == id }.min { lhs, rhs in lhs.displayUUID.uuidString < rhs.displayUUID.uuidString }
                }
            return known.map { surface in slot.map { slot in LogicalWorkspaceKey(surface: surface, slot: slot) } ?? workspaceKey(on: surface) }
        }
    }

    func workspaceKey(for window: WindowSnapshot) -> LogicalWorkspaceKey? {
        let home = managed[window.id]?.home
        let surface = workspaceSurface(for: window)
        return switch (home, surface) {
        case _ where !window.nativeMembershipConfirmed: nil
        case (let key?, _) where managed[window.id]?.isParked == true || stash[id: window.id] != nil: key
        case (let key?, let observed?) where key.surface == observed: key
        case (_, let observed?): workspaceKey(on: observed)
        case (let key?, nil): key
        case (nil, nil): display(for: window).map { display in workspaceKey(on: ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID)) }
        }
    }

    func workspaceSurface(for window: WindowSnapshot) -> ZoneSurfaceKey? { display(id: window.displayID).map { display in ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID) } }

    func accepts(_ key: LogicalWorkspaceKey) -> Bool {
        let surface = key.surface
        return key.slot > 0 && surface.spaceID != 0 && display(uuid: surface.displayUUID)?.isRetired == false
            && (managedSurfaces.contains(surface) || managedSurfaces.isEmpty && activeSpaceByDisplay[surface.displayUUID] == surface.spaceID)
    }

    func layoutMode(for key: LogicalWorkspaceKey?) -> LayoutMode { key.flatMap { key in layoutWorkspaces[key]?.mode } ?? policy.defaultLayoutMode }
    func isWorkspaceVisible(_ key: LogicalWorkspaceKey) -> Bool { activeSpaceByDisplay[key.surface.displayUUID] == key.surface.spaceID && workspaceKey(on: key.surface) == key }

    // --- [MEMBERSHIP]

    func workspaceMembers(_ key: LogicalWorkspaceKey) -> [WindowSnapshot] { windows.values.filter { window in workspaceKey(for: window) == key }.sorted(by: Self.precedes) }

    func workspaceMembershipSource(for window: WindowSnapshot) -> LogicalWorkspaceKey? {
        let sharesNativeTab =
            window.tabGroupID.map { group in windows.values.contains { other in other.id != window.id && (other.pid, other.process, other.tabGroupID) == (window.pid, window.process, group) } }
            ?? false
        return window.isVisible && !window.isFullscreen && !window.isSticky && stash[id: window.id] == nil && !isScratchpad(window.id) && !sharesNativeTab ? workspaceKey(for: window) : nil
    }

    mutating func moveWorkspaceWindow(_ window: WindowSnapshot, to destination: LogicalWorkspaceKey, after transfer: Result<WindowRecord, WindowServerError>? = nil) -> [DesktopEffect] {
        let id = window.id
        switch (workspaceMembershipSource(for: window), display(uuid: destination.surface.displayUUID)) {
        case (let source?, let target?) where source != destination && accepts(destination):
            let sourceDisplay = display(uuid: source.surface.displayUUID)
            let relocating = source.surface.displayUUID != destination.surface.displayUUID
            let crossing = source.surface.spaceID != destination.surface.spaceID
            let frame =
                switch sourceDisplay {
                case _ where !relocating: window.frame
                case let original?:
                    WindowPlacement(.proportional(from: original.usableBounds), in: target.usableBounds, current: window.frame, minimumSize: policy.minimumWindowSize)?.frame
                        ?? window.frame.clamped(to: target.usableBounds, minSize: policy.minimumWindowSize)
                case nil: window.frame.clamped(to: target.usableBounds, minSize: policy.minimumWindowSize)
                }
            let existingFocus = focusedWindowID
            let parked = managed[id]?.isParked == true
            let arrival = window.with { current in (current.displayID, current.spaceID, current.frame) = (target.id, destination.surface.spaceID, frame) }
            var proposed = self
            proposed.pendingActivation = nil
            proposed.rehome(id, to: destination)
            proposed.windows[id] = arrival
            proposed.zoneTabs = zoneTabs.compactMapValues { group in group.retaining { member in member != id } }
            proposed.seed([arrival], in: destination)
            proposed.layoutWorkspaces[destination] = proposed.layoutWorkspaces[destination].map { workspace in
                existingFocus == id ? proposed.rememberingLayoutFocus(id, in: workspace, on: destination) : workspace
            }
            let revealsArrival = isWorkspaceVisible(destination) && proposed.isProjectedVisible(arrival)
            let transferring: Bool
            switch transfer {
            case nil where crossing && revealsArrival && !parked: return [.moveWindowToSpace(window: window, source: source.surface.spaceID, destination: destination)]
            case nil: transferring = crossing
            case .success(let observed)? where window.matches(observed) && observed.spaceIDs == [destination.surface.spaceID]: transferring = false
            case .failure(.windowServer(let status))? where status.code == .notImplemented: transferring = true
            case .failure(.cancelled)?: return []
            case .failure?, .success?:
                windows[id]?.nativeMembershipConfirmed = false
                return []
            }
            self = proposed
            let parking: Set<WindowSnapshot.ID> =
                switch (transferring, parked, revealsArrival) {
                case (true, _, _), (false, false, false): [id]
                default: []
                }
            let bounds = (sourceDisplay ?? display(for: window) ?? target).bounds
            let departure = parking.isEmpty ? [] : [DesktopEffect.parkWindow(window: window, displayBounds: bounds, requiringSpace: transferring)]
            let sourceActive = workspaceKey(on: source.surface)
            let affected = OrderedSet([sourceActive, workspaceKey(on: destination.surface)])
            let moved: Set<WindowSnapshot.ID> =
                switch (relocating, transfer?.success) {
                case (true, _): [id]
                case (false, let observed?) where observed.bounds != frame: [id]
                default: []
                }
            let settled = affected.flatMap { key in reconcile(key, afterParking: parking, relocating: moved) }
            let focusing: [DesktopEffect]
            switch existingFocus.flatMap({ selected in windows[selected] }) {
            case let current? where (current.id == id && !revealsArrival) || !isProjectedVisible(current):
                let members = workspaceMembers(sourceActive)
                let shown = projection(for: sourceActive, members: members)
                let fallback =
                    members.first { candidate in candidate.id != current.id && isProjectedVisible(candidate, in: sourceActive, using: shown) }
                    ?? frontmostWindow.flatMap { candidate in candidate.id == current.id ? nil : candidate }
                focusing = fallback.map { candidate in focus(candidate.id) } ?? observeFocus(nil)
            case let current? where current.id == id && (crossing || parked): focusing = focus(id)
            default: focusing = []
            }
            return departure + settled + focusing
        default: return []
        }
    }

    // --- [PROJECTIONS]

    func projection(for key: LogicalWorkspaceKey, using replacement: LogicalWorkspace? = nil, members: [WindowSnapshot]? = nil) -> WorkspaceProjection? {
        display(uuid: key.surface.displayUUID).map { display in
            let workspace = replacement ?? layoutWorkspaces[key]
            let bounds = display.paddedBounds(using: policy.padding)
            let members = (members ?? workspaceMembers(key)).filter { window in window.isVisible && !window.isFullscreen && stash[id: window.id] == nil }
            let nativeGroups = Dictionary(
                grouping: members.compactMap { window in window.tabGroupID.map { group in (window, group) } },
                by: { entry in NativeTabGroup(pid: entry.0.pid, process: entry.0.process, group: entry.1) })
            let nativeTabs = Set(
                nativeGroups.values.flatMap { entries -> [WindowSnapshot.ID] in
                    let ids = entries.map(\.0.id)
                    let selected = [focusedWindowID, workspace?.focused].compactMap(\.self).first(where: ids.contains) ?? ids.first
                    return ids.filter { id in id != selected }
                })
            let candidates = Set(members.filter { window in !window.isSticky && !isScratchpad(window.id) }.map(\.id)).subtracting(nativeTabs)
            let mode = workspace?.mode ?? policy.defaultLayoutMode
            let tree: TilingNode<WindowSnapshot.ID>? =
                switch mode {
                case .bsp, .dwindle, .containers: workspace?.tiling.tiled(where: candidates.contains)
                case .float, .strip: nil
                }
            let strip =
                mode == .strip ? workspace.map { workspace in fitted(workspace.strip, to: bounds).retaining { id in candidates.contains(id) && workspace.tiling.states[id] != .floating } } : nil
            let swipe = interactionMode[case: \.swiping].flatMap { swipe in swipe.workspace == key ? swipe.geometry : nil }
            let geometry = strip.map { strip in strip.geometry(reusing: workspace?.stripMotion?.geometry ?? swipe) }
            let solution = tree?.layout(in: bounds, gap: policy.padding.windowGap, minimumSize: policy.minimumWindowSize)
            let frames = geometry.flatMap { solved in strip.map { strip in solved.frames(from: bounds.origin, at: strip.viewport.offset) } } ?? solution?.frames ?? [:]
            let tabs = strip?.backgroundTabs ?? tree?.backgroundTabs ?? [:]
            let offscreen =
                strip.map { _ -> Set<WindowSnapshot.ID> in
                    let neighbors = displays.filter { other in other.uuid != display.uuid }.map(\.bounds)
                    return Set(
                        frames.compactMap { id, frame in
                            let outside = !frame.intersection(bounds).isFiniteNonEmpty || neighbors.contains { other in frame.intersection(other).isFiniteNonEmpty }
                            return outside ? id : nil
                        })
                } ?? []
            let visibleFrames = tabs.isEmpty && offscreen.isEmpty ? frames : frames.filter { id, _ in tabs[id] == nil && !offscreen.contains(id) }
            let floatingFrames = Dictionary(
                uniqueKeysWithValues: members.filter { window in
                    !nativeTabs.contains(window.id) && (mode == .float || workspace?.tiling.states[window.id] == .floating || window.isSticky || isScratchpad(window.id))
                }.map { window in (window.id, window.frame) })
            return WorkspaceProjection(
                display: display, bounds: bounds, tree: tree, solution: solution, strip: strip, stripGeometry: geometry, frames: visibleFrames, floatingFrames: floatingFrames, backgroundTabs: tabs,
                nativeTabs: nativeTabs, offscreen: offscreen)
        }
    }

    func projectedWindowIDs(in groups: [LogicalWorkspaceKey?: [WindowSnapshot]], matching include: (WindowSnapshot) -> Bool = { _ in true }) -> Set<WindowSnapshot.ID> {
        Set(
            groups.flatMap { key, members -> [WindowSnapshot.ID] in
                let candidates = members.filter(include)
                let shown = key.flatMap { key in !candidates.isEmpty && isWorkspaceVisible(key) ? projection(for: key, members: members) : nil }
                return candidates.compactMap { window in isProjectedVisible(window, in: key, using: shown) ? window.id : nil }
            })
    }

    func projectedWindows(where include: (WindowSnapshot) -> Bool = { _ in true }) -> [WindowSnapshot] {
        let ordered = orderedWindows
        let ids = projectedWindowIDs(in: Dictionary(grouping: ordered, by: workspaceKey(for:)), matching: include)
        return ordered.filter { ids.contains($0.id) }
    }

    func isProjectedVisible(_ window: WindowSnapshot) -> Bool {
        let key = workspaceKey(for: window)
        return isProjectedVisible(window, in: key, using: key.flatMap { key in projection(for: key) })
    }

    func isProjectedVisible(_ window: WindowSnapshot, in key: LogicalWorkspaceKey?, using projection: @autoclosure () -> WorkspaceProjection?) -> Bool {
        switch (window.isVisible && window.nativeMembershipConfirmed, window.isSticky, key) {
        case (false, _, _): return false
        case (true, _, _) where window.isSticky || isScratchpad(window.id): return true
        case (true, false, let key?) where isWorkspaceVisible(key):
            let projected = projection()
            return projected?.offscreen.contains(window.id) != true && projected?.backgroundTabs[window.id] == nil && projected?.nativeTabs.contains(window.id) != true
        case (true, _, let key?) where activeSpaceByDisplay.isEmpty || key.surface.spaceID == 0: return true
        case (true, _, nil) where activeSpaceByDisplay.isEmpty: return true
        case (true, _, _): return false
        }
    }

    // --- [VISIBILITY]

    mutating func settle(_ activation: NativeSpaceSwitch, layout: SpaceLayout) -> [DesktopEffect] {
        switch layout {
        case .separate: activeSpaceByDisplay[activation.displayUUID] = activation.spaceID
        case .shared: activeSpaceByDisplay = Dictionary(uniqueKeysWithValues: displays.map { display in (display.uuid, activation.spaceID) })
        }
        let cancelled = interactionMode[case: \.swiping].map { swipe in isWorkspaceVisible(swipe.workspace) ? [] : cancelStripSwipe() } ?? []
        settleHiddenMotions()
        let unstashed = restoreDeferredStash()
        let activated = completeWorkspaceActivation()
        return cancelled + unstashed + activated.effects + reconcileVisibleWorkspaces(excluding: activated.surface)
    }

    mutating func requestSpace(for destination: LogicalWorkspaceKey, selecting window: WindowSnapshot? = nil) -> [DesktopEffect] {
        pendingActivation = (accepts(destination) ? display(uuid: destination.surface.displayUUID) : nil).map { display in
            WorkspaceActivation(destination: destination, display: display, origin: activeSpaceByDisplay[display.uuid], window: window)
        }
        return pendingActivation == nil ? [] : [.switchNativeSpace(.spaceID(destination.surface.spaceID))]
    }

    mutating func activateWorkspace(_ destination: LogicalWorkspaceKey, selecting preferred: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        pendingActivation = nil
        let source = workspaceKey(on: destination.surface)
        switch activeSpaceByDisplay[destination.surface.displayUUID] {
        case destination.surface.spaceID:
            let switching = source != destination
            let destinationDisplay = (switching || preferred != nil) && accepts(destination) ? display(uuid: destination.surface.displayUUID) : nil
            return destinationDisplay.map { display in
                let leavesFocus = switching && focusedWindowID.flatMap { windows[$0] }.flatMap { workspaceKey(for: $0) } == source
                let departures = switching ? workspaceMembers(source).filter { window in managed[window.id]?.home == nil } : []
                departures.forEach { window in managed[window.id, default: ManagedWindow()].home = source }
                let cancelled = cancelStripSwipe()
                layoutWorkspaces[source]?.stripMotion = nil
                activeWorkspaceSlots[source.surface] = destination.slot
                let arrivals = workspaceMembers(destination)
                seed(arrivals, in: destination)
                layoutWorkspaces[destination] = layoutWorkspaces[destination].map { workspace in preferred.map { id in rememberingLayoutFocus(id, in: workspace, on: destination) } ?? workspace }
                let shown = projection(for: destination, members: arrivals)
                let visible = arrivals.filter { window in isProjectedVisible(window, in: destination, using: shown) }
                let focusID = preferred ?? visible.first { $0.id == layoutWorkspaces[destination]?.focused }?.id ?? visible.first?.id
                let toast = DesktopEffect.flashToast(title: String(localized: "Workspace \(destination.slot.rawValue)", bundle: .module), subtitle: nil, displayID: display.id)
                return cancelled + reconcile(destination, focusing: focusID, explicitly: preferred != nil, using: shown) + (leavesFocus && focusID == nil ? observeFocus(nil) : [])
                    + (switching ? [toast] : [])
            } ?? []
        default: return requestSpace(for: destination)
        }
    }

    mutating func toggleScratchpad(named name: String) -> [DesktopEffect] {
        switch scratchpad(named: name) {
        case let window? where !window.isHidden && window.id == focusedWindowID:
            windows[window.id]?.isHidden = true
            return [parking(window)] + observeFocus(nil)
        case let window?:
            let reveal: [DesktopEffect] = isParked(window.id) ? [.unparkWindow(window: window, targetSpaceID: activeSpaceID)] : []
            return reveal + focus(window.id) { shown in shown.isHidden = false }
        case nil: return []
        }
    }

    func parking(_ window: WindowSnapshot) -> DesktopEffect {
        let home = workspaceKey(for: window)
        let bounds = home.flatMap { key in display(uuid: key.surface.displayUUID)?.bounds } ?? display(for: window)?.bounds ?? .zero
        return .parkWindow(window: window, displayBounds: bounds)
    }
}
