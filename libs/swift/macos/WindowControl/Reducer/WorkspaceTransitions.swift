internal import CasePathsCore
public import CoreGraphics
internal import Encoding
internal import Files
public import Foundation
internal import OrderedCollections
internal import System
public import Tagged
public import Desktop
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum LayoutHistoryDirection: Sendable { case undo, redo }

// --- [MODELS] --------------------------------------------------------------------------

struct LogicalWorkspaceKey: Hashable, Sendable {
    let surface: ZoneSurfaceKey
    let slot: Tagged<VirtualWorkspace, Int>
}

struct LogicalWorkspace: Equatable, Sendable {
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

    var layout: Layout {
        get { Layout(mode: mode, tiling: tiling, strip: strip) }
        set { (mode, tiling, strip) = (newValue.mode, newValue.tiling, newValue.strip) }
    }

    init(policy: DesktopPolicy) {
        tiling = TilingWorkspace(maxLeafMembers: policy.maximumTileStack)
        strip = StripWorkspace(policy: policy.stripLayout)
    }

    func recording(before previous: Layout, depth: Int) -> Self {
        let changed = previous != layout
        var next = self
        next.undo = changed ? Array((undo + [previous]).suffix(depth)) : undo
        next.redo = changed ? [] : redo
        return next
    }

    func stepping(_ direction: LayoutHistoryDirection) -> Self? {
        let (source, destination): (WritableKeyPath<Self, [Layout]>, WritableKeyPath<Self, [Layout]>) =
            switch direction {
            case .undo: (\.undo, \.redo)
            case .redo: (\.redo, \.undo)
            }
        return self[keyPath: source].last.map { restored in
            var next = self
            next.layout = restored
            next[keyPath: source].removeLast()
            next[keyPath: destination].append(layout)
            next.stripMotion = nil
            return next
        }
    }

    mutating func allocateColumnID() -> UUID {
        let number = nextStripColumn
        nextStripColumn += 1
        return UUID(
            uuid: (
                0, 0, 0, 0, 0, 0, 0, 0, UInt8(truncatingIfNeeded: number >> 56), UInt8(truncatingIfNeeded: number >> 48), UInt8(truncatingIfNeeded: number >> 40),
                UInt8(truncatingIfNeeded: number >> 32), UInt8(truncatingIfNeeded: number >> 24), UInt8(truncatingIfNeeded: number >> 16), UInt8(truncatingIfNeeded: number >> 8),
                UInt8(truncatingIfNeeded: number)
            ))
    }
}

struct WorkspaceProjection {
    let display: DisplayFrame
    let bounds: CGRect
    let tree: TilingNode<WindowSnapshot.ID>?
    let strip: StripWorkspace<WindowSnapshot.ID>?
    let stripGeometry: StripWorkspace<WindowSnapshot.ID>.Geometry?
    let frames: [WindowSnapshot.ID: CGRect]
    let floatingFrames: [WindowSnapshot.ID: CGRect]
    let backgroundTabs: [WindowSnapshot.ID: WindowSnapshot.ID]
    let nativeTabs: Set<WindowSnapshot.ID>
    let offscreen: Set<WindowSnapshot.ID>

    var temporarilyParked: Set<WindowSnapshot.ID> { offscreen.union(backgroundTabs.keys) }
    var primaryAxis: LayoutAxis { LayoutAxis(splitting: bounds) }
    var viewportLength: Double { bounds.size[keyPath: primaryAxis.lanes.length] }
}

@TaggedCodable public enum WorkspaceLaunchTarget: Hashable, Sendable {
    case appBundle(bundleID: String)
    case file(url: URL)
    case url(url: URL)
    case executable(url: URL, arguments: [String])
}

public struct WorkspaceAppSnapshot: Hashable, Codable, Sendable {
    public let bundleID: String
    public let displayUUID: UUID
    public let normalizedFrame: CGRect
    public let zoneIndices: [Int]
    public let launchTarget: WorkspaceLaunchTarget?

    public init(bundleID: String, displayUUID: UUID, normalizedFrame: CGRect, zoneIndices: [Int] = [], launchTarget: WorkspaceLaunchTarget? = nil) {
        (self.bundleID, self.displayUUID, self.normalizedFrame, self.zoneIndices, self.launchTarget) = (bundleID, displayUUID, normalizedFrame, zoneIndices, launchTarget)
    }
}

public struct WorkspaceLayoutSnapshot: Identifiable, Hashable, Codable, Sendable {
    public let id: Tagged<Self, UUID>
    public let name: String
    public let displays: [DisplayFrame]
    public let apps: [WorkspaceAppSnapshot]

    public init(id: ID, name: String, displays: [DisplayFrame], apps: [WorkspaceAppSnapshot]) { (self.id, self.name, self.displays, self.apps) = (id, name, displays, apps) }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct LayoutPersistence: Sendable {
    // --- [OPERATIONS]

    let loadAll: @Sendable () async throws(DomainError<ControlReason>) -> [WorkspaceLayoutSnapshot]
    let save: @Sendable (WorkspaceLayoutSnapshot) async throws(DomainError<ControlReason>) -> Void
    let delete: @Sendable (WorkspaceLayoutSnapshot.ID) async throws(DomainError<ControlReason>) -> Void

    // --- [FILE]

    static func file(directory: FilePath) -> Self {
        let path: @Sendable (WorkspaceLayoutSnapshot.ID) -> FilePath = { id in directory.appending("\(id.rawValue.uuidString).json") }
        return Self(
            loadAll: { () throws(DomainError<ControlReason>) in
                try persisting(directory) { url in try url.ifPresent { try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) } ?? [] }
                    .filter { file in file.pathExtension == "json" }.sorted { lhs, rhs in lhs.lastPathComponent < rhs.lastPathComponent }.map { file throws(DomainError<ControlReason>) in
                        try persisting(file.filePath) { url in try JSONLines.decode(WorkspaceLayoutSnapshot.self, from: Data(contentsOf: url)) }
                    }
            },
            save: { layout throws(DomainError<ControlReason>) in
                try persisting(path(layout.id)) { url in try url.writeAtomically(JSONLines.encode(layout, using: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))) }
            }, delete: { id throws(DomainError<ControlReason>) in _ = try persisting(path(id)) { url in try url.ifPresent { try FileManager.default.removeItem(at: url) } } })
    }

    private static func persisting<Value>(_ path: FilePath, _ body: (URL) throws -> Value) throws(DomainError<ControlReason>) -> Value {
        try DomainError<ControlReason>.catching(subject: path.string, as: { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }) { try body(path.url) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    // --- [LOGICAL_WORKSPACES]

    var activeVirtualWorkspace: Tagged<VirtualWorkspace, Int> { activeDisplay.map { display in workspaceKey(on: surfaceKey(for: display)).slot } ?? 1 }

    func workspaceKey(on surface: ZoneSurfaceKey) -> LogicalWorkspaceKey { LogicalWorkspaceKey(surface: surface, slot: activeWorkspaceSlots[surface] ?? 1) }

    func workspaceKey(for spaceID: Tagged<Space, UInt64>?, on preferred: DisplayFrame? = nil, slot: Tagged<VirtualWorkspace, Int>? = nil) -> LogicalWorkspaceKey? {
        spaceID.flatMap { id in
            let screen =
                [preferred, activeDisplay].compactMap(\.self).first { display in activeSpaceByDisplay[display.uuid] == id } ?? displays.first { display in activeSpaceByDisplay[display.uuid] == id }
                ?? orderedWindows.first { window in window.spaceID == id }.flatMap { window in display(id: window.displayID) }
            let known =
                screen.map { display in ZoneSurfaceKey(displayUUID: display.uuid, spaceID: id) }
                ?? layoutWorkspaces.keys.lazy.filter { key in key.surface.spaceID == id }.map(\.surface).min { lhs, rhs in lhs.displayUUID.uuidString < rhs.displayUUID.uuidString }
            return known.map { surface in slot.map { slot in LogicalWorkspaceKey(surface: surface, slot: slot) } ?? workspaceKey(on: surface) }
        }
    }

    func workspaceSurface(for window: WindowSnapshot) -> ZoneSurfaceKey? { display(id: window.displayID).map { display in ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID) } }

    func workspaceKey(for window: WindowSnapshot) -> LogicalWorkspaceKey? {
        let home = windowMembership[window.id]
        let surface = workspaceSurface(for: window)
        return switch (home, surface) {
        case _ where windowsWithoutNativeMembership.contains(window.id): nil
        case let (key?, _) where layoutParkedWindows.contains(window.id) || stash.entries[window.id] != nil: key
        case let (key?, observed?) where key.surface == observed: key
        case (_, let observed?): workspaceKey(on: observed)
        case (let key?, nil): key
        case (nil, nil): display(for: window).map { display in workspaceKey(on: ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID)) }
        }
    }

    func visibleWorkspace(for spaceID: Tagged<Space, UInt64>) -> LogicalWorkspace? { workspaceKey(for: spaceID).flatMap { key in layoutWorkspaces[key] } }

    func layoutMode(for spaceID: Tagged<Space, UInt64>) -> LayoutMode { visibleWorkspace(for: spaceID)?.mode ?? policy.defaultLayoutMode }

    func isWorkspaceVisible(_ key: LogicalWorkspaceKey) -> Bool { activeSpaceByDisplay[key.surface.displayUUID] == key.surface.spaceID && workspaceKey(on: key.surface) == key }

    func isProjectedVisible(_ window: WindowSnapshot) -> Bool {
        let key = workspaceKey(for: window)
        switch (window.isVisible && !windowsWithoutNativeMembership.contains(window.id), window.isSticky, key) {
        case (false, _, _): return false
        case (true, _, _) where window.isSticky || scratchpads.values.contains(window.id): return true
        case (true, false, let key?) where isWorkspaceVisible(key):
            let projection = projection(for: key)
            return projection?.temporarilyParked.contains(window.id) != true && projection?.nativeTabs.contains(window.id) != true
        case (true, _, let key?) where activeSpaceByDisplay.isEmpty || key.surface.spaceID == 0: return true
        case (true, _, nil) where activeSpaceByDisplay.isEmpty: return true
        case (true, _, _): return false
        }
    }

    func workspaceMembers(_ key: LogicalWorkspaceKey) -> [WindowSnapshot] { orderedWindows.filter { window in workspaceKey(for: window) == key } }

    func projection(for key: LogicalWorkspaceKey, using replacement: LogicalWorkspace? = nil) -> WorkspaceProjection? {
        display(uuid: key.surface.displayUUID).map { display in
            let workspace = replacement ?? layoutWorkspaces[key]
            let bounds = display.paddedBounds(using: policy.padding)
            let gap = policy.padding.windowGap
            let members = workspaceMembers(key).filter { window in window.isVisible && !window.isFullscreen && stash.entries[window.id] == nil }
            let nativeGroups = Dictionary(
                grouping: members.compactMap { window in window.tabGroupID.map { group in (window, group) } }, by: { entry in NativeTabGroup(pid: entry.0.pid, group: entry.1) })
            let nativeTabs = Set(
                nativeGroups.values.flatMap { entries -> [WindowSnapshot.ID] in
                    let ids = entries.map(\.0.id)
                    let selected = focusedWindowID.flatMap { id in ids.contains(id) ? id : nil } ?? workspace?.focused.flatMap { id in ids.contains(id) ? id : nil } ?? ids.first
                    return ids.filter { id in id != selected }
                })
            let scratch = Set(scratchpads.values)
            let candidates = Set(members.filter { window in !window.isSticky && !scratch.contains(window.id) }.map(\.id)).subtracting(nativeTabs)
            let mode = workspace?.mode ?? policy.defaultLayoutMode
            let tree: TilingNode<WindowSnapshot.ID>? =
                switch mode {
                case .bsp, .dwindle, .containers: workspace?.tiling.inhabited(by: candidates.contains)
                case .float, .strip: nil
                }
            let axis = LayoutAxis(splitting: bounds)
            let viewport = bounds.size[keyPath: axis.lanes.length]
            let strip =
                mode == .strip
                ? workspace?.strip.oriented(on: axis, viewportLength: viewport, gap: gap).retaining(
                    { id in candidates.contains(id) && workspace?.tiling.isFloating(id) != true }, viewportWidth: viewport, gap: gap) : nil
            let swipe = interactionMode[case: \.swiping].flatMap { swipe in swipe.workspace == key ? swipe.geometry : nil }
            let geometry = strip.map { strip in strip.geometry(in: bounds, gap: gap, columnGap: gap, reusing: workspace?.stripMotion?.geometry ?? swipe) }
            let frames = geometry.flatMap { solved in strip.map { strip in solved.frames(in: bounds, at: strip.viewport.viewOffset) } }
                ?? tree?.resolveFrames(in: bounds, gap: gap, minimumSize: policy.minimumWindowSize) ?? [:]
            let tabs = strip?.backgroundTabs ?? tree?.backgroundTabs ?? [:]
            let neighbors = displays.filter { other in other.uuid != display.uuid }.map(\.bounds)
            let offscreen =
                strip.map { _ in Set(frames.filter { _, frame in !frame.intersection(bounds).isFiniteNonEmpty || neighbors.contains { other in frame.intersection(other).isFiniteNonEmpty } }.keys) }
                ?? []
            let visibleFrames = frames.filter { id, _ in tabs[id] == nil && !offscreen.contains(id) }
            let floatingFrames = Dictionary(
                uniqueKeysWithValues: members.filter { window in
                    !nativeTabs.contains(window.id) && (mode == .float || workspace?.tiling.isFloating(window.id) == true || window.isSticky || scratch.contains(window.id))
                }.map { window in (window.id, window.frame) })
            return WorkspaceProjection(
                display: display, bounds: bounds, tree: tree, strip: strip, stripGeometry: geometry, frames: visibleFrames, floatingFrames: floatingFrames, backgroundTabs: tabs, nativeTabs: nativeTabs, offscreen: offscreen)
        }
    }

    // --- [WORKSPACE_VISIBILITY]

    mutating func activateWorkspace(_ destination: LogicalWorkspaceKey) -> [DesktopEffect] {
        let source = workspaceKey(on: destination.surface)
        guard source != destination, destination.slot > 0, isWorkspaceVisible(source), let display = display(uuid: destination.surface.displayUUID) else { return [] }
        let leavesFocus = focusedWindowID.flatMap { windows[$0] }.flatMap { workspaceKey(for: $0) } == source
        workspaceMembers(source).filter { window in windowMembership[window.id] == nil }.forEach { window in windowMembership[window.id] = source }
        let cancelled = cancelStripSwipe()
        layoutWorkspaces[source]?.stripMotion = nil
        activeWorkspaceSlots[source.surface] = destination.slot
        let arrivals = workspaceMembers(destination)
        seed(arrivals, in: destination)
        let focusID = layoutWorkspaces[destination]?.focused.flatMap { id in windows[id].map(isProjectedVisible) == true ? id : nil } ?? arrivals.first(where: isProjectedVisible)?.id
        let toast = DesktopEffect.flashToast(title: String(localized: "Workspace \(destination.slot.rawValue)"), subtitle: nil, displayID: display.id)
        return cancelled + reconcile(destination, focusing: focusID) + (leavesFocus && focusID == nil ? observeFocus(nil) : []) + [toast]
    }

    mutating func toggleScratchpad(named name: String) -> [DesktopEffect] {
        switch scratchpads[name].flatMap({ id in windows[id] }) {
        case let window? where !window.isHidden && window.id == focusedWindowID:
            windows[window.id]?.isHidden = true
            return [parking(window)] + observeFocus(frontmostWindow?.id)
        case let window?: return [.unparkWindow(windowID: window.id, targetSpaceID: activeSpaceID)] + focus(window.id) { shown in shown.isHidden = false }
        case nil: return []
        }
    }

    func parking(_ window: WindowSnapshot) -> DesktopEffect {
        let home = workspaceKey(for: window)
        let bounds = home.flatMap { key in display(uuid: key.surface.displayUUID)?.bounds } ?? display(for: window)?.bounds ?? .zero
        return .parkWindow(windowID: window.id, displayBounds: bounds)
    }

    // --- [LAYOUTS]

    func workspaceLayout(named name: String) -> WorkspaceLayoutSnapshot? {
        workspaceLayouts.values.filter { layout in layout.name.caseInsensitiveCompare(name) == .orderedSame }.min { lhs, rhs in lhs.id < rhs.id }
    }

    mutating func saveWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        workspaceLayouts[layout.id] = layout
        return [.persistWorkspaceLayout(layout)] + (interactionMode[case: \.capturingWorkspace]?.snapshotID == layout.id ? cancelWorkspaceCapture() : [])
    }

    mutating func captureWorkspaceLayout(named name: String, id: WorkspaceLayoutSnapshot.ID) -> [DesktopEffect] {
        let snapshot = captureModel(named: name, id: id).snapshot
        let toast: DesktopEffect = .flashToast(title: name, subtitle: String(localized: "Captured \(snapshot.apps.count) windows"), displayID: activeDisplayID)
        return saveWorkspaceLayout(snapshot) + [toast]
    }

    mutating func beginWorkspaceCapture(named name: String, id: WorkspaceLayoutSnapshot.ID) -> [DesktopEffect] {
        let teardown = exitInteractionMode()
        let capture = captureModel(named: name, id: id)
        interactionMode = .capturingWorkspace(capture)
        return teardown + [.presentWorkspaceCapture(capture)]
    }

    mutating func cancelWorkspaceCapture() -> [DesktopEffect] {
        interactionMode[case: \.capturingWorkspace].map { _ in
            interactionMode = .idle
            return [.hideWorkspaceCapture]
        } ?? []
    }

    private func captureModel(named name: String, id: WorkspaceLayoutSnapshot.ID) -> DesktopCaptureEditorModel<WindowSnapshot.ID> {
        let windows: [DesktopCaptureCandidate<WindowSnapshot.ID>] = orderedWindows.filter(isProjectedVisible).compactMap { window in
            display(for: window).map { display in
                DesktopCaptureCandidate(
                    id: window.id, bundleID: window.bundleID, title: window.title, frame: window.frame, displayFrame: display, launchTarget: .appBundle(bundleID: window.bundleID),
                    zones: zoneIndices(covering: window, on: display))
            }
        }
        return DesktopCaptureEditorModel(name: name, displays: displays, windows: windows, snapshotID: id)
    }

    mutating func applyWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        let running = Dictionary(grouping: orderedWindows.filter(isProjectedVisible), by: \.bundleID)
        let groups: [(apps: [WorkspaceAppSnapshot], windows: [WindowSnapshot])] = OrderedDictionary(grouping: layout.apps, by: \.bundleID).map { bundleID, apps in (apps, running[bundleID] ?? []) }
        let frames: [(WindowSnapshot.ID, CGRect)] = groups.flatMap { group in zip(group.apps, group.windows) }.compactMap { app, window in
            (display(uuid: app.displayUUID) ?? activeDisplay).map { display in (window.id, workspaceFrame(for: app, on: display)) }
        }
        let launches: [DesktopEffect] = groups.flatMap { group in group.apps.dropFirst(group.windows.count) }.map { app in
            .launchTarget(target: app.launchTarget ?? .appBundle(bundleID: app.bundleID), bundleID: app.bundleID)
        }
        let toast: DesktopEffect = .flashToast(title: layout.name, subtitle: String(localized: "Applied workspace layout"), displayID: activeDisplayID)
        return launches + commitFrames(Dictionary(uniqueKeysWithValues: frames)) + [toast]
    }

    // --- [ZONES]

    private func zoneIndices(covering window: WindowSnapshot, on display: DisplayFrame) -> [Int] {
        let surface = ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID)
        return zones.layout(for: surface).flatMap { layout in
            let rects = layout.resolvedZoneRects(in: display.usableBounds)
            let contained = rects.indices.filter { index in !rects[index].isEmpty && window.frame.contains(rects[index]) }
            return [rememberedZones(for: window, on: surface) ?? [], contained].first { indices in layout.combinedZonesRect(indices, in: display.usableBounds) == window.frame }
        } ?? []
    }

    private func workspaceFrame(for app: WorkspaceAppSnapshot, on display: DisplayFrame) -> CGRect {
        zones.layout(for: surfaceKey(for: display)).flatMap { layout in
            let rects = layout.resolvedZoneRects(in: display.usableBounds)
            return app.zoneIndices.allSatisfy { index in rects.indices.contains(index) && !rects[index].isEmpty } ? layout.combinedZonesRect(app.zoneIndices, in: display.usableBounds) : nil
        } ?? DisplayFrame.clampedRect(DisplayFrame.denormalizedRect(app.normalizedFrame, within: display.usableBounds), to: display.usableBounds, minSize: policy.minimumWindowSize)
    }
}

private struct NativeTabGroup: Hashable {
    let pid: pid_t
    let group: String
}
