public import Containers
public import CoreGraphics
public import Desktop
public import Foundation
internal import Processes
public import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowSnapshot: Editable, Identifiable, Hashable, Codable, Sendable {
    public let id: Tagged<Self, CGWindowID>
    public internal(set) var instance: UUID?
    public let pid: pid_t
    public let bundleID: String
    public let appName: String
    public internal(set) var title: String
    public internal(set) var frame: CGRect
    public internal(set) var displayID: Display.ID
    public internal(set) var spaceID: Tagged<Space, UInt64>
    public internal(set) var nativeMembershipConfirmed = true
    public internal(set) var role: String?
    public internal(set) var subrole: String?
    public internal(set) var cornerRadii: BezelRadii
    public internal(set) var isMinimized = false
    public internal(set) var isHidden = false
    public internal(set) var isFullscreen = false
    public internal(set) var isSticky = false
    var stickyByRule: Bool?
    public internal(set) var opacity: Float = 1
    public internal(set) var mruRank = 0
    public internal(set) var stackingOrder = Int.max
    public internal(set) var creationRank = 0
    public internal(set) var tabGroupID: String?
    var process: ProcessInstance?
    var ownerConnection: Int32?
    public internal(set) var documentURL: URL?

    var isVisible: Bool { !isMinimized && !isHidden }

    var ruleTarget: RuleTarget { RuleTarget(appBundleID: bundleID, title: title, role: role, subrole: subrole) }

    var displayTitle: String { title.isEmpty ? appName : title }

    // --- [IDENTITY]

    var hasIdentity: Bool { instance != nil && process?.pid == pid && ownerConnection.map { $0 != 0 } == true }

    func matches(_ other: Self) -> Bool {
        hasIdentity && (id, instance, creationRank, pid, process, ownerConnection) == (other.id, other.instance, other.creationRank, other.pid, other.process, other.ownerConnection)
    }

    func matches(_ record: WindowRecord) -> Bool { record.ownerConnection != 0 && (id.rawValue, pid, ownerConnection) == (record.id, record.ownerPID, record.ownerConnection) }

    func continues(_ prior: Self) -> Bool {
        func agrees<Evidence: Equatable>(_ evidence: KeyPath<Self, Evidence?>) -> Bool {
            switch (self[keyPath: evidence], prior[keyPath: evidence]) {
            case (let current?, let known?): current == known
            case (nil, _), (_, nil): true
            }
        }
        return (id, pid) == (prior.id, prior.pid) && agrees(\.instance) && agrees(\.process) && agrees(\.ownerConnection)
    }

    func isSameOccupant(as prior: Self) -> Bool { creationRank == prior.creationRank && continues(prior) }

    func settingAlpha(_ alpha: Float) -> DesktopEffect { .setWindowAlpha(window: self, alpha: alpha) }
}

public struct DesktopSnapshot: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        case idle
        case radial
        case dragging
        case switcher
        case zoneEditing
        case capturingWorkspace
        case swiping
    }

    public let displays: [Display]
    public let activeDisplayID: Display.ID?
    public let activeSpaceID: Tagged<Space, UInt64>?
    public let windows: [WindowSnapshot]
    public let focusedWindowID: WindowSnapshot.ID?
    public let zones: ZoneStore
    public let stashed: [StashedWindow<WindowSnapshot.ID>]
    public let workspaces: [WorkspaceSnapshot]
    public let workspaceLayouts: [WorkspaceLayoutSnapshot]
    public let activeWorkspace: LogicalWorkspaceKey?
    public let placement: WorkspacePlacementProgress?
    public let projectedWindowIDs: Set<WindowSnapshot.ID>
    public let mode: Mode
}

extension DesktopSnapshot {
    public init() { self.init(DesktopState()) }

    init(_ state: DesktopState) {
        let windows = state.orderedWindows
        let members = Dictionary(grouping: windows, by: { window in state.workspaceKey(for: window) })
        let workspaces = state.workspaceKeys.sorted { lhs, rhs in
            (lhs.surface.displayUUID.uuidString, lhs.surface.spaceID, lhs.slot) < (rhs.surface.displayUUID.uuidString, rhs.surface.spaceID, rhs.slot)
        }.map { key in WorkspaceSnapshot(id: key, mode: state.layoutMode(for: key), windowIDs: members[key, default: []].map(\.id), isVisible: state.isWorkspaceVisible(key)) }
        self.init(
            displays: state.displays, activeDisplayID: state.activeDisplayID, activeSpaceID: state.activeSpaceID, windows: windows, focusedWindowID: state.focusedWindowID, zones: state.zones,
            stashed: state.stash.sorted { lhs, rhs in lhs.id < rhs.id }, workspaces: workspaces,
            workspaceLayouts: state.workspaceLayouts.values.sorted { lhs, rhs in (lhs.name, lhs.id) < (rhs.name, rhs.id) }, activeWorkspace: state.activeWorkspace,
            placement: state.pendingWorkspacePlacement?.progress, projectedWindowIDs: state.projectedWindowIDs(in: members), mode: Mode(state.interactionMode))
    }
}

extension DesktopSnapshot.Mode {
    fileprivate init(_ mode: InteractionMode) {
        self =
            switch mode {
            case .idle: .idle
            case .radial: .radial
            case .dragging: .dragging
            case .switcher: .switcher
            case .zoneEditing: .zoneEditing
            case .capturingWorkspace: .capturingWorkspace
            case .swiping: .swiping
            }
    }
}
