internal import Algorithms
internal import AppKit
internal import Concurrency
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import Applications
internal import CasePathsCore
internal import Color
internal import Encoding
internal import Foundation
internal import Processes
internal import Rendering
internal import Subprocess
internal import System
internal import Tagged
internal import UniformTypeIdentifiers
internal import Desktop
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct WindowIdentity: Sendable {
    let process: ProcessInstance?
    let title: String?
    let role: String?
    let subrole: String?
    let tabGroupID: String?
    let documentURL: URL?
}

private enum TabMembership: Sendable {
    case separate
    case complete(Set<CGWindowID>)
    case linked(Set<CGWindowID>)
    case identified(String)
}

// --- [SERVICES] ------------------------------------------------------------------------

struct WindowServerSession: Sendable {
    // --- [STATE]

    let connection: ServerConnection
    let parkRegistry: UnmanagedSpaceRegistry
    let workers: ProcessAXWorkerPool
    private let accessor: AXWindowAccess
    let frames: FrameWriter
    let wallpaper: WallpaperPaletteService<ContinuousClock>
    private let menuBar: MenuBarClearanceMonitor
    private let hud: HUDPresenter
    private let clock: any Clock<Duration>

    init(stateDirectory: FilePath?, hud: HUDPresenter, clock: any Clock<Duration>) throws(WindowServerError) {
        connection = try ServerConnection()
        workers = ProcessAXWorkerPool(connectionID: connection.sharedConnectionID)
        accessor = .live(in: workers)
        parkRegistry = UnmanagedSpaceRegistry(client: .live(connection, accessor: accessor), stateDirectory: stateDirectory)
        frames = FrameWriter(accessor: accessor, policy: FrameWritePolicy(verifyReadBack: true))
        wallpaper = WallpaperPaletteService(captureService: CaptureService(connection: connection))
        menuBar = MenuBarClearanceMonitor(connection: connection)
        self.hud = hud
        self.clock = clock
    }

    // --- [EFFECTS]

    func perform(_ effect: DesktopEffect, settings: WindowSettings, on display: DisplayFrame?) async throws(ControlError) {
        try await ControlError.catching { [clock] in
            switch effect {
            case .focusWindow(let windowID, let pid, let sameAppHandoff):
                try await revealWindow(windowID.rawValue, of: pid)
                try await frames.focus(windowID: windowID.rawValue, pid: pid, handoff: sameAppHandoff ? settings.policy.focusHandoffDelay : nil, clock: clock)
                try await confirmFocus(of: windowID.rawValue, pid: pid, policy: settings.policy, clock: clock)
            case .activateApplication(let pid):
                try request(pid) { app in app.isActive || app.activate() }
                try await confirmActivation(subject: "activate pid \(pid)", policy: settings.policy, clock: clock) { _ in await Self.isFrontmost(pid) }
            case .hideApplication(let pid), .performSystemCommand(_, let pid, .hide): try request(pid) { app in app.isHidden || app.hide() }
            case .quitApplication(let pid), .performSystemCommand(_, let pid, .quit): try request(pid) { app in app.terminate() }
            case .warpCursor(let point): try CursorController(connection: connection).warp(to: point)
            case .setWindowAlpha(let windowID, let alpha): try connection.performTransaction([.alpha(windowID.rawValue, alpha)])
            case .performSystemCommand(let windowID, let pid, .fullscreen): try await perform(.enterFullScreen, on: windowID, pid: pid)
            case .performSystemCommand(let windowID, let pid, .minimize): try await perform(.minimize, on: windowID, pid: pid)
            case .performSystemCommand(let windowID, let pid, .minimizeOthers): try await perform(.minimizeAll, on: windowID, pid: pid)
            case .performSystemCommand(let windowID, let pid, .close): try await perform(.close, on: windowID, pid: pid)
            case .parkWindow(let windowID, let displayBounds, let requiringSpace): _ = try parkRegistry.park(windowID: windowID.rawValue, displayBounds: displayBounds, requiringSpace: requiringSpace)
            case .unparkWindow(let windowID, let spaceID): _ = try parkRegistry.unpark(windowID: windowID.rawValue, targetSpaceID: spaceID?.rawValue)
            case .presentRadialMenu, .presentZonePreview, .presentFocusBorder:
                try await hud.perform(effect, policy: settings.policy, connection: connection, accent: accent(settings.overlays.accent, on: display))
            case .flashToast(_, _, let displayID):
                let clearance = settings.overlays.avoidsOccupiedMenuBar ? await menuBar.refresh() : []
                try await hud.perform(effect, policy: settings.policy, connection: connection, clearance: clearance.first { area in area.displayID == (displayID ?? display?.id)?.rawValue })
            case .hideRadialMenu, .hideZonePreview, .hideFocusBorder, .hideWorkspaceNavigation, .presentSwitcher, .hideSwitcher, .presentZoneEditor, .hideZoneEditor, .presentWorkspaceCapture,
                .hideWorkspaceCapture:
                try await hud.perform(effect, policy: settings.policy, connection: connection)
            case .launchTarget(let target, let bundleID): _ = try await launch(target, bundleID: bundleID)
            case .syncWindowNotifications(let windowIDs): connection.setObservedWindows(windowIDs.lazy.map(\.rawValue))
            case .switchNativeSpace, .writeFrames, .animateStrip, .refreshWorkspaceNavigation, .persistWorkspaceLayout, .deleteWorkspaceLayout, .scheduleWorkspacePlacementExpiry, .scheduleStashReveal,
                .cancelStashReveal, .reconcileHotKeys:
                ()
            }
        }
    }

    private func request(_ pid: pid_t, _ action: (NSRunningApplication) -> Bool) throws(WindowServerError) {
        switch NSRunningApplication(processIdentifier: pid).flatMap({ app in app.isTerminated ? nil : app }) {
        case let app? where action(app): break
        case let app?: throw .init(subject: app.localizedName ?? "pid \(pid)", reason: .refused)
        default: throw .init(subject: "pid \(pid)", reason: .noSuchProcess)
        }
    }

    func refreshNavigation(_ key: LogicalWorkspaceKey, in desktop: DesktopState) async {
        let projection = WorkspaceNavigation(key, in: desktop)
        let tint = projection == nil ? nil : await accent(desktop.settings.overlays.accent, on: projection?.display)
        await hud.refreshNavigation(projection, on: key.surface.displayUUID, accent: tint)
    }

    func presentSwitcherActivationFailure(_ failure: ControlError, session: UInt64, on displayID: DisplayFrame.ID?, settings: WindowSettings) async {
        let clearance = settings.overlays.avoidsOccupiedMenuBar ? await menuBar.refresh() : []
        await hud.presentSwitcherActivationFailure(failure, session: session, on: displayID, for: settings.policy.flashDuration, clearance: clearance.first { $0.displayID == displayID?.rawValue })
    }

    func focusedWindow(of pid: pid_t, remaining: (@Sendable () -> Duration)? = nil) async throws(WindowServerError) -> CGWindowID? {
        let worker = try workers.worker(for: pid)
        let subject = "focused window of pid \(pid)"
        return try await worker.perform(priority: .high) { () throws(WindowServerError) -> CGWindowID? in
            let application = worker.application
            switch remaining?() {
            case let allowance? where allowance > .zero:
                let timeout = min(allowance, AXWorkerPolicy.default.messagingTimeout)
                switch AXUIElementSetMessagingTimeout(application, Float(timeout / .seconds(1))) {
                case .success: break
                case let answer:
                    let failure = WindowServerError(answer, subject: subject, process: pid)
                    return switch failure.reason {
                    case .unanswered: nil
                    default: throw failure
                    }
                }
            case .some: return nil
            case nil: break
            }
            let (answer, value) = application.rawAttribute(.focusedWindow)
            switch answer {
            case .success: return value.flatMap(AXUIElement.decode)?.drawingWindowID
            case .noValue: return nil
            default:
                let failure = WindowServerError(answer, subject: subject, process: pid)
                return switch failure.reason {
                case .unanswered where remaining != nil: nil
                default: throw failure
                }
            }
        }.value(for: pid)
    }

    private func revealWindow(_ windowID: CGWindowID, of pid: pid_t) async throws(WindowServerError) {
        let subject = "window \(windowID)"
        switch connection.window(id: windowID) {
        case let record? where record.ownerPID == pid:
            switch NSRunningApplication(processIdentifier: pid) {
            case let app? where app.isHidden && !app.unhide(): throw .init(subject: subject, reason: .refused)
            case .some, nil: break
            }
            let requested = record.tags.contains(.minimized) ? NSAccessibility.Attribute.minimized : nil
            switch requested {
            case let attribute?: try await accessor.perform(pid: pid) { [accessor] () throws(WindowServerError) in try accessor.writeFrameAttribute(attribute, .bool(false), windowID, pid) }
            case nil: break
            }
        case .some, nil: throw .init(subject: subject, reason: .absent)
        }
    }

    @MainActor private static func isFrontmost(_ pid: pid_t) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }

    private func confirmFocus(of windowID: CGWindowID, pid: pid_t, policy: DesktopPolicy, clock: some Clock<Duration>) async throws(WindowServerError) {
        try await confirmActivation(subject: "focus window \(windowID)", policy: policy, clock: clock) { remaining async throws(WindowServerError) in
            switch await Self.isFrontmost(pid) {
            case true:
                return switch try await self.focusedWindow(of: pid, remaining: remaining) {
                case windowID: await Self.isFrontmost(pid)
                default: false
                }
            case false: return false
            }
        }
    }

    private func confirmActivation(
        subject: String, policy: DesktopPolicy, clock: some Clock<Duration>, confirmed: @escaping @Sendable ((@Sendable () -> Duration)?) async throws(WindowServerError) -> Bool
    ) async throws(WindowServerError) {
        let settled: Bool
        switch policy.focusVerificationTimeout {
        case let timeout where timeout > .zero:
            let deadline = clock.now.advanced(by: timeout)
            let remaining: @Sendable () -> Duration = { clock.now.duration(to: deadline) }
            settled =
                try await Task.withDeadline(deadline, clock: clock) { () async throws(WindowServerError) in
                    switch try await confirmed(remaining) {
                    case true: return remaining() > .zero
                    case false:
                        let attempts = AsyncTimerSequence(interval: policy.focusVerificationInterval, clock: clock)
                        return try await WindowServerError.catching(subject: subject) { try await attempts.contains { _ in try await confirmed(remaining) && remaining() > .zero } }
                    }
                } ?? false
        default: settled = try await confirmed(nil)
        }
        switch (settled, Task.isCancelled) {
        case (_, true): throw .init(subject: subject, reason: .cancelled)
        case (false, false): throw .init(subject: subject, reason: .refused)
        case (true, false): break
        }
    }

    func identities(for records: [WindowRecord], retaining previous: [WindowSnapshot.ID: WindowSnapshot]) async -> [CGWindowID: WindowIdentity] {
        let currentOwners = Dictionary(records.map { ($0.id, $0.ownerPID) }, uniquingKeysWith: { first, _ in first })
        let previousByOwner = Dictionary(grouping: previous.values.filter { window in currentOwners[window.id.rawValue].map { $0 == window.pid } != false }, by: \.pid)
        return await withTaskGroup(of: [CGWindowID: WindowIdentity].self) { group in
            Dictionary(grouping: records, by: \.ownerPID).forEach { pid, records in
                let cohort = previousByOwner[pid] ?? []
                group.addTask { await identities(in: Set(records.map(\.id)), owner: pid, retaining: cohort) }
            }
            return await group.reduce(into: [:]) { settled, batch in settled.merge(batch) { first, _ in first } }
        }
    }

    private func identities(in observed: Set<CGWindowID>, owner pid: pid_t, retaining previous: [WindowSnapshot]) async -> [CGWindowID: WindowIdentity] {
        let owner = Result { () throws(Errno) in try ProcessInstance(of: pid) }
        let process = try? owner.get()
        let prior = Dictionary(
            uniqueKeysWithValues: previous.compactMap { window in
                switch (owner, window.process) {
                case (.failure(.noSuchProcess), _): nil
                case (.success(let live), let known?) where live != known: nil
                case (.failure, let known?) where known.hasExited: nil
                default: (window.id.rawValue, window)
                }
            })
        let desired = observed.union(prior.keys)
        let reads: [CGWindowID: (attributes: AXAttributeBatch, tabs: TabMembership?)] =
            switch try? workers.worker(for: pid) {
            case let worker?:
                (try? await worker.perform { () throws(WindowServerError) -> [CGWindowID: (attributes: AXAttributeBatch, tabs: TabMembership?)] in
                    let opened = (worker.application.rawAttribute(.windows).value as? [AnyObject]) ?? []
                    return Dictionary(
                        opened.lazy.compactMap(AXUIElement.decode).map(worker.timed).compactMap { window in
                            switch window.drawingWindowID {
                            case let id? where desired.contains(id): return (id, (window.attributeBatch([.role, .subrole, .document, .title]), tabMembership(of: window, id: id, through: worker)))
                            default: return nil
                            }
                        }, uniquingKeysWith: { first, _ in first })
                }.value(for: pid)) ?? [:]
            case nil: [:]
            }
        let tabs = Self.tabGroups(in: desired, read: reads.compactMapValues(\.tabs), retaining: prior.compactMapValues(\.tabGroupID))
        return Dictionary(
            uniqueKeysWithValues: desired.map { id in
                let fields = reads[id]?.attributes
                let values = fields?.values ?? [:]
                let document: URL? =
                    switch fields?.slots.first(where: { slot in slot.attribute == .document })?.observation {
                    case .value(let value): value.text.flatMap { text in text.hasPrefix("/") ? URL(filePath: text) : URL(string: text).flatMap { url in url.scheme == nil ? nil : url } }
                    case .refused(.noValue), .refused(.attributeUnsupported): nil
                    default: prior[id]?.documentURL
                    }
                return (id, WindowIdentity(process: process, title: values[.title]?.text, role: values[.role]?.text, subrole: values[.subrole]?.text, tabGroupID: tabs[id], documentURL: document))
            })
    }

    private func tabMembership(of window: AXUIElement, id: CGWindowID, through worker: ProcessAXWorker<ContinuousClock>) -> TabMembership? {
        switch window.rawAttribute(.children) {
        case (.success, let value as [AnyObject]):
            let children = value.compactMap { child in AXUIElement.decode(child).map(worker.timed).flatMap { element in element.role.map { role in (element, role) } } }
            switch children.first(where: { child in child.1 == .tabGroup })?.0 {
            case let group?:
                let elements = (group.rawAttribute(.tabs).value as? [AnyObject]) ?? []
                let windows = Set(
                    elements.compactMap { element -> CGWindowID? in
                        AXUIElement.decode(element).map(worker.timed).flatMap { tab in
                            let linked = (tab.rawAttribute(.linkedUIElements).value as? [AnyObject]) ?? []
                            let sibling = linked.lazy.compactMap(AXUIElement.decode).map(worker.timed).first { element in element.role == .window }
                            return sibling?.drawingWindowID ?? tab.drawingWindowID
                        }
                    })
                let members = windows.union([id])
                return switch windows.count {
                case elements.count where windows.contains(id): .complete(windows)
                case _ where members.count > 1: .linked(members)
                default: group.value(.identifier).value?.text.flatMap { identifier in identifier.isEmpty ? nil : .identified(identifier) }
                }
            case nil where children.count == value.count: return .separate
            case nil: return nil
            }
        case (.noValue, _), (.attributeUnsupported, _): return .separate
        default: return nil
        }
    }

    private static func tabGroups(in desired: Set<CGWindowID>, read observations: [CGWindowID: TabMembership], retaining prior: [CGWindowID: String]) -> [CGWindowID: String] {
        let separate = Set(
            observations.compactMap { id, fact -> CGWindowID? in
                switch fact {
                case .separate: id
                case .complete, .linked, .identified: nil
                }
            })
        let confirmed = Set(
            observations.values.compactMap { fact -> Set<CGWindowID>? in
                switch fact {
                case .complete(let members): members.intersection(desired).subtracting(separate)
                case .linked, .identified, .separate: nil
                }
            }
        ).filter { members in !members.isEmpty }
        let maximal = confirmed.filter { members in !confirmed.contains { other in members.isStrictSubset(of: other) } }
        let exact = maximal.filter { members in !maximal.contains { other in members != other && !members.isDisjoint(with: other) } }
        let partial = observations.values.compactMap { fact -> Set<CGWindowID>? in
            switch fact {
            case .linked(let members): members.intersection(desired).subtracting(separate)
            case .complete, .identified, .separate: nil
            }
        }
        let linked = partial.reduce(into: [Set<CGWindowID>]()) { groups, members in
            let (meeting, independent) = groups.partitioned { group in group.isDisjoint(with: members) }
            groups = independent + [meeting.reduce(into: members) { joined, group in joined.formUnion(group) }]
        }
        let anchors = exact.map { members in linked.first { related in !related.isDisjoint(with: members) && exact.count(where: { !related.isDisjoint(with: $0) }) == 1 }?.union(members) ?? members }
        let covered = anchors.reduce(into: separate) { known, members in known.formUnion(members) }
        let identifiers = observations.compactMap { id, fact -> (id: CGWindowID, group: String)? in
            switch fact {
            case .identified(let identifier): (id, identifier)
            case .complete, .linked, .separate: nil
            }
        }
        let identified = Dictionary(grouping: identifiers, by: \.group).values.map { entries in Set(entries.map(\.id)) }
        let remembered = Dictionary(grouping: prior, by: \.value).values.map { entries in Set(entries.map(\.key)) }
        let unresolved = (linked + identified + remembered).reduce(into: [Set<CGWindowID>]()) { groups, members in
            let uncovered = members.subtracting(covered)
            switch uncovered.isEmpty {
            case true: break
            case false:
                let (meeting, independent) = groups.partitioned { group in group.isDisjoint(with: uncovered) }
                groups = independent + [meeting.reduce(into: uncovered) { joined, group in joined.formUnion(group) }]
            }
        }
        let groups = (anchors + unresolved).map { members in members.sorted() }.sorted { lhs, rhs in lhs.count == rhs.count ? lhs.lexicographicallyPrecedes(rhs) : lhs.count > rhs.count }
        return groups.reduce(into: (used: Set<String>(), identifiers: [CGWindowID: String]())) { settled, members in
            let old = members.reduce(into: [String: Int]()) { counts, window in
                switch prior[window] {
                case let key? where !settled.used.contains(key): counts[key, default: 0] += 1
                default: break
                }
            }
            let key = old.max { lhs, rhs in lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value }?.key ?? UUID().uuidString
            settled.used.insert(key)
            members.forEach { window in settled.identifiers[window] = key }
        }.identifiers
    }

    private func accent(_ source: WindowAccent, on display: DisplayFrame?) async -> PerceptualColor? {
        switch source {
        case .system: return nil
        case .fixed(let accent): return accent
        case .wallpaper:
            switch Permission.screenCapture.status() {
            case .notDetermined: _ = await Permission.request([.screenCapture])
            case .denied, .restricted: return nil
            case .granted: break
            }
            return (try? await wallpaper.palette(for: .wallpaper, on: display)).map { palette in
                let swatch: ImagePalette.Swatch = palette.accents.primary
                let rgb = swatch.linearRGB
                return PerceptualColor(gamut: .sRGB, linear: SIMD3(Double(rgb.x), Double(rgb.y), Double(rgb.z)))
            }
        }
    }

    func write(_ requests: [FrameWriteRequest], motion: WindowMotion) async -> (writes: [CGWindowID: FrameWriteOutcome], failures: [WindowServerError]) {
        @Sendable func apply(_ requests: [FrameWriteRequest]) async -> (writes: [CGWindowID: FrameWriteOutcome], failures: [WindowServerError]) {
            frames.enqueue(requests.span)
            let report = await frames.flush()
            return (report.outcomes, report.restorationFailures.sorted { lhs, rhs in lhs.key < rhs.key }.map(\.value))
        }
        let timing: FrameMotionPolicy =
            switch motion {
            case .instant: .instant
            case .frame(let duration, let interval), .proxy(let duration, let interval, _, _): await FrameMotionPolicy.system(.eased(over: duration, every: interval))
            }
        switch (motion, timing) {
        case (_, .instant), (.instant, _): return await apply(requests)
        case (.frame, .eased):
            let transitions = requests.compactMap { request -> (FrameWriteRequest, FrameMotion)? in
                let source = request.lane == .ordinary ? connection.window(id: request.windowID, reading: [])?.bounds : nil
                return source.flatMap { frame in frame == request.targetFrame ? nil : (request, FrameMotion(from: frame, to: request.targetFrame, policy: timing)) }
            }
            let animatedIDs = Set(transitions.map { request, _ in request.windowID })
            let immediate = await apply(requests.filter { request in !animatedIDs.contains(request.windowID) })
            let schedule: FrameMotionPolicy = transitions.isEmpty ? .instant : timing
            let failures = await schedule.timings(clock: clock).prefix(while: { !$0.isFinal }).reduce(into: immediate.failures) { failures, timing in
                let tick = await apply(
                    transitions.map { request, path in
                        FrameWriteRequest(windowID: request.windowID, pid: request.pid, targetFrame: path.interpolated(at: timing.easedProgress), lane: request.lane, mode: request.mode)
                    })
                failures.append(contentsOf: tick.failures)
            }
            let settled = await apply(transitions.map { request, _ in request })
            return (immediate.writes.merging(settled.writes) { _, final in final }, failures + settled.failures)
        case (.proxy(_, _, let mode, let rendering), .eased):
            let items = requests.compactMap { request -> ProxyAnimationItem? in
                let source = request.lane == .ordinary ? connection.window(id: request.windowID) : nil
                return source.map { window in
                    let proxy = WindowProxyInstanceInput(
                        bounds: window.bounds.applying(.quartzToAppKit), targetBounds: request.targetFrame.applying(.quartzToAppKit), progress: 0, cornerRadii: window.resolvedCornerRadii,
                        opacity: window.alpha)
                    return ProxyAnimationItem(id: window.id, proxy: proxy, mode: mode, ownerPID: window.ownerPID)
                }
            }
            return await hud.animateProxy(items, policy: timing, rendering: rendering, on: connection) { await apply(requests) }
        }
    }

    private func perform(_ action: SystemWindowAction, on windowID: WindowSnapshot.ID, pid: pid_t) async throws(WindowServerError) {
        try await accessor.perform(pid: pid, priority: .medium) { [accessor] () throws(WindowServerError) in try accessor.performSystemMenuAction(action, windowID.rawValue, pid) }
    }

    func launch(_ target: WorkspaceLaunchTarget, bundleID: String) async throws(ControlError) -> ProcessInstance {
        try await ControlError.catching { try await target.launch(fallbackBundleID: bundleID) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceLaunchTarget {
    fileprivate func launch(fallbackBundleID: String) async throws(ApplicationError) -> ProcessInstance {
        let workspace = NSWorkspace.shared
        let fallback = workspace.urlForApplication(withBundleIdentifier: fallbackBundleID)
        let (named, documents, arguments): (URL?, [URL], [String]) =
            switch self {
            case .appBundle(let bundleID): (workspace.urlForApplication(withBundleIdentifier: bundleID) ?? fallback, [], [])
            case .file(let url): (fallback, [url], [])
            case .url(let url): (fallback, [url], [])
            case .executable(let url, let arguments): (url, [], arguments)
            }
        let application = named ?? documents.first.flatMap(workspace.urlForApplication(toOpen:))
        let kind = try ApplicationError.catching(subject: application?.path(percentEncoded: false)) {
            try application?.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]).contentType
        }
        switch (application, kind) {
        case (let bundle?, .applicationBundle):
            return try await Installation(at: bundle).open(documents: documents, stateRestoration: .restore) { configuration in
                configuration.arguments = arguments
                configuration.activates = false
                configuration.promptsUserIfNeeded = false
                configuration.addsToRecentItems = false
            }.process
        case (let executable?, _):
            switch FilePath(executable) {
            case let path?:
                let command = Subprocess.Configuration(executable: .path(path), arguments: Arguments(arguments))
                return try await ApplicationError.catching(subject: path.description) { try ProcessInstance(of: await command.launch().value) }
            case nil: throw .init(subject: executable.absoluteString, reason: .noExecutable)
            }
        case (nil, _):
            switch documents.first {
            case let document?:
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                let application = try await ApplicationError.catching(subject: document.absoluteString) { try await workspace.open(document, configuration: configuration) }
                return try RunningApplication(application).process
            case nil: throw .init(subject: fallbackBundleID, reason: .absent)
            }
        }
    }
}
