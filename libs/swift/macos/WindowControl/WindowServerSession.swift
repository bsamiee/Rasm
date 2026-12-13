internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePaths
internal import CasePathsCore
internal import Color
internal import Concurrency
internal import Desktop
internal import Encoding
internal import Foundation
internal import Privacy
internal import Processes
internal import Rendering
internal import System
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowServer
internal import os

// --- [MODELS] --------------------------------------------------------------------------

struct WindowIdentity: Sendable {
    let process: ProcessInstance?
    let title: String?
    let role: String?
    let subrole: String?
    let tabGroupID: String?
    let documentURL: URL?
}

@CasePathable @dynamicMemberLookup private enum TabMembership: Sendable {
    case separate
    case complete(Set<CGWindowID>)
    case linked(Set<CGWindowID>)
    case identified(String)
}

private struct WindowRead: Sendable {
    let attributes: AXAttributeBatch
    let tabs: TabMembership?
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
    private let logger = Logger(subsystem: "WindowControl", category: "Session")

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

    func perform(_ effect: DesktopEffect, settings: WindowSettings, on display: DisplayFrame?) async throws(WindowControlError) {
        try await WindowControlError.catching { [clock] in
            switch effect {
            case .focusWindow(let windowID, let pid, let sameAppHandoff):
                try await revealWindow(windowID.rawValue, of: pid)
                try await frames.focus(windowID: windowID.rawValue, pid: pid, handoff: sameAppHandoff ? settings.policy.focusHandoffDelay : nil, clock: clock)
                try await confirmFocus(of: windowID.rawValue, pid: pid, policy: settings.policy, clock: clock)
            case .activateApplication(let pid):
                try request(pid) { app in app.isActive || app.activate() }
                try await confirmActivation(policy: settings.policy, clock: clock) { _ in await Self.isFrontmost(pid) }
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
        let outcome: Result<Void, WindowServerError> =
            NSRunningApplication(processIdentifier: pid).flatMap { app in app.isTerminated ? nil : app }.map { app in action(app) ? .success(()) : .failure(.init(.refused)) }
            ?? .failure(.init(.noSuchProcess))
        try outcome.get()
    }

    func refreshNavigation(_ key: LogicalWorkspaceKey, in desktop: DesktopState) async {
        let projection = WorkspaceNavigation(key, in: desktop)
        let tint = projection == nil ? nil : await accent(desktop.settings.overlays.accent, on: projection?.display)
        await hud.refreshNavigation(projection, on: key.surface.displayUUID, accent: tint)
    }

    func presentSwitcherActivationFailure(_ failure: WindowControlError, session: UInt64, on displayID: DisplayFrame.ID?, settings: WindowSettings) async {
        let clearance = settings.overlays.avoidsOccupiedMenuBar ? await menuBar.refresh() : []
        await hud.presentSwitcherActivationFailure(failure, session: session, on: displayID, for: settings.policy.flashDuration, clearance: clearance.first { $0.displayID == displayID?.rawValue })
    }

    func focusedWindow(of pid: pid_t, remaining: (@Sendable () -> Duration)? = nil) async throws(WindowServerError) -> CGWindowID? {
        let worker = try workers.worker(for: pid)
        return try await worker.perform(priority: .high) { () throws(WindowServerError) -> CGWindowID? in
            let application = worker.application
            let allowance = remaining?()
            func proceeds(_ answer: AXError) throws(WindowServerError) -> Bool {
                switch answer {
                case .success: return true
                case .noValue: return false
                default:
                    let failure = WindowServerError(answer, process: pid)
                    return switch (failure.reason, allowance) {
                    case (.unanswered, _?): false
                    default: throw failure
                    }
                }
            }
            func focused() throws(WindowServerError) -> CGWindowID? {
                let (answer, value) = application.rawAttribute(.focusedWindow)
                return try proceeds(answer) ? value.flatMap(AXUIElement.decode)?.drawingWindowID : nil
            }
            return switch allowance {
            case let allowance? where allowance <= .zero: nil
            case let allowance?: try proceeds(worker.bounded(application, within: allowance)) ? focused() : nil
            case nil: try focused()
            }
        }.get()
    }

    private func revealWindow(_ windowID: CGWindowID, of pid: pid_t) async throws(WindowServerError) {
        switch connection.window(id: windowID) {
        case let record? where record.ownerPID == pid:
            try request(pid) { app in !app.isHidden || app.unhide() }
            switch record.tags.contains(.minimized) ? record.id : nil {
            case let minimized?: try await accessor.perform(pid: pid) { [accessor] () throws(WindowServerError) in try accessor.writeFrameAttribute(.minimized, .bool(false), minimized, pid) }
            case nil: ()
            }
        case .some, nil: throw .init(.absent)
        }
    }

    @MainActor private static func isFrontmost(_ pid: pid_t) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }

    private func confirmFocus(of windowID: CGWindowID, pid: pid_t, policy: DesktopPolicy, clock: some Clock<Duration>) async throws(WindowServerError) {
        try await confirmActivation(policy: policy, clock: clock) { remaining async throws(WindowServerError) -> Bool in
            await Self.isFrontmost(pid) ? (try await focusedWindow(of: pid, remaining: remaining) == windowID ? await Self.isFrontmost(pid) : false) : false
        }
    }

    private func confirmActivation(
        policy: DesktopPolicy, clock: some Clock<Duration>, confirmed: @escaping @Sendable ((@Sendable () -> Duration)?) async throws(WindowServerError) -> Bool
    ) async throws(WindowServerError) {
        let settled: Bool
        switch policy.focusVerificationTimeout {
        case let timeout where timeout > .zero:
            let deadline = clock.now.advanced(by: timeout)
            let remaining: @Sendable () -> Duration = { clock.now.duration(to: deadline) }
            settled =
                try await Task.withDeadline(deadline, clock: clock) { () async throws(WindowServerError) -> Bool in
                    try await confirmed(remaining)
                        ? remaining() > .zero
                        : try await AsyncTimerSequence(interval: policy.focusVerificationInterval, clock: clock).map { _ in
                            await Result { () async throws(WindowServerError) -> Bool in try await confirmed(remaining) && remaining() > .zero }
                        }.first { (outcome: Result<Bool, WindowServerError>) in outcome[case: \.success] != false }?.get() ?? false
                } ?? false
        default: settled = try await confirmed(nil)
        }
        switch (settled, Task.isCancelled) {
        case (_, true): throw .init(.cancelled)
        case (false, false): throw .init(.refused)
        case (true, false): ()
        }
    }

    func identities(for records: [WindowRecord], retaining previous: [WindowSnapshot.ID: WindowSnapshot]) async -> [CGWindowID: WindowIdentity] {
        let owners: [CGWindowID: pid_t] = records.keyed(by: \.id).mapValues(\.ownerPID)
        let cohorts: [pid_t: [WindowSnapshot]] = Dictionary(grouping: previous.values.filter { window in owners[window.id.rawValue].map { owner in owner == window.pid } ?? true }, by: \.pid)
        let batches: [[CGWindowID: WindowIdentity]] = await Dictionary(grouping: records, by: \.ownerPID).concurrentMap { pid, owned in
            await identities(in: Set(owned.map(\.id)), owner: pid, retaining: cohorts[pid] ?? [])
        }
        return batches.reduce(into: [:]) { settled, batch in settled.merge(batch) { first, _ in first } }
    }

    private func identities(in observed: Set<CGWindowID>, owner pid: pid_t, retaining previous: [WindowSnapshot]) async -> [CGWindowID: WindowIdentity] {
        let owner = Result { () throws(Errno) in try ProcessInstance(of: pid) }
        let prior: [CGWindowID: WindowSnapshot] = previous.filter { window in
            switch (owner, window.process) {
            case (.failure(.noSuchProcess), _): false
            case (.success(let live), let known?): live == known
            case (.failure, let known?): !known.hasExited
            case (_, nil): true
            }
        }.keyed(by: \.id.rawValue)
        let desired: Set<CGWindowID> = observed.union(prior.keys)
        let reads: [CGWindowID: WindowRead]
        switch Result(catching: { () throws(WindowServerError) in try workers.worker(for: pid) }) {
        case .success(let worker):
            switch await Result(catching: { () async throws(WindowServerError) -> [CGWindowID: WindowRead] in
                try await worker.perform { () throws(WindowServerError) -> [CGWindowID: WindowRead] in
                    let opened: [AXUIElement] = (worker.application.elements(.windows).elements ?? []).map(worker.timed)
                    let rows: [(CGWindowID, WindowRead)] = opened.compactMap { (window: AXUIElement) -> (CGWindowID, WindowRead)? in
                        switch window.drawingWindowID {
                        case let id? where desired.contains(id):
                            (id, WindowRead(attributes: window.attributeBatch([.role, .subrole, .document, .title]), tabs: tabMembership(of: window, id: id, through: worker)))
                        case .some, nil: nil
                        }
                    }
                    return Dictionary(rows) { first, _ in first }
                }.get()
            }) {
            case .success(let batch): reads = batch
            case .failure(let error):
                logger.debug("Window identity read failed for pid \(pid): \(String(describing: error), privacy: .public)")
                reads = [:]
            }
        case .failure(let error):
            logger.debug("AX worker unavailable for pid \(pid): \(String(describing: error), privacy: .public)")
            reads = [:]
        }
        let tabs: [CGWindowID: String] = Self.tabGroups(in: desired, read: reads.compactMapValues(\.tabs), retaining: prior.compactMapValues(\.tabGroupID))
        let process: ProcessInstance? =
            switch owner {
            case .success(let instance): instance
            case .failure: nil
            }
        let identities: [(CGWindowID, WindowIdentity)] = desired.map { (id: CGWindowID) -> (CGWindowID, WindowIdentity) in
            let attributes: AXAttributeBatch? = reads[id]?.attributes
            let values: [NSAccessibility.Attribute: AttributeValue] = attributes?.values ?? [:]
            let document: URL? =
                switch attributes?.slots.first(where: { slot in slot.attribute == .document })?.observation {
                case .value(.url(value: let url)): url
                case .value(let value):
                    value.text.flatMap { (text: String) -> URL? in
                        switch (text.hasPrefix("/"), URL(string: text)) {
                        case (true, _): URL(filePath: text)
                        case (false, let url?) where url.scheme != nil: url
                        case (false, _): nil
                        }
                    }
                case .refused(.noValue), .refused(.attributeUnsupported): nil
                default: prior[id]?.documentURL
                }
            return (id, WindowIdentity(process: process, title: values[.title]?.text, role: values[.role]?.text, subrole: values[.subrole]?.text, tabGroupID: tabs[id], documentURL: document))
        }
        return Dictionary(uniqueKeysWithValues: identities)
    }

    private func tabMembership(of window: AXUIElement, id: CGWindowID, through worker: ProcessAXWorker<ContinuousClock>) -> TabMembership? {
        let (answer, listed) = window.elements(.children)
        let roled: [(element: AXUIElement, role: NSAccessibility.Role)] = (listed ?? []).map(worker.timed).compactMap { child in child.role.map { role in (child, role) } }
        switch (answer, listed.map(\.count), roled.first { entry in entry.role == .tabGroup }?.element) {
        case (.noValue, _, _), (.attributeUnsupported, _, _): return .separate
        case (.success, _?, let group?):
            let tabs: [AXUIElement] = (group.elements(.tabs).elements ?? []).map(worker.timed)
            let windows: Set<CGWindowID> = Set(
                tabs.compactMap { (tab: AXUIElement) -> CGWindowID? in
                    let linked: [AXUIElement] = tab.elements(.linkedUIElements).elements ?? []
                    let window = linked.lazy.map { element in worker.timed(element) }.first { child in child.role == .window }
                    return window?.drawingWindowID ?? tab.drawingWindowID
                })
            let members: Set<CGWindowID> = windows.union([id])
            return switch (windows.count == tabs.count && windows.contains(id), members.count > 1) {
            case (true, _): .complete(windows)
            case (false, true): .linked(members)
            case (false, false): group.value(.identifier).value?.text.flatMap { identifier in identifier.isEmpty ? nil : TabMembership.identified(identifier) }
            }
        case (.success, .some(roled.count), nil): return .separate
        case (_, _, _): return nil
        }
    }

    private static func tabGroups(in desired: Set<CGWindowID>, read observations: [CGWindowID: TabMembership], retaining prior: [CGWindowID: String]) -> [CGWindowID: String] {
        let separate: Set<CGWindowID> = Set(observations.filter { _, fact in fact.is(\.separate) }.keys)
        let scoped: (Set<CGWindowID>) -> Set<CGWindowID> = { members in members.intersection(desired).subtracting(separate) }
        let confirmed: Set<Set<CGWindowID>> = Set(observations.values.compactMap(\.complete).map(scoped).filter { members in !members.isEmpty })
        let maximal: Set<Set<CGWindowID>> = confirmed.filter { members in !confirmed.contains { other in members.isStrictSubset(of: other) } }
        let exact: Set<Set<CGWindowID>> = maximal.filter { members in !maximal.contains { other in members != other && !members.isDisjoint(with: other) } }
        let linked: [Set<CGWindowID>] = observations.values.compactMap(\.linked).map(scoped).filter { members in !members.isEmpty }.connectedComponents()
        let anchors: [Set<CGWindowID>] = exact.map { (members: Set<CGWindowID>) -> Set<CGWindowID> in
            linked.filter { related in !related.isDisjoint(with: members) && exact.count { other in !related.isDisjoint(with: other) } == 1 }.reduce(members) { joined, related in joined.union(related)
            }
        }
        let covered: Set<CGWindowID> = anchors.reduce(separate) { known, members in known.union(members) }
        let identified: [Set<CGWindowID>] = Dictionary(grouping: observations.compactMapValues(\.identified), by: \.value).values.map { entries in Set(entries.map(\.key)) }
        let remembered: [Set<CGWindowID>] = Dictionary(grouping: prior, by: \.value).values.map { entries in Set(entries.map(\.key)) }
        let unresolved: [Set<CGWindowID>] = (linked + identified + remembered).map { members in members.subtracting(covered) }.filter { members in !members.isEmpty }.connectedComponents()
        let ordered: [[CGWindowID]] = (anchors + unresolved).map { members in members.sorted() }.sorted { (lhs: [CGWindowID], rhs: [CGWindowID]) -> Bool in
            lhs.count == rhs.count ? lhs.lexicographicallyPrecedes(rhs) : lhs.count > rhs.count
        }
        return ordered.reduce(into: (used: Set<String>(), keys: [CGWindowID: String]())) { settled, members in
            let claimable: [String] = members.compactMap { window in prior[window] }.filter { key in !settled.used.contains(key) }
            let counts: [String: Int] = Dictionary(grouping: claimable, by: \.self).mapValues(\.count)
            let fresh: String = members.map { window in "\(window)" }.joined(separator: "-")
            let key: String =
                counts.min { lhs, rhs in (rhs.value, lhs.key) < (lhs.value, rhs.key) }?.key ?? sequence(first: fresh) { key in key + "'" }.first { key in !settled.used.contains(key) } ?? fresh
            settled.used.insert(key)
            settled.keys.merge(members.map { window in (window, key) }) { _, assigned in assigned }
        }.keys
    }

    private func accent(_ source: WindowAccent, on display: DisplayFrame?) async -> PerceptualColor? {
        switch source {
        case .system: return nil
        case .fixed(let accent): return accent
        case .wallpaper:
            switch Permission.screenCapture.status() {
            case .notDetermined: _ = await Permission.request([.screenCapture])
            case .denied, .restricted: return nil
            case .granted: ()
            }
            switch await Result(catching: { () async throws(WindowServerError) in try await wallpaper.palette(for: .wallpaper, on: display) }) {
            case .success(let palette):
                let swatch: ImagePalette.Swatch = palette.accents.primary
                return PerceptualColor(gamut: .sRGB, linear: SIMD3<Double>(swatch.linearRGB))
            case .failure(let error):
                logger.debug("Wallpaper palette unavailable: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    func write(
        _ requests: [FrameWriteRequest], motion: WindowMotion, proxyStyle: WindowProxyStyle = WindowProxyStyle()
    ) async -> (writes: [CGWindowID: FrameWriteOutcome], failures: [WindowServerError]) {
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
            let transitions: [(request: FrameWriteRequest, path: FrameMotion)] = requests.compactMap { (request: FrameWriteRequest) -> (request: FrameWriteRequest, path: FrameMotion)? in
                switch request.lane == .ordinary ? connection.window(id: request.windowID, reading: [])?.bounds : nil {
                case let frame? where frame != request.targetFrame: (request, FrameMotion(from: frame, to: request.targetFrame, policy: timing))
                case .some, nil: nil
                }
            }
            let animated: Set<CGWindowID> = Set(transitions.map(\.request.windowID))
            let immediate = await apply(requests.filter { request in !animated.contains(request.windowID) })
            let cadence = transitions.isEmpty ? FrameMotionPolicy.instant : timing
            let ticks = cadence.timings(clock: self.clock)
            let failures: [WindowServerError] = await ticks.prefix(while: { (tick: FrameTiming) in !tick.isFinal }).reduce(into: immediate.failures) {
                (failures: inout [WindowServerError], tick: FrameTiming) in
                failures += await apply(
                    transitions.map { transition in
                        FrameWriteRequest(
                            windowID: transition.request.windowID, pid: transition.request.pid, targetFrame: transition.path.interpolated(at: tick.easedProgress), lane: transition.request.lane,
                            mode: transition.request.mode)
                    }
                ).failures
            }
            let settled = await apply(transitions.map(\.request))
            return (immediate.writes.merging(settled.writes) { _, final in final }, failures + settled.failures)
        case (.proxy(_, _, let mode, let rendering), .eased):
            let items = requests.compactMap { request -> ProxyAnimationItem? in
                let source = request.lane == .ordinary ? connection.window(id: request.windowID) : nil
                return source.map { window in
                    let proxy = WindowProxyInstanceInput(
                        bounds: window.bounds.applying(.quartzToAppKit), targetBounds: request.targetFrame.applying(.quartzToAppKit), progress: 0, cornerRadii: window.resolvedCornerRadii,
                        opacity: window.alpha, pixelBlockSize: proxyStyle.pixelBlockSize, edgePeekExtent: proxyStyle.edgePeekExtent, feather: proxyStyle.feather, shadowPad: proxyStyle.shadowPad)
                    return ProxyAnimationItem(id: window.id, proxy: proxy, mode: mode, ownerPID: window.ownerPID)
                }
            }
            return await hud.animateProxy(items, policy: timing, rendering: rendering, on: connection) { await apply(requests) }
        }
    }

    private func perform(_ action: SystemWindowAction, on windowID: WindowSnapshot.ID, pid: pid_t) async throws(WindowServerError) {
        try await accessor.perform(pid: pid, priority: .medium) { [accessor] () throws(WindowServerError) in try accessor.performSystemMenuAction(action, windowID.rawValue, pid) }
    }

    func launch(_ target: WorkspaceLaunchTarget, bundleID: String) async throws(WindowControlError) -> ProcessInstance {
        try await WindowControlError.catching { try await target.launch(fallbackBundleID: bundleID) }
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
        let kind = try ApplicationError.catching { try application?.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]).contentType }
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
            case let path?: return try ApplicationError.catching { try ProcessInstance.spawn(executable: path, arguments: arguments) }
            case nil: throw .init(.noExecutable)
            }
        case (nil, _):
            switch documents.first {
            case let document?:
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                let application = try await ApplicationError.catching { try await workspace.open(document, configuration: configuration) }
                return try RunningApplication(application).process
            case nil: throw .init(.absent)
            }
        }
    }
}

extension Sequence {
    fileprivate func connectedComponents<Member: Hashable>() -> [Set<Member>] where Element == Set<Member> {
        reduce(into: []) { groups, members in
            let (apart, meeting) = groups.partitioned { group in !group.isDisjoint(with: members) }
            groups = apart + [meeting.reduce(members) { joined, group in joined.union(group) }]
        }
    }
}
