internal import Algorithms
internal import CasePaths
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

    var title: String { String(localized: "Workspace \(slot.rawValue)", bundle: .module) }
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

    func stepping(from source: WritableKeyPath<Self, [Layout]>, to destination: WritableKeyPath<Self, [Layout]>) -> Self? {
        self[keyPath: source].last.map { restored in
            settled.with { next in
                next.layout = restored
                next[keyPath: source].removeLast()
                next[keyPath: destination].append(layout)
            }
        }
    }

    mutating func allocateColumnID() -> UUID {
        defer { nextStripColumn += 1 }
        return UUID(high: 0, low: nextStripColumn)
    }
}

struct WorkspaceProjection {
    @CasePathable @dynamicMemberLookup enum Content {
        case floating
        case tiling(tree: TilingNode<WindowSnapshot.ID>, solution: TilingNode<WindowSnapshot.ID>.Layout)
        case strip(columns: StripWorkspace<WindowSnapshot.ID>, geometry: StripWorkspace<WindowSnapshot.ID>.Geometry)

        var members: [WindowSnapshot.ID] {
            switch self {
            case .floating: []
            case .tiling(let tree, _): tree.windowIDs
            case .strip(let strip, _): strip.columns.flatMap(\.members)
            }
        }

        var backgroundTabs: [WindowSnapshot.ID: WindowSnapshot.ID] {
            switch self {
            case .floating: [:]
            case .tiling(let tree, _): tree.backgroundTabs
            case .strip(let strip, _): strip.backgroundTabs
            }
        }

        func frames(from origin: CGPoint) -> [WindowSnapshot.ID: CGRect] {
            switch self {
            case .floating: [:]
            case .tiling(_, let solution): solution.frames
            case .strip(let strip, let geometry): geometry.frames(from: origin, at: strip.viewport.offset)
            }
        }

        func neighbor(of id: WindowSnapshot.ID, toward direction: Direction) -> WindowSnapshot.ID? {
            switch self {
            case .floating: nil
            case .tiling(let tree, _): tree.neighbor(of: id, toward: direction)
            case .strip(let strip, _): strip.neighbor(of: id, toward: direction)
            }
        }
    }

    let display: Display
    let bounds: CGRect
    let content: Content
    let frames: [WindowSnapshot.ID: CGRect]
    let floatingFrames: [WindowSnapshot.ID: CGRect]
    let backgroundTabs: [WindowSnapshot.ID: WindowSnapshot.ID]
    let nativeTabs: Set<WindowSnapshot.ID>
    let offscreen: Set<WindowSnapshot.ID>

    var temporarilyHidden: Set<WindowSnapshot.ID> { offscreen.union(backgroundTabs.keys) }
    func hides(_ id: WindowSnapshot.ID) -> Bool { offscreen.contains(id) || backgroundTabs[id] != nil || nativeTabs.contains(id) }
    subscript(_ id: WindowSnapshot.ID) -> CGRect? { frames[id] ?? floatingFrames[id] }
}

struct NativeTabGroup: Hashable, Sendable {
    let pid: pid_t
    let process: ProcessInstance?
    let group: WindowIdentity.TabGroupID
}

extension WindowSnapshot { var nativeTabGroup: NativeTabGroup? { tabGroupID.map { NativeTabGroup(pid: pid, process: process, group: $0) } } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [COMMANDS]

    mutating func perform(_ command: WorkspaceCommand, on window: WindowSnapshot?) -> [DesktopEffect] {
        switch command {
        case .capture(let name, let id, let scope): saveWorkspaceLayout(captureModel(named: name, id: id, of: scope).snapshot, captured: true)
        case .editCapture(let name, let id, let scope): beginWorkspaceCapture(named: name, id: id, of: scope)
        case .apply(let id): workspaceLayouts[id].map { layout in applyWorkspaceLayout(layout) } ?? []
        case .applyNamed(let name): workspaceLayout(named: name).map { layout in applyWorkspaceLayout(layout) } ?? []
        case .save(let layout): saveWorkspaceLayout(layout)
        case .delete(let id): workspaceLayouts.removeValue(forKey: id).map { _ in [DesktopEffect.deleteWorkspaceLayout(id: id)] } ?? []
        case .undoLayout: rewindWorkspaceLayout(from: \.undo, to: \.redo)
        case .redoLayout: rewindWorkspaceLayout(from: \.redo, to: \.undo)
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
                case (nil, _): workspaceKeys.lazy.map(\.surface).filter { surface in surface.spaceID == id }.min { lhs, rhs in lhs.displayUUID < rhs.displayUUID }
                }
            return known.map { surface in slot.map { slot in LogicalWorkspaceKey(surface: surface, slot: slot) } ?? workspaceKey(on: surface) }
        }
    }

    func workspaceKey(for window: WindowSnapshot) -> LogicalWorkspaceKey? {
        let home = managed[window.id]?.home
        let surface = workspaceSurface(for: window)
        return switch (home, surface) {
        case _ where !window.nativeMembershipConfirmed: nil
        case (let key?, _) where isSetAside(window.id) || key.surface == surface: key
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

    func layoutMode(for key: LogicalWorkspaceKey?) -> LayoutMode { key.flatMap { key in layoutWorkspaces[key]?.mode } ?? policy.layoutMode(on: key?.surface) }
    func isWorkspaceVisible(_ key: LogicalWorkspaceKey) -> Bool { activeSpaceByDisplay[key.surface.displayUUID] == key.surface.spaceID && workspaceKey(on: key.surface) == key }

    // --- [MEMBERSHIP]

    func workspaceMembers(_ key: LogicalWorkspaceKey) -> [WindowSnapshot] { windows.values.filter { window in workspaceKey(for: window) == key }.sorted(by: Self.precedes) }

    func workspaceMembershipSource(for window: WindowSnapshot) -> LogicalWorkspaceKey? {
        let sharesNativeTab = window.nativeTabGroup.map { group in windows.values.contains { other in other.id != window.id && other.nativeTabGroup == group } } ?? false
        return window.isVisible && !window.isFullscreen && !window.isSticky && edgeHidden[id: window.id] == nil && !isScratchpad(window.id) && !sharesNativeTab ? workspaceKey(for: window) : nil
    }

    mutating func moveWorkspaceWindow(_ window: WindowSnapshot, to destination: LogicalWorkspaceKey, after transfer: Result<WindowRecord, WindowServerError>? = nil) -> [DesktopEffect] {
        let id = window.id
        switch (workspaceMembershipSource(for: window), display(uuid: destination.surface.displayUUID)) {
        case (let source?, let target?) where source != destination && accepts(destination):
            let sourceDisplay = display(uuid: source.surface.displayUUID)
            let relocating = source.surface.displayUUID != destination.surface.displayUUID
            let crossing = source.surface.spaceID != destination.surface.spaceID
            let relocated = sourceDisplay.flatMap { original in
                WindowPlacement(.proportional(from: original.usableBounds), in: target.usableBounds, current: window.frame, minimumSize: policy.minimumWindowSize)?.frame
            }
            let frame = relocating ? relocated ?? window.frame.clamped(to: target.usableBounds, minSize: policy.minimumWindowSize) : window.frame
            let existingFocus = focusedWindowID
            let wasHidden = isHiddenByWorkspace(id)
            let arrival = window.with { current in (current.displayID, current.spaceID, current.frame) = (target.id, destination.surface.spaceID, frame) }
            var proposed = self
            proposed.pendingActivation = nil
            proposed.assign(id, to: destination)
            proposed.windows[id] = arrival
            proposed.zoneTabs = movingZoneTab(id)
            proposed.seed([arrival], in: destination)
            proposed.layoutWorkspaces[destination] = proposed.layoutWorkspaces[destination].map { workspace in
                existingFocus == id ? proposed.rememberingLayoutFocus(id, in: workspace, on: destination) : workspace
            }
            let revealsArrival = isWorkspaceVisible(destination) && proposed.isProjectedVisible(arrival)
            let transferring: Bool
            switch transfer {
            case nil where crossing && revealsArrival && !wasHidden: return [.moveWindowToSpace(window: window, source: source.surface.spaceID, destination: destination)]
            case nil: transferring = crossing
            case .success(let observed)? where window.matches(observed) && observed.spaceIDs == [destination.surface.spaceID]: transferring = false
            case .failure(.windowServer(let status))? where status.code == .notImplemented: transferring = true
            case .failure(.cancelled)?: return []
            case .failure?, .success?:
                windows[id]?.nativeMembershipConfirmed = false
                return []
            }
            self = proposed
            let hiding: Set<WindowSnapshot.ID> = transferring || !wasHidden && !revealsArrival ? [id] : []
            let bounds = (sourceDisplay ?? display(for: window) ?? target).bounds
            let departure = hiding.isEmpty ? [] : [DesktopEffect.hideWindow(window: window, displayBounds: bounds, requiringSpace: transferring)]
            let sourceActive = workspaceKey(on: source.surface)
            let affected = OrderedSet([sourceActive, workspaceKey(on: destination.surface)])
            let moved: Set<WindowSnapshot.ID> = relocating || transfer?.success.map { $0.bounds != frame } == true ? [id] : []
            let settled = affected.flatMap { key in reconcile(key, afterHiding: hiding, relocating: moved) }
            let current = existingFocus.flatMap { selected in windows[selected] }
            let losesFocus = current.map { current in current.id == id && !revealsArrival || !isProjectedVisible(current) } == true
            let follows = current?.id == id && (crossing || wasHidden)
            return departure + settled + (losesFocus ? focusNext(after: existingFocus, in: sourceActive) : follows ? focus(id) : [])
        case (_, _): return []
        }
    }

    private mutating func focusNext(after departed: WindowSnapshot.ID?, in key: LogicalWorkspaceKey) -> [DesktopEffect] {
        let members = workspaceMembers(key)
        let shown = projection(for: key, members: members)
        let next =
            members.first { candidate in candidate.id != departed && isProjectedVisible(candidate, in: key, using: shown) }
            ?? frontmostWindow.flatMap { candidate in candidate.id == departed ? nil : candidate }
        return next.map { candidate in focus(candidate.id) } ?? observeFocus(nil)
    }

    // --- [PROJECTIONS]

    func backgroundNativeTabs(in members: [WindowSnapshot], focused: WindowSnapshot.ID?) -> Set<WindowSnapshot.ID> {
        let groups = Dictionary(grouping: members.lazy.filter { $0.tabGroupID != nil }, by: \.nativeTabGroup)
        return Set(
            groups.values.lazy.flatMap { entries in
                let ids = entries.lazy.map(\.id)
                let selected = [focusedWindowID, focused].lazy.compactMap(\.self).first(where: ids.contains) ?? ids.first
                return ids.filter { $0 != selected }
            })
    }

    func projection(for key: LogicalWorkspaceKey, using replacement: LogicalWorkspace? = nil, members: [WindowSnapshot]? = nil) -> WorkspaceProjection? {
        display(uuid: key.surface.displayUUID).map { display in
            let workspace = replacement ?? layoutWorkspaces[key]
            let mode = workspace?.mode ?? policy.layoutMode(on: key.surface)
            let bounds = display.paddedBounds(using: policy.padding)
            let shown = (members ?? workspaceMembers(key)).filter { window in window.isVisible && !window.isFullscreen && edgeHidden[id: window.id] == nil }
            let nativeTabs = backgroundNativeTabs(in: shown, focused: workspace?.focused)
            let foreground = shown.filter { window in !nativeTabs.contains(window.id) }
            let (arranged, detached) = foreground.partitioned { window in mode == .float || window.isSticky || isScratchpad(window.id) }
            let content = workspace.map { workspace in content(of: workspace, as: mode, among: Set(arranged.map(\.id)), in: bounds, for: key) } ?? .floating
            let frames = content.frames(from: bounds.origin)
            let tabs = content.backgroundTabs
            let neighbors = content.strip.map { _ in displays.filter { other in other.uuid != display.uuid }.map(\.bounds) }
            let offscreen = neighbors.map { neighbors in
                Set(frames.filter { _, frame in !frame.intersection(bounds).isFiniteNonEmpty || neighbors.contains { other in frame.intersection(other).isFiniteNonEmpty } }.keys)
            }
            let hidden = (offscreen ?? []).union(tabs.keys)
            let floating = chain(detached, arranged.lazy.filter { window in workspace?.tiling.states[window.id] == .floating })
            return WorkspaceProjection(
                display: display, bounds: bounds, content: content, frames: hidden.isEmpty ? frames : frames.filter { id, _ in !hidden.contains(id) },
                floatingFrames: Dictionary(uniqueKeysWithValues: floating.map { window in (window.id, window.frame) }), backgroundTabs: tabs, nativeTabs: nativeTabs, offscreen: offscreen ?? [])
        }
    }

    private func content(of workspace: LogicalWorkspace, as mode: LayoutMode, among members: Set<WindowSnapshot.ID>, in bounds: CGRect, for key: LogicalWorkspaceKey) -> WorkspaceProjection.Content {
        switch mode {
        case .float: return .floating
        case .bsp, .dwindle, .containers:
            return workspace.tiling.tiled(where: members.contains).map { tree in
                WorkspaceProjection.Content.tiling(tree: tree, solution: tree.layout(in: bounds, gap: policy.padding.windowGap, minimumSize: policy.minimumWindowSize))
            } ?? .floating
        case .strip:
            let columns = fitted(workspace.strip, to: bounds).retaining { id in members.contains(id) && workspace.tiling.states[id] != .floating }
            let swipe = interactionMode[case: \.swiping].flatMap { swipe in swipe.workspace == key ? swipe.geometry : nil }
            return .strip(columns: columns, geometry: columns.geometry(reusing: workspace.stripMotion?.geometry ?? swipe))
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
        switch key {
        case _ where !window.isVisible || !window.nativeMembershipConfirmed: false
        case _ where window.isSticky || isScratchpad(window.id): true
        case let key? where isWorkspaceVisible(key): projection()?.hides(window.id) != true
        case .some, nil: activeSpaceByDisplay.isEmpty || key?.surface.spaceID == 0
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
        let restored = restoreDeferredEdgeHidden()
        let activated = completeWorkspaceActivation()
        return cancelled + restored + activated.effects + reconcileVisibleWorkspaces(excluding: activated.surface)
    }

    mutating func requestSpace(for destination: LogicalWorkspaceKey, selecting window: WindowSnapshot? = nil) -> [DesktopEffect] {
        pendingActivation = (accepts(destination) ? display(uuid: destination.surface.displayUUID) : nil).map { display in
            WorkspaceActivation(destination: destination, display: display, origin: activeSpaceByDisplay[display.uuid], window: window)
        }
        return pendingActivation == nil ? [] : [.switchNativeSpace(.spaceID(destination.surface.spaceID))]
    }

    mutating func activateWorkspace(_ destination: LogicalWorkspaceKey, selecting preferred: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        pendingActivation = nil
        let isActive = activeSpaceByDisplay[destination.surface.displayUUID] == destination.surface.spaceID
        return isActive ? showWorkspace(destination, selecting: preferred) : requestSpace(for: destination)
    }

    private mutating func showWorkspace(_ destination: LogicalWorkspaceKey, selecting preferred: WindowSnapshot.ID?) -> [DesktopEffect] {
        let source = workspaceKey(on: destination.surface)
        let switching = source != destination
        let screen = (switching || preferred != nil) && accepts(destination) ? display(uuid: destination.surface.displayUUID) : nil
        return screen.map { display in
            let leavesFocus = switching && focusedWindow.flatMap(workspaceKey(for:)) == source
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
            let focusID = preferred ?? visible.first { window in window.id == layoutWorkspaces[destination]?.focused }?.id ?? visible.first?.id
            let notice = DesktopEffect.showNotice(title: destination.title, subtitle: nil, displayID: display.id)
            return cancelled + reconcile(destination, focusing: focusID, explicitly: preferred != nil, using: shown) + (leavesFocus && focusID == nil ? observeFocus(nil) : [])
                + (switching ? [notice] : [])
        } ?? []
    }

    mutating func toggleScratchpad(named name: String) -> [DesktopEffect] {
        switch scratchpad(named: name) {
        case let window? where !window.isHidden && window.id == focusedWindowID:
            windows[window.id]?.isHidden = true
            return [hideForWorkspace(window)] + observeFocus(nil)
        case let window?: return restoring(window, to: activeSpaceID) + focus(window.id) { shown in shown.isHidden = false }
        case nil: return []
        }
    }

    func restoring(_ window: WindowSnapshot, to space: Tagged<Space, UInt64>?) -> [DesktopEffect] { isHiddenByWorkspace(window.id) ? [.restoreWindow(window: window, targetSpaceID: space)] : [] }

    func hideForWorkspace(_ window: WindowSnapshot) -> DesktopEffect {
        let home = workspaceKey(for: window)
        let bounds = home.flatMap { key in display(uuid: key.surface.displayUUID)?.bounds } ?? display(for: window)?.bounds ?? .zero
        return .hideWindow(window: window, displayBounds: bounds)
    }
}
