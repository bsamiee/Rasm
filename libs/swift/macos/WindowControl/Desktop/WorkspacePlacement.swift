internal import Algorithms
public import CasePaths
internal import Containers
public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
public import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup @TaggedCodable public enum WorkspaceLaunchTarget: Hashable, Sendable {
    case appBundle(bundleID: String)
    case file(url: URL)
    case url(url: URL)
    case executable(url: URL, arguments: [String])
}

@MemberwiseInit(.public) public struct WorkspaceAppSnapshot: Hashable, Codable, Sendable {
    public let bundleID: String
    @Init(.public) public internal(set) var displayUUID: UUID?
    public let normalizedFrame: CGRect
    public var zoneIndices: [Int] = []
    public var launchTarget: WorkspaceLaunchTarget? = nil
    public var windowTitle: String? = nil
    public var documentURL: URL? = nil
}

@MemberwiseInit(.public) public struct WorkspaceLayoutSnapshot: Identifiable, Hashable, Codable, Sendable {
    public let id: Tagged<Self, UUID>
    public let name: String
    public let displays: [Display]
    public let apps: [WorkspaceAppSnapshot]

    var persistable: Self { excludingDisplays(Set(displays.lazy.filter { $0.configuration.registeredUUID == nil }.map(\.uuid))) }

    func excludingDisplays(_ ids: Set<UUID>) -> Self {
        Self(
            id: id, name: name, displays: displays.filter { display in !ids.contains(display.uuid) },
            apps: apps.map { app in
                var kept = app
                kept.displayUUID = app.displayUUID.flatMap { display in ids.contains(display) ? nil : display }
                return kept
            })
    }
}

@MemberwiseInit(.fileprivate) public struct WorkspacePlacementProgress: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let layoutID: WorkspaceLayoutSnapshot.ID
    public let total: Int
    public let placed: Int
    public let failed: Int
    public let expired: Int
    public let supersededBy: UInt64?

    public var superseded: Int { supersededBy == nil ? 0 : total - placed - failed }
    public var pending: Int { total - placed - failed - superseded }
}

struct WorkspacePlacementPlan: Equatable, Sendable {
    struct Launch: Hashable, Sendable {
        let target: WorkspaceLaunchTarget
        let bundleID: String
    }

    fileprivate struct Match {
        enum Evidence: Comparable {
            case bundle
            case title
            case document
            case documentAndTitle
        }

        let index: Int
        let windowID: WindowSnapshot.ID
        let evidence: Evidence
    }

    struct Write: Equatable, Sendable {
        let revision: UInt64
        let index: Int
        let request: FrameWriteRequest
        let window: WindowSnapshot
        let source: Display?
        let destination: Display
    }

    enum Phase: Equatable, Sendable {
        case resolving
        case launching
        case waiting(ProcessInstance)
        case writing
        case placed
        case failed
        case expired

        var awaitsWindow: Bool {
            switch self {
            case .resolving, .waiting: true
            case .launching, .writing, .placed, .failed, .expired: false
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
    var layout: WorkspaceLayoutSnapshot
    let firstArrivalRank: Int
    var phases: [Phase]
    var usedWindows: [WindowSnapshot.ID: Int] = [:]
    var writes: [CGWindowID: Write] = [:]

    var hasPending: Bool { phases.contains(where: \.pending) }
    var progress: WorkspacePlacementProgress { summarize(supersededBy: nil) }
    var expired: Self {
        var plan = settling { _, _, phase in phase.pending ? .expired : phase }
        plan.writes.removeAll()
        return plan
    }

    var expected: (bundleIDs: Set<String>, pids: Set<pid_t>) {
        (
            Set(zip(phases, layout.apps).lazy.filter { phase, _ in phase == .resolving }.map(\.1.bundleID)),
            Set(
                phases.lazy.compactMap { phase in
                    switch phase {
                    case .waiting(let owner): owner.pid
                    case .resolving, .launching, .writing, .placed, .failed, .expired: nil
                    }
                })
        )
    }

    func launch(for index: Int) -> Launch {
        let app = layout.apps[index]
        return Launch(target: app.launchTarget ?? .appBundle(bundleID: app.bundleID), bundleID: app.bundleID)
    }

    fileprivate func candidates(in windows: [WindowSnapshot]) -> [Match] {
        let inventory = windows.compactMap { window in
            usedWindows[window.id] == window.creationRank ? nil : (window: window, document: window.documentURL?.standardized)
        }
        let byBundle = inventory.grouped(by: \.window.bundleID)
        let byOwner = inventory.grouped(by: \.window.process)
        return phases.indices.flatMap { index -> [Match] in
            let app = layout.apps[index]
            let phase = phases[index]
            let eligible: [(window: WindowSnapshot, document: URL?)] =
                switch phase {
                case .resolving: byBundle[app.bundleID, default: []]
                case .waiting(let owner): byOwner[owner, default: []]
                case .launching, .writing, .placed, .failed, .expired: []
                }
            let document = app.documentURL?.standardized
            return eligible.compactMap { window, observed in
                let evidence: Match.Evidence? =
                    switch (document, app.windowTitle) {
                    case (let requested?, let title) where observed == requested: title == window.title ? .documentAndTitle : .document
                    case (.some, _): nil
                    case (nil, let title?): window.title == title ? .title : nil
                    case (nil, nil): phase == .resolving || window.creationRank >= firstArrivalRank ? .bundle : nil
                    }
                return evidence.map { Match(index: index, windowID: window.id, evidence: $0) }
            }
        }
    }

    fileprivate func resolvedMatches(in candidates: [Match]) -> [Match] {
        let rounds = sequence(state: candidates) { remaining -> [Match]? in
            let bySlot = Dictionary(grouping: remaining, by: \.index)
            let byWindow = Dictionary(grouping: remaining, by: \.windowID).compactMapValues(Self.strongest)
            let unique = bySlot.values.compactMap(Self.strongest).filter { match in byWindow[match.windowID]?.index == match.index }
            return unique.first.map { _ in
                let occupied = Set(unique.map(\.windowID))
                let assigned = Set(unique.map(\.index))
                remaining.removeAll { match in occupied.contains(match.windowID) || assigned.contains(match.index) }
                return unique
            }
        }
        let matches = rounds.joined().keyed(by: \.index)
        return phases.indices.compactMap { matches[$0] }
    }

    private static func strongest(_ candidates: [Match]) -> Match? {
        let best = candidates.max { lhs, rhs in lhs.evidence < rhs.evidence }
        return best.flatMap { match in candidates.lazy.filter { $0.evidence == match.evidence }.dropFirst().first == nil ? match : nil }
    }

    fileprivate func settling(_ next: (Self, Int, Phase) -> Phase) -> Self {
        var plan = self
        plan.phases = phases.indexed().map { index, phase in next(self, index, phase) }
        return plan
    }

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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {

    // --- [LAYOUTS]

    func workspaceLayout(named name: String) -> WorkspaceLayoutSnapshot? {
        workspaceLayouts.values.filter { layout in layout.name.caseInsensitiveCompare(name) == .orderedSame }.min { lhs, rhs in lhs.id < rhs.id }
    }

    mutating func saveWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot, captured: Bool = false) -> [DesktopEffect] {
        workspaceLayouts[layout.id] = layout
        let saved = DesktopEffect.persistWorkspaceLayout(layout)
        return captured
            ? [saved, .flashToast(title: layout.name, subtitle: String(localized: "Captured \(layout.apps.count) windows", bundle: .module), displayID: activeDisplayID)]
            : [saved]
    }

    mutating func finishWorkspaceCapture(_ opening: UUID, saving layout: WorkspaceLayoutSnapshot?) -> [DesktopEffect] {
        let isOpen = interactionMode[case: \.capturingWorkspace]?.opening == opening
        interactionMode = isOpen ? .idle : interactionMode
        return (isOpen ? layout : nil).map { layout in saveWorkspaceLayout(layout, captured: true) } ?? []
    }

    mutating func captureWorkspaceLayout(named name: String, id: WorkspaceLayoutSnapshot.ID) -> [DesktopEffect] {
        saveWorkspaceLayout(captureModel(named: name, id: id).snapshot, captured: true)
    }

    mutating func beginWorkspaceCapture(named name: String, id: WorkspaceLayoutSnapshot.ID) -> [DesktopEffect] {
        let teardown = exitInteractionMode()
        let capture = captureModel(named: name, id: id)
        interactionMode = .capturingWorkspace(capture)
        return teardown
    }

    private func captureModel(named name: String, id: WorkspaceLayoutSnapshot.ID) -> DesktopCaptureEditorModel<WindowSnapshot.ID> {
        let located = projectedWindows().compactMap { window in
            display(for: window).map { display in (window: window, display: display, surface: ZoneSurfaceKey(displayUUID: display.uuid, spaceID: window.spaceID)) }
        }
        let layouts = located.keyed(by: \.surface).compactMapValues { item in zones.layout(for: item.surface)?.resolved(in: item.display.usableBounds) }
        let windows = located.map { window, display, surface in
            DesktopCaptureCandidate(
                id: window.id, bundleID: window.bundleID, title: window.title, frame: window.frame, display: display,
                launchTarget: window.documentURL.map { url in url.isFileURL ? .file(url: url) : .url(url: url) } ?? .appBundle(bundleID: window.bundleID),
                zones: layouts[surface].map { zoneIndices(covering: window, on: surface, in: $0) } ?? [], documentURL: window.documentURL, instance: window.instance, isMinimized: window.isMinimized)
        }
        return DesktopCaptureEditorModel(name: name, displays: displays, windows: windows, snapshotID: id)
    }

    private func zoneIndices(covering window: WindowSnapshot, on surface: ZoneSurfaceKey, in layout: ZoneLayout.Resolved) -> [Int] {
        func exact(_ indices: [Int]) -> [Int]? { layout.combinedZonesRect(indices) == window.frame ? indices : nil }
        return exact(rememberedIndices(for: window, on: surface, in: layout))
            ?? exact(layout.rects.indices.filter { index in layout.rects[index].isFiniteNonEmpty && window.frame.contains(layout.rects[index]) }) ?? []
    }

    // --- [PLACEMENT]

    mutating func applyWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        workspacePlacementRevision += 1
        pendingWorkspacePlacement = WorkspacePlacementPlan(
            revision: workspacePlacementRevision, layout: layout, firstArrivalRank: nextCreationRank, phases: Array(repeating: .resolving, count: layout.apps.count))
        return []
    }

    mutating func placeWorkspaceLayout(_ layout: WorkspaceLayoutSnapshot) -> [DesktopEffect] {
        pendingWorkspacePlacement?.layout = layout
        return reconcileWorkspacePlacement(launchingMissing: true)
    }

    mutating func acceptWorkspaceLaunch(_ target: WorkspaceLaunchTarget, bundleID: String, owner: ProcessInstance) {
        settleWorkspaceLaunch(.init(target: target, bundleID: bundleID), as: .waiting(owner))
    }

    mutating func refuseWorkspaceLaunch(_ target: WorkspaceLaunchTarget, bundleID: String) { settleWorkspaceLaunch(.init(target: target, bundleID: bundleID), as: .failed) }

    private mutating func settleWorkspaceLaunch(_ launch: WorkspacePlacementPlan.Launch, as phase: WorkspacePlacementPlan.Phase) {
        pendingWorkspacePlacement = pendingWorkspacePlacement?.settling { plan, index, held in held == .launching && plan.launch(for: index) == launch ? phase : held }
    }

    mutating func reconcileWorkspacePlacement(launchingMissing: Bool = false) -> [DesktopEffect] {
        switch pendingWorkspacePlacement {
        case let plan? where plan.phases.contains(where: \.awaitsWindow):
            let expected = plan.expected
            let inventory = projectedWindows { window in !window.isFullscreen && stash[id: window.id] == nil && (expected.pids.contains(window.pid) || expected.bundleIDs.contains(window.bundleID)) }
            let candidates = plan.candidates(in: inventory)
            let matches = plan.resolvedMatches(in: candidates)
            let writes = written(matches.map { match in windows[match.windowID].flatMap { window in placeWorkspaceWindow(window, at: match.index) } })
            let missing: [Int] =
                (launchingMissing ? pendingWorkspacePlacement : nil).map { current in
                    let assigned = Set(matches.map(\.windowID))
                    let available = Set(candidates.lazy.filter { !assigned.contains($0.windowID) }.map(\.index))
                    return current.phases.indices.filter { index in current.phases[index] == .resolving && !available.contains(index) }
                } ?? []
            missing.forEach { index in pendingWorkspacePlacement?.phases[index] = .launching }
            let launches = OrderedSet(missing.map(plan.launch(for:)))
            return writes + launches.map { launch in DesktopEffect.launchTarget(target: launch.target, bundleID: launch.bundleID) }
        case .some, nil: return []
        }
    }

    private mutating func placeWorkspaceWindow(_ window: WindowSnapshot, at index: Int) -> FrameWriteRequest? {
        (pendingWorkspacePlacement?.layout.apps[index]).flatMap { app in
            pendingWorkspacePlacement?.usedWindows[window.id] = window.creationRank
            let registered = app.displayUUID.flatMap { id in displays.first { display in display.configuration.registeredUUID == id && display.isUsable && !display.isRetired } }
            let destination = registered ?? activeDisplay.flatMap { $0.isRetired ? nil : $0 }
            let frame = destination.map { display in workspaceFrame(for: app, on: display, usingZones: registered != nil) }
            let request = frame.flatMap { frame in move(window.id, to: frame, on: destination) }
            switch (request, destination) {
            case (let request?, let target?):
                let source = display(id: window.displayID)
                pendingWorkspacePlacement?.writes[request.windowID] = .init(revision: workspacePlacementRevision, index: index, request: request, window: window, source: source, destination: target)
                pendingWorkspacePlacement?.phases[index] = .writing
            case (nil, let target?) where window.hasIdentity && window.nativeMembershipConfirmed && frame == window.frame && window.frame.isFiniteNonEmpty && target.id == window.displayID:
                pendingWorkspacePlacement?.phases[index] = .placed
                retainWorkspaceFrame(of: window.id)
            default: pendingWorkspacePlacement?.phases[index] = .failed
            }
            return request
        }
    }

    private func workspaceFrame(for app: WorkspaceAppSnapshot, on display: Display, usingZones: Bool) -> CGRect {
        (usingZones ? resolvedZones(on: display) : nil).flatMap { zones in
            app.zoneIndices.allSatisfy { index in zones.rect(at: index) != nil } ? zones.combinedZonesRect(app.zoneIndices) : nil
        } ?? app.normalizedFrame.denormalized(in: display.usableBounds).clamped(to: display.usableBounds, minSize: policy.minimumWindowSize)
    }

    mutating func settleWorkspacePlacement(_ write: WorkspacePlacementPlan.Write?, accepted: Bool) {
        switch write {
        case let write? where pendingWorkspacePlacement?.writes[write.request.windowID] == write:
            let id = write.window.id
            pendingWorkspacePlacement?.writes[write.request.windowID] = nil
            switch windows[id] {
            case let current? where accepted && current.nativeMembershipConfirmed && current.matches(write.window) && write.source?.isRetired != true && !write.destination.isRetired:
                pendingWorkspacePlacement?.phases[write.index] = .placed
                saveFrameHistory(current.frame, after: write.window.frame, for: write.window, on: write.source)
                retainWorkspaceFrame(of: id)
            default: pendingWorkspacePlacement?.phases[write.index] = .failed
            }
        case .some, nil: ()
        }
    }

    private mutating func retainWorkspaceFrame(of id: WindowSnapshot.ID) {
        let observed = windows[id].flatMap(workspaceKey(for:))
        switch managed[id]?.home ?? observed {
        case let key? where layoutMode(for: observed) != .float: layoutWorkspaces[key] = floating(id, in: key).settled
        case .some, nil: ()
        }
    }

    mutating func expireWorkspacePlacement(revision: UInt64) -> [DesktopEffect] {
        pendingWorkspacePlacement = pendingWorkspacePlacement.map { plan in plan.revision == revision ? plan.expired : plan }
        return []
    }

    func workspacePlacementUpdates(since previous: Self) -> [WorkspacePlacementProgress] {
        switch (previous.pendingWorkspacePlacement, pendingWorkspacePlacement) {
        case (let prior?, let current?) where prior.revision != current.revision && prior.hasPending: [prior.summarize(supersededBy: current.revision), current.progress]
        case (let prior, let current?) where prior?.progress != current.progress: [current.progress]
        case (let prior?, nil) where prior.hasPending: [prior.expired.progress]
        default: []
        }
    }

    func workspacePlacementFeedback(since previous: Self) -> [DesktopEffect] {
        switch (pendingWorkspacePlacement?.layout.name, pendingWorkspacePlacement?.progress) {
        case (let name?, let progress?) where previous.pendingWorkspacePlacement?.progress != progress:
            let counts = String(localized: "\(progress.placed) placed, \(progress.pending) pending, \(progress.failed) failed", bundle: .module)
            return [.flashToast(title: name, subtitle: counts, displayID: activeDisplayID)]
        case (_, _): return []
        }
    }
}
