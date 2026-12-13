internal import CasePathsCore
public import CoreGraphics
public import Desktop
internal import Encoding
internal import Files
public import Foundation
internal import OrderedCollections
internal import Processes
internal import System
public import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

enum LayoutHistoryDirection: Sendable {
    case undo
    case redo
}

// --- [MODELS] --------------------------------------------------------------------------

public struct LogicalWorkspaceKey: Hashable, Codable, Sendable {
    public let surface: ZoneSurfaceKey
    public let slot: Tagged<VirtualWorkspace, Int>

    public init(surface: ZoneSurfaceKey, slot: Tagged<VirtualWorkspace, Int>) { (self.surface, self.slot) = (surface, slot) }
}

public struct WorkspaceSnapshot: Identifiable, Equatable, Codable, Sendable {
    public let id: LogicalWorkspaceKey
    public let mode: LayoutMode
    public let windowIDs: [WindowSnapshot.ID]
    public let isVisible: Bool
}

struct WorkspaceActivation: Equatable, Sendable {
    let destination: LogicalWorkspaceKey
    let target: SwitcherCandidate.Target?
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

    private enum Tag: String, Decodable {
        case appBundle
        case file
        case url
        case executable
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: StringCodingKey.self) }
        let url: URL? = try fields.decodeField(forKey: "url")
        let path = { () throws(DecodingError) -> URL in
            switch url {
            case let url?: url
            case nil: URL(filePath: try fields.decodeField(forKey: "path", as: String.self))
            }
        }
        self =
            switch try fields.decodeField(forKey: .tag, as: Tag.self) {
            case .appBundle: .appBundle(bundleID: try fields.decodeField(forKey: "bundleID"))
            case .file: .file(url: try path())
            case .executable: .executable(url: try path(), arguments: try fields.decodeField(forKey: "arguments"))
            case .url:
                switch url {
                case let address?: .url(url: address)
                case nil:
                    switch try URL(string: fields.decodeField(forKey: "urlString", as: String.self)) {
                    case let address?: .url(url: address)
                    case nil: throw DecodingError.dataCorruptedError(forKey: "urlString", in: fields, debugDescription: "Invalid launch URL")
                    }
                }
            }
    }
}

public struct WorkspaceAppSnapshot: Hashable, Codable, Sendable {
    fileprivate enum Evidence: Comparable {
        case bundle
        case title
        case document
        case documentAndTitle
    }

    public let bundleID: String
    public let displayUUID: UUID
    public let normalizedFrame: CGRect
    public let zoneIndices: [Int]
    public let launchTarget: WorkspaceLaunchTarget?
    public let windowTitle: String?
    public let documentURL: URL?

    public init(bundleID: String, displayUUID: UUID, normalizedFrame: CGRect, zoneIndices: [Int] = [], launchTarget: WorkspaceLaunchTarget? = nil, windowTitle: String? = nil, documentURL: URL? = nil)
    {
        (self.bundleID, self.displayUUID, self.normalizedFrame) = (bundleID, displayUUID, normalizedFrame)
        (self.zoneIndices, self.launchTarget, self.windowTitle, self.documentURL) = (zoneIndices, launchTarget, windowTitle, documentURL)
    }

    private enum CodingKeys: String, CodingKey {
        case bundleID
        case displayUUID
        case normalizedFrame
        case zoneIndices
        case launchTarget
        case windowTitle
        case documentURL
    }
    private enum LegacyCodingKeys: String, CodingKey { case zoneIndex }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let (fields, legacy) = try DecodingError.converting(at: decoder.codingPath) { try (decoder.container(keyedBy: CodingKeys.self), decoder.container(keyedBy: LegacyCodingKeys.self)) }
        self.init(
            bundleID: try fields.decodeField(forKey: .bundleID), displayUUID: try fields.decodeField(forKey: .displayUUID), normalizedFrame: try fields.decodeField(forKey: .normalizedFrame),
            zoneIndices: try DecodingError.converting(at: decoder.codingPath) {
                try fields.decodeField(forKey: .zoneIndices, as: [Int]?.self) ?? legacy.decodeField(forKey: .zoneIndex, as: Int?.self).map { [$0] } ?? []
            }, launchTarget: try fields.decodeField(forKey: .launchTarget), windowTitle: try fields.decodeField(forKey: .windowTitle), documentURL: try fields.decodeField(forKey: .documentURL))
    }

    fileprivate func evidence(for window: WindowSnapshot) -> Evidence? {
        switch (documentURL, windowTitle) {
        case (let document?, let title) where window.documentURL?.standardized == document.standardized: title == window.title ? .documentAndTitle : .document
        case (.some, _): nil
        case (nil, let title?): window.title == title ? .title : nil
        case (nil, nil): .bundle
        }
    }
}

public struct WorkspaceLayoutSnapshot: Identifiable, Hashable, Codable, Sendable {
    public let id: Tagged<Self, UUID>
    public let name: String
    public let displays: [DisplayFrame]
    public let apps: [WorkspaceAppSnapshot]

    public init(id: ID, name: String, displays: [DisplayFrame], apps: [WorkspaceAppSnapshot]) { (self.id, self.name, self.displays, self.apps) = (id, name, displays, apps) }
}

public struct WorkspacePlacementProgress: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let layoutID: WorkspaceLayoutSnapshot.ID
    public let total: Int
    public let placed: Int
    public let failed: Int
    public let supersededBy: UInt64?
    private let expiredCount: Int?

    public var expired: Int { expiredCount ?? 0 }
    public var superseded: Int { supersededBy == nil ? 0 : total - placed - failed }
    public var pending: Int { total - placed - failed - superseded }

    private enum CodingKeys: String, CodingKey {
        case revision
        case layoutID
        case total
        case placed
        case failed
        case supersededBy
        case expiredCount = "expired"
    }

    fileprivate init(revision: UInt64, layoutID: WorkspaceLayoutSnapshot.ID, total: Int, placed: Int, failed: Int, expired: Int, supersededBy: UInt64?) {
        (self.revision, self.layoutID, self.total, self.placed, self.failed, self.supersededBy) = (revision, layoutID, total, placed, failed, supersededBy)
        expiredCount = expired == 0 ? nil : expired
    }
}

struct WorkspacePlacementPlan: Equatable, Sendable {
    struct Launch: Hashable, Sendable {
        let target: WorkspaceLaunchTarget
        let bundleID: String
    }

    fileprivate struct Match {
        let index: Int
        let windowID: WindowSnapshot.ID
        let evidence: WorkspaceAppSnapshot.Evidence
    }

    enum Phase: Equatable, Sendable {
        case resolving
        case launching
        case waiting(ProcessInstance)
        case writing(FrameWriteRequest, from: WindowSnapshot)
        case placed
        case failed
        case expired

        var awaitsWindow: Bool {
            switch self {
            case .resolving, .launching, .waiting: true
            case .writing, .placed, .failed, .expired: false
            }
        }

        var pending: Bool {
            switch self {
            case .resolving, .launching, .waiting, .writing: true
            case .placed, .failed, .expired: false
            }
        }
    }

    let revision: UInt64
    let layout: WorkspaceLayoutSnapshot
    let firstArrivalRank: Int
    var phases: [Phase]
    var usedWindows: [WindowSnapshot.ID: Int] = [:]

    var hasPending: Bool { phases.contains(where: \.pending) }

    var progress: WorkspacePlacementProgress { summarize(supersededBy: nil) }

    fileprivate func summarize(supersededBy revision: UInt64?) -> WorkspacePlacementProgress {
        let initial = (placed: 0, failed: 0, expired: 0)
        let (placed, failed, expired) = phases.reduce(initial) { counts, phase in
            switch phase {
            case .placed: (counts.placed + 1, counts.failed, counts.expired)
            case .failed: (counts.placed, counts.failed + 1, counts.expired)
            case .expired: (counts.placed, counts.failed + 1, counts.expired + 1)
            case .resolving, .launching, .waiting, .writing: counts
            }
        }
        return WorkspacePlacementProgress(revision: self.revision, layoutID: layout.id, total: phases.count, placed: placed, failed: failed, expired: expired, supersededBy: revision)
    }

    func expectsProcess(_ pid: pid_t) -> Bool { expectsWindow(bundleID: nil, pid: pid) }

    func expectsWindow(bundleID: String?, pid: pid_t) -> Bool {
        phases.indices.contains { index in
            switch phases[index] {
            case .resolving: layout.apps[index].bundleID == bundleID
            case .waiting(let owner): owner.pid == pid
            case .launching, .writing, .placed, .failed, .expired: false
            }
        }
    }

    fileprivate func candidates(in windows: [WindowSnapshot]) -> [Match] {
        let byBundle = Dictionary(grouping: windows, by: \.bundleID)
        let byOwner = Dictionary(grouping: windows, by: \.process)
        return phases.indices.flatMap { index -> [Match] in
            let app = layout.apps[index]
            let phase = phases[index]
            let eligible: [WindowSnapshot] =
                switch phase {
                case .resolving: byBundle[app.bundleID, default: []]
                case .waiting(let owner): byOwner[owner, default: []]
                case .launching, .writing, .placed, .failed, .expired: []
                }
            return eligible.compactMap { window in
                let evidence = usedWindows[window.id] == window.creationRank ? nil : app.evidence(for: window)
                return evidence.flatMap { evidence in
                    let match = Match(index: index, windowID: window.id, evidence: evidence)
                    return switch phase {
                    case .resolving: match
                    case .waiting where evidence != .bundle || window.creationRank >= firstArrivalRank: match
                    case .waiting, .launching, .writing, .placed, .failed, .expired: nil
                    }
                }
            }
        }
    }

    func write(matching request: FrameWriteRequest) -> (index: Int, source: WindowSnapshot)? {
        phases.indices.lazy.compactMap { index -> (Int, WindowSnapshot)? in
            switch phases[index] {
            case .writing(let expected, let source) where expected == request: (index, source)
            case .resolving, .launching, .waiting, .writing, .placed, .failed, .expired: nil
            }
        }.first
    }

    fileprivate static func resolvedMatches(in candidates: [Match]) -> [Match] {
        let rounds = sequence(state: candidates) { remaining -> [Match]? in
            let bySlot = Dictionary(grouping: remaining, by: \.index)
            let byWindow = Dictionary(grouping: remaining, by: \.windowID)
            let unique = bySlot.values.compactMap(Self.strongest).filter { match in byWindow[match.windowID].flatMap(Self.strongest)?.index == match.index }
            switch unique.first {
            case nil: return nil
            case .some:
                let occupied = Set(unique.map(\.windowID))
                let assigned = Set(unique.map(\.index))
                remaining.removeAll { match in occupied.contains(match.windowID) || assigned.contains(match.index) }
                return unique
            }
        }
        return rounds.flatMap(\.self).sorted { lhs, rhs in lhs.index < rhs.index }
    }

    func launch(for index: Int) -> Launch {
        let app = layout.apps[index]
        return Launch(target: app.launchTarget ?? .appBundle(bundleID: app.bundleID), bundleID: app.bundleID)
    }

    private static func strongest(_ candidates: [Match]) -> Match? {
        let best = candidates.max { lhs, rhs in lhs.evidence < rhs.evidence }
        return best.flatMap { match in candidates.lazy.filter { $0.evidence == match.evidence }.dropFirst().first == nil ? match : nil }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct LayoutPersistence: Sendable {
    // --- [OPERATIONS]

    let loadAll: @Sendable () async throws(WindowControlError) -> [WorkspaceLayoutSnapshot]
    let save: @Sendable (WorkspaceLayoutSnapshot) async throws(WindowControlError) -> Void
    let delete: @Sendable (WorkspaceLayoutSnapshot.ID) async throws(WindowControlError) -> Void

    // --- [FILE]

    static func file(directory: FilePath, onFailure: @escaping @Sendable (WindowControlError) -> Void = { _ in }) -> Self {
        let path: @Sendable (WorkspaceLayoutSnapshot.ID) -> FilePath = { id in directory.appending("\(id.rawValue.uuidString).json") }
        return Self(
            loadAll: { () throws(WindowControlError) in
                let files = try persisting(directory) { url in
                    try url.ifPresent { try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) } ?? []
                }
                return files.filter { file in file.pathExtension == "json" }.sorted { lhs, rhs in lhs.lastPathComponent < rhs.lastPathComponent }.compactMap { file in
                    switch Result(catching: { () throws(WindowControlError) -> WorkspaceLayoutSnapshot in
                        try persisting(file.filePath) { url in try JSONLines.decode(WorkspaceLayoutSnapshot.self, from: Data(contentsOf: url)) }
                    }) {
                    case .success(let layout): return layout
                    case .failure(let failure):
                        onFailure(failure)
                        return nil
                    }
                }
            },
            save: { layout throws(WindowControlError) in
                try persisting(path(layout.id)) { url in try url.writeAtomically(JSONLines.encode(layout, using: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]))) }
            }, delete: { id throws(WindowControlError) in _ = try persisting(path(id)) { url in try url.ifPresent { try FileManager.default.removeItem(at: url) } } })
    }

    private static func persisting<Value>(_ path: FilePath, _ body: (URL) throws(any Error) -> Value) throws(WindowControlError) -> Value {
        try WindowControlError.catching(as: { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }, { try body(path.url) })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    // --- [LOGICAL_WORKSPACES]

    var activeWorkspace: LogicalWorkspaceKey? {
        activeDisplay.flatMap { display in activeSpaceByDisplay[display.uuid].map { space in workspaceKey(on: ZoneSurfaceKey(displayUUID: display.uuid, spaceID: space)) } }
    }

    var workspaceKeys: Set<LogicalWorkspaceKey> {
        let current = activeSpaceByDisplay.map { display, space in ZoneSurfaceKey(displayUUID: display, spaceID: space) }
        return Set(layoutWorkspaces.keys).union(windowMembership.values).union(managedSurfaces.union(current).map(workspaceKey(on:)))
    }

    func workspaceKey(for target: WorkspaceTarget) -> LogicalWorkspaceKey? {
        switch target {
        case .active: activeDisplay.map { display in workspaceKey(on: surfaceKey(for: display)) }
        case .space(let id): workspaceKey(for: id)
        case .logical(let key): key
        }
    }

    func accepts(_ key: LogicalWorkspaceKey) -> Bool {
        let surface = key.surface
        return key.slot > 0 && surface.spaceID != 0 && display(uuid: surface.displayUUID)?.isUsable == true
            && (managedSurfaces.isEmpty ? workspaceKeys.contains { $0.surface == surface } : managedSurfaces.contains(surface))
    }

    func workspaceKey(on surface: ZoneSurfaceKey) -> LogicalWorkspaceKey { LogicalWorkspaceKey(surface: surface, slot: activeWorkspaceSlots[surface] ?? 1) }

    func workspaceKey(for spaceID: Tagged<Space, UInt64>?, on preferred: DisplayFrame? = nil, slot: Tagged<VirtualWorkspace, Int>? = nil) -> LogicalWorkspaceKey? {
        spaceID.flatMap { id in
            let screen =
                [preferred, activeDisplay].compactMap(\.self).first { display in activeSpaceByDisplay[display.uuid] == id } ?? displays.first { display in activeSpaceByDisplay[display.uuid] == id }
                ?? orderedWindows.first { window in window.spaceID == id }.flatMap { window in display(id: window.displayID) }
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

    func workspaceSurface(for window: WindowSnapshot) -> ZoneSurfaceKey? { display(id: window.displayID).map { display in ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID) } }

    func workspaceKey(for window: WindowSnapshot) -> LogicalWorkspaceKey? {
        let home = windowMembership[window.id]
        let surface = workspaceSurface(for: window)
        return switch (home, surface) {
        case _ where !window.nativeMembershipConfirmed: nil
        case (let key?, _) where layoutParkedWindows.contains(window.id) || stash.entries[window.id] != nil: key
        case (let key?, let observed?) where key.surface == observed: key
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
        return isProjectedVisible(window, in: key, using: key.flatMap { key in projection(for: key) })
    }

    func isProjectedVisible(_ window: WindowSnapshot, in key: LogicalWorkspaceKey?, using projection: @autoclosure () -> WorkspaceProjection?) -> Bool {
        switch (window.isVisible && window.nativeMembershipConfirmed, window.isSticky, key) {
        case (false, _, _): return false
        case (true, _, _) where window.isSticky || scratchpads.values.contains(window.id): return true
        case (true, false, let key?) where isWorkspaceVisible(key):
            let projected = projection()
            return projected?.offscreen.contains(window.id) != true && projected?.backgroundTabs[window.id] == nil && projected?.nativeTabs.contains(window.id) != true
        case (true, _, let key?) where activeSpaceByDisplay.isEmpty || key.surface.spaceID == 0: return true
        case (true, _, nil) where activeSpaceByDisplay.isEmpty: return true
        case (true, _, _): return false
        }
    }

    func workspaceMembers(_ key: LogicalWorkspaceKey) -> [WindowSnapshot] { orderedWindows.filter { window in workspaceKey(for: window) == key } }

    func workspaceMembershipSource(for window: WindowSnapshot) -> LogicalWorkspaceKey? {
        let sharesNativeTab = window.tabGroupID.map { group in windows.values.contains { other in other.id != window.id && other.pid == window.pid && other.tabGroupID == group } } ?? false
        return window.isVisible && !window.isFullscreen && !window.isSticky && stash.entries[window.id] == nil && !scratchpads.values.contains(window.id) && !sharesNativeTab
            ? workspaceKey(for: window) : nil
    }

    func projection(for key: LogicalWorkspaceKey, using replacement: LogicalWorkspace? = nil, members: [WindowSnapshot]? = nil) -> WorkspaceProjection? {
        display(uuid: key.surface.displayUUID).map { display in
            let workspace = replacement ?? layoutWorkspaces[key]
            let bounds = display.paddedBounds(using: policy.padding)
            let gap = policy.padding.windowGap
            let members = (members ?? workspaceMembers(key)).filter { window in window.isVisible && !window.isFullscreen && stash.entries[window.id] == nil }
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
            let frames =
                geometry.flatMap { solved in strip.map { strip in solved.frames(in: bounds, at: strip.viewport.viewOffset) } } ?? tree?.resolveFrames(
                    in: bounds, gap: gap, minimumSize: policy.minimumWindowSize) ?? [:]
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
                display: display, bounds: bounds, tree: tree, strip: strip, stripGeometry: geometry, frames: visibleFrames, floatingFrames: floatingFrames, backgroundTabs: tabs,
                nativeTabs: nativeTabs, offscreen: offscreen)
        }
    }

    // --- [WORKSPACE_VISIBILITY]

    mutating func moveWorkspaceWindow(_ window: WindowSnapshot, to destination: LogicalWorkspaceKey) -> [DesktopEffect] {
        switch (workspaceMembershipSource(for: window), display(uuid: destination.surface.displayUUID)) {
        case (let source?, let target?) where source != destination && destination.slot > 0 && destination.surface.spaceID != 0 && target.isUsable:
            let id = window.id
            let sourceDisplay = display(uuid: source.surface.displayUUID)
            let relocating = source.surface.displayUUID != destination.surface.displayUUID
            let frame =
                switch sourceDisplay {
                case _ where !relocating: window.frame
                case let original?:
                    WindowPlacement.resolve(
                        .proportional(from: original.usableBounds, to: target.usableBounds), in: target.usableBounds, currentFrame: window.frame, minimumSize: policy.minimumWindowSize)?.frame
                        ?? DisplayFrame.clampedRect(window.frame, to: target.usableBounds, minSize: policy.minimumWindowSize)
                case nil: DisplayFrame.clampedRect(window.frame, to: target.usableBounds, minSize: policy.minimumWindowSize)
                }
            let existingFocus = focusedWindowID
            let parked = layoutParkedWindows.contains(id)
            pendingActivation = nil
            windowMembership[id] = windowMembership[id] ?? source
            rehome(id, to: destination)
            let arrival = window.with { current in (current.displayID, current.spaceID, current.frame) = (target.id, destination.surface.spaceID, frame) }
            windows[id] = arrival
            zoneTabs = zoneTabs.compactMapValues { group in group.retaining { member in member != id } }
            seed([arrival], in: destination)
            switch (existingFocus, layoutWorkspaces[destination]) {
            case (let selected?, let workspace?) where selected == id: layoutWorkspaces[destination] = rememberingLayoutFocus(id, in: workspace, on: destination)
            default: ()
            }
            let revealsArrival = isWorkspaceVisible(destination) && isProjectedVisible(arrival)
            let transferring = source.surface.spaceID != destination.surface.spaceID
            let parking = transferring || (!parked && !revealsArrival)
            let departure: [DesktopEffect] = parking ? [.parkWindow(windowID: id, displayBounds: (sourceDisplay ?? display(for: window) ?? target).bounds, requiringSpace: transferring)] : []
            let sourceActive = workspaceKey(on: source.surface)
            let destinationActive = workspaceKey(on: destination.surface)
            let affected = sourceActive == destinationActive ? [destinationActive] : [sourceActive, destinationActive]
            let settled = affected.flatMap { key in reconcile(key, afterParking: parking ? [id] : [], relocating: relocating ? [id] : []) }
            let focusing: [DesktopEffect]
            switch existingFocus.flatMap({ selected in windows[selected] }) {
            case let current? where (current.id == id && !revealsArrival) || !isProjectedVisible(current):
                let fallback =
                    workspaceMembers(sourceActive).first { candidate in candidate.id != current.id && isProjectedVisible(candidate) }
                    ?? frontmostWindow.flatMap { candidate in candidate.id == current.id ? nil : candidate }
                focusing = fallback.map { candidate in focus(candidate.id) } ?? observeFocus(nil)
            case let current? where current.id == id && parking: focusing = focus(id)
            default: focusing = []
            }
            return departure + settled + focusing
        default: return []
        }
    }

    mutating func requestSpace(for destination: LogicalWorkspaceKey, selecting target: SwitcherCandidate.Target? = nil) -> [DesktopEffect] {
        pendingActivation = WorkspaceActivation(destination: destination, target: target)
        return [.switchNativeSpace(.spaceID(destination.surface.spaceID.rawValue))]
    }

    mutating func activateWorkspace(_ destination: LogicalWorkspaceKey, selecting preferred: WindowSnapshot.ID? = nil) -> [DesktopEffect] {
        pendingActivation = nil
        let source = workspaceKey(on: destination.surface)
        switch activeSpaceByDisplay[destination.surface.displayUUID] {
        case destination.surface.spaceID:
            let switching = source != destination
            let destinationDisplay = (switching || preferred != nil) && destination.slot > 0 ? display(uuid: destination.surface.displayUUID) : nil
            return destinationDisplay.map { display in
                let leavesFocus = switching && focusedWindowID.flatMap { windows[$0] }.flatMap { workspaceKey(for: $0) } == source
                let departures = switching ? workspaceMembers(source).filter { window in windowMembership[window.id] == nil } : []
                departures.forEach { window in windowMembership[window.id] = source }
                let cancelled = cancelStripSwipe()
                layoutWorkspaces[source]?.stripMotion = nil
                activeWorkspaceSlots[source.surface] = destination.slot
                let arrivals = workspaceMembers(destination)
                seed(arrivals, in: destination)
                switch (preferred, layoutWorkspaces[destination]) {
                case (let id?, let workspace?): layoutWorkspaces[destination] = rememberingLayoutFocus(id, in: workspace, on: destination)
                default: ()
                }
                let focusID =
                    preferred ?? layoutWorkspaces[destination]?.focused.flatMap { id in windows[id].map({ isProjectedVisible($0) }) == true ? id : nil }
                    ?? arrivals.first { isProjectedVisible($0) }?.id
                let toast = DesktopEffect.flashToast(title: String(localized: "Workspace \(destination.slot.rawValue)"), subtitle: nil, displayID: display.id)
                return cancelled + reconcile(destination, focusing: focusID, explicitly: preferred != nil) + (leavesFocus && focusID == nil ? observeFocus(nil) : []) + (switching ? [toast] : [])
            } ?? []
        default: return accepts(destination) ? requestSpace(for: destination) : []
        }
    }

    mutating func toggleScratchpad(named name: String) -> [DesktopEffect] {
        switch scratchpads[name].flatMap({ id in windows[id] }) {
        case let window? where !window.isHidden && window.id == focusedWindowID:
            windows[window.id]?.isHidden = true
            return [parking(window)] + observeFocus(nil)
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
        let windows: [DesktopCaptureCandidate<WindowSnapshot.ID>] = orderedWindows.filter { isProjectedVisible($0) }.compactMap { window in
            display(for: window).map { display in
                DesktopCaptureCandidate(
                    id: window.id, bundleID: window.bundleID, title: window.title, frame: window.frame, displayFrame: display,
                    launchTarget: window.documentURL.map { url in url.isFileURL ? .file(url: url) : .url(url: url) } ?? .appBundle(bundleID: window.bundleID),
                    zones: zoneIndices(covering: window, on: display), documentURL: window.documentURL)
            }
        }
        return DesktopCaptureEditorModel(name: name, displays: displays, windows: windows, snapshotID: id)
    }

    mutating func applyWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        workspacePlacementRevision += 1
        let plan = WorkspacePlacementPlan(revision: workspacePlacementRevision, layout: layout, firstArrivalRank: nextCreationRank, phases: Array(repeating: .resolving, count: layout.apps.count))
        pendingWorkspacePlacement = plan
        let inventory = workspacePlacementWindows(for: plan)
        let writes = reconcileWorkspacePlacement(in: inventory)
        return pendingWorkspacePlacement.map { plan in
            let matchingSlots = Set(plan.candidates(in: inventory).map(\.index))
            let missing = plan.phases.indices.filter { index in plan.phases[index] == .resolving && !matchingSlots.contains(index) }
            missing.forEach { index in pendingWorkspacePlacement?.phases[index] = .launching }
            let launches = OrderedSet(missing.map(plan.launch(for:))).map { launch in DesktopEffect.launchTarget(target: launch.target, bundleID: launch.bundleID) }
            let expires = plan.phases.contains(where: \.awaitsWindow)
            let expiry = DesktopEffect.scheduleWorkspacePlacementExpiry(revision: plan.revision, delay: policy.windowReadinessTimeout)
            return (expires ? [expiry] : []) + writes + launches
        } ?? writes
    }

    mutating func acceptWorkspaceLaunch(_ target: WorkspaceLaunchTarget, bundleID: String, owner: ProcessInstance) {
        settleWorkspaceLaunch(.init(target: target, bundleID: bundleID), as: .waiting(owner))
    }

    mutating func refuseWorkspaceLaunch(_ target: WorkspaceLaunchTarget, bundleID: String) { settleWorkspaceLaunch(.init(target: target, bundleID: bundleID), as: .failed) }

    private mutating func settleWorkspaceLaunch(_ launch: WorkspacePlacementPlan.Launch, as phase: WorkspacePlacementPlan.Phase) {
        pendingWorkspacePlacement = pendingWorkspacePlacement.map { current in
            var next = current
            next.phases = current.phases.indices.map { index in current.phases[index] == .launching && current.launch(for: index) == launch ? phase : current.phases[index] }
            return next
        }
    }

    mutating func expireWorkspacePlacement(revision: UInt64) -> [DesktopEffect] {
        switch pendingWorkspacePlacement {
        case let plan? where plan.revision == revision: pendingWorkspacePlacement?.phases = plan.phases.map { phase in phase.pending ? .expired : phase }
        default: ()
        }
        return []
    }

    mutating func reconcileWorkspacePlacement() -> [DesktopEffect] {
        switch pendingWorkspacePlacement {
        case let plan? where plan.phases.contains(where: \.awaitsWindow): return reconcileWorkspacePlacement(in: workspacePlacementWindows(for: plan))
        case .some, nil: return []
        }
    }

    private func workspacePlacementWindows(for plan: WorkspacePlacementPlan) -> [WindowSnapshot] {
        let byWorkspace = Dictionary(grouping: orderedWindows, by: { workspaceKey(for: $0) })
        return byWorkspace.flatMap { key, members -> [WindowSnapshot] in
            let candidates = members.filter { window in !window.isFullscreen && stash.entries[window.id] == nil && plan.expectsWindow(bundleID: window.bundleID, pid: window.pid) }
            let projection = key.flatMap { key in !candidates.isEmpty && isWorkspaceVisible(key) ? self.projection(for: key, members: members) : nil }
            return candidates.filter { window in isProjectedVisible(window, in: key, using: projection) }
        }
    }

    private mutating func reconcileWorkspacePlacement(in inventory: [WindowSnapshot]) -> [DesktopEffect] {
        pendingWorkspacePlacement.map { plan in
            let matches = WorkspacePlacementPlan.resolvedMatches(in: plan.candidates(in: inventory))
            return written(matches.map { match in windows[match.windowID].flatMap { window in placeWorkspaceWindow(window, at: match.index) } })
        } ?? []
    }

    private mutating func placeWorkspaceWindow(_ window: WindowSnapshot, at index: Int) -> FrameWriteRequest? {
        (pendingWorkspacePlacement?.layout.apps[index]).flatMap { app in
            pendingWorkspacePlacement?.usedWindows[window.id] = window.creationRank
            let display = display(uuid: app.displayUUID) ?? activeDisplay
            let frame = display.map { workspaceFrame(for: app, on: $0) }
            let request = frame.flatMap { frame in move(window.id, to: frame, on: display, history: .record, reasserting: display?.id != window.displayID) }
            let unchanged = frame == window.frame && frame?.isFiniteNonEmpty == true && display?.id == window.displayID
            let settled = request.map { WorkspacePlacementPlan.Phase.writing($0, from: window) } ?? (unchanged ? .placed : .failed)
            pendingWorkspacePlacement?.phases[index] = settled
            switch settled {
            case .placed: retainWorkspaceFrame(of: window.id)
            default: ()
            }
            return request
        }
    }

    mutating func settleWorkspacePlacement(_ request: FrameWriteRequest, accepted: Bool) {
        switch pendingWorkspacePlacement?.write(matching: request) {
        case (let index, let source)?:
            let placed = accepted && windows[source.id]?.creationRank == source.creationRank
            pendingWorkspacePlacement?.phases[index] = placed ? .placed : .failed
            switch placed ? source.id : nil {
            case let id?: retainWorkspaceFrame(of: id)
            case nil: ()
            }
        case nil: ()
        }
    }

    func workspacePlacementUpdates(since previous: Self) -> [WorkspacePlacementProgress] {
        switch (previous.pendingWorkspacePlacement, pendingWorkspacePlacement) {
        case (let prior?, let current?) where prior.revision != current.revision && prior.hasPending: [prior.summarize(supersededBy: current.revision), current.progress]
        case (let prior, let current?) where prior?.progress != current.progress: [current.progress]
        default: []
        }
    }

    private mutating func retainWorkspaceFrame(of id: WindowSnapshot.ID) {
        let observed = windows[id].flatMap(workspaceKey(for:))
        let mode = observed.flatMap { key in layoutWorkspaces[key]?.mode } ?? policy.defaultLayoutMode
        switch mode == .float ? nil : windowMembership[id] ?? observed {
        case let key?:
            var workspace = layoutWorkspaces[key] ?? LogicalWorkspace(policy: policy)
            workspace.tiling = workspace.tiling.settingState(.floating, for: id)
            workspace.stripMotion = nil
            layoutWorkspaces[key] = workspace
        case nil: ()
        }
    }

    func workspacePlacementFeedback(since previous: Self) -> DesktopEffect? {
        pendingWorkspacePlacement.flatMap { plan in
            let progress = plan.progress
            return previous.pendingWorkspacePlacement?.progress != progress
                ? .flashToast(title: plan.layout.name, subtitle: String(localized: "\(progress.placed) placed, \(progress.pending) pending, \(progress.failed) failed"), displayID: activeDisplayID)
                : nil
        }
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
