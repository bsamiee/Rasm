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
    let role: String?
    let subrole: String?
    let tabGroupID: String?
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

    init(stateDirectory: FilePath?, hud: HUDPresenter, clock: any Clock<Duration>) throws(DomainError<WindowServerReason>) {
        connection = try ServerConnection()
        workers = ProcessAXWorkerPool(connectionID: connection.sharedConnectionID)
        accessor = .live(in: workers)
        parkRegistry = UnmanagedSpaceRegistry(client: .live(connection, accessor: accessor), stateDirectory: stateDirectory)
        frames = FrameWriter(accessor: accessor)
        wallpaper = WallpaperPaletteService(captureService: CaptureService(connection: connection))
        menuBar = MenuBarClearanceMonitor(connection: connection)
        self.hud = hud
        self.clock = clock
        _ = try parkRegistry.recoverPendingJournal()
    }

    // --- [EFFECTS]

    func perform(_ effect: DesktopEffect, settings: WindowSettings, on display: DisplayFrame?) async throws(DomainError<ControlReason>) {
        try await DomainError<ControlReason>.catching {
            switch effect {
            case .focusWindow(let windowID, let pid, let sameAppHandoff): try await frames.focus(windowID: windowID.rawValue, pid: pid, handoff: sameAppHandoff ? settings.policy.focusHandoffDelay : nil, clock: clock)
            case .activateApplication(let pid): _ = NSRunningApplication(processIdentifier: pid)?.activate()
            case .hideApplication(let pid): _ = NSRunningApplication(processIdentifier: pid)?.hide()
            case .quitApplication(let pid): _ = NSRunningApplication(processIdentifier: pid)?.terminate()
            case .warpCursor(let point): try CursorController(connection: connection).warp(to: point)
            case .setWindowAlpha(let windowID, let alpha): try connection.performTransaction([.alpha(windowID.rawValue, alpha)])
            case .performSystemCommand(_, let pid, .hide): _ = NSRunningApplication(processIdentifier: pid)?.hide()
            case .performSystemCommand(_, let pid, .quit): _ = NSRunningApplication(processIdentifier: pid)?.terminate()
            case .performSystemCommand(let windowID, let pid, .fullscreen): try await perform(.enterFullScreen, on: windowID, pid: pid)
            case .performSystemCommand(let windowID, let pid, .minimize): try await perform(.minimize, on: windowID, pid: pid)
            case .performSystemCommand(let windowID, let pid, .minimizeOthers): try await perform(.minimizeAll, on: windowID, pid: pid)
            case .performSystemCommand(let windowID, let pid, .close): try await perform(.close, on: windowID, pid: pid)
            case .parkWindow(let windowID, let displayBounds): _ = try parkRegistry.park(windowID: windowID.rawValue, displayBounds: displayBounds)
            case .unparkWindow(let windowID, let spaceID): _ = try parkRegistry.unpark(windowID: windowID.rawValue, targetSpaceID: spaceID?.rawValue)
            case .switchNativeSpace(let target): try await connection.switchSpace(to: target, settlingWithin: settings.policy.spaceSwitchTimeout, on: display?.uuid, clock: self.clock)
            case .presentRadialMenu, .presentZonePreview, .presentFocusBorder:
                try await hud.perform(effect, policy: settings.policy, connection: connection, accent: accent(settings.overlays.accent, on: display))
            case .flashToast(_, _, let displayID):
                let clearance = settings.overlays.avoidsOccupiedMenuBar ? await menuBar.refresh() : []
                try await hud.perform(effect, policy: settings.policy, connection: connection, clearance: clearance.first { area in area.displayID == (displayID ?? display?.id)?.rawValue })
            case .hideRadialMenu, .hideZonePreview, .hideFocusBorder, .hideWorkspaceNavigation, .presentSwitcher, .hideSwitcher, .presentZoneEditor, .hideZoneEditor, .presentWorkspaceCapture,
                .hideWorkspaceCapture:
                try await hud.perform(effect, policy: settings.policy, connection: connection)
            case .launchTarget(let target, let bundleID): try await target.launch(fallbackBundleID: bundleID)
            case .syncWindowNotifications(let windowIDs): connection.setObservedWindows(windowIDs.lazy.map(\.rawValue))
            case .writeFrames, .animateStrip, .refreshWorkspaceNavigation, .persistWorkspaceLayout, .deleteWorkspaceLayout, .scheduleStashReveal, .cancelStashReveal, .reconcileHotKeys: ()
            }
        }
    }

    func refreshNavigation(_ key: LogicalWorkspaceKey, in desktop: DesktopState) async {
        let projection = WorkspaceNavigation(key, in: desktop)
        let tint = projection == nil ? nil : await accent(desktop.settings.overlays.accent, on: projection?.display)
        await hud.refreshNavigation(projection, on: key.surface.displayUUID, accent: tint)
    }

    func focusedWindow(of pid: pid_t) async throws(DomainError<WindowServerReason>) -> CGWindowID? {
        let worker = try workers.worker(for: pid)
        return try await worker.perform(priority: .high) { () throws(DomainError<WindowServerReason>) -> CGWindowID? in
            let (answer, value) = worker.application.rawAttribute(.focusedWindow)
            switch answer {
            case .success: return value.flatMap(AXUIElement.decode)?.drawingWindowID
            case .noValue: return nil
            default: throw .init(subject: "pid \(pid)", reason: .accessibility(AccessibilityStatus(answer)))
            }
        }.value(for: pid)
    }

    func identities(for records: [WindowRecord]) async -> [CGWindowID: WindowIdentity] {
        let apps = Dictionary(grouping: records, by: \.ownerPID)
        return await withTaskGroup(of: [CGWindowID: WindowIdentity].self) { group in
            apps.forEach { pid, records in
                group.addTask {
                    let desired = Set(records.map(\.id))
                    switch try? workers.worker(for: pid) {
                    case nil: return [:]
                    case let worker?:
                        let batch = await worker.perform { () throws(DomainError<WindowServerReason>) -> [CGWindowID: WindowIdentity] in
                            let opened = (worker.application.rawAttribute(.windows).value as? [AnyObject]) ?? []
                            return Dictionary(opened.lazy.compactMap(AXUIElement.decode).compactMap { window -> (CGWindowID, WindowIdentity)? in
                                window.drawingWindowID.flatMap { id in desired.contains(id) ? (id, identity(of: worker.timed(window), id: id)) : nil }
                            }, uniquingKeysWith: { first, _ in first })
                        }
                        return (try? batch.value(for: pid)) ?? [:]
                    }
                }
            }
            return await Dictionary(group.flatMap { batch in batch.map { id, identity in (id, identity) }.async }, uniquingKeysWith: { first, _ in first })
        }
    }

    private func identity(of window: AXUIElement, id: CGWindowID) -> WindowIdentity {
        let fields = window.attributes([.role, .subrole]).values
        let children = ((window.rawAttribute(.children).value as? [AnyObject]) ?? []).compactMap(AXUIElement.decode)
        let tabs = children.first { child in child.role == .tabGroup }.flatMap { group -> String? in
            let elements = ((group.rawAttribute(.tabs).value as? [AnyObject]) ?? []).compactMap(AXUIElement.decode)
            let windows = Set(
                elements.compactMap { tab -> CGWindowID? in
                    let linked = ((tab.rawAttribute(.linkedUIElements).value as? [AnyObject]) ?? []).compactMap(AXUIElement.decode)
                    return linked.first(where: { element in element.role == .window })?.drawingWindowID ?? tab.drawingWindowID
                }
            ).union([id])
            return windows.count > 1 ? windows.sorted().map { id in "\(id)" }.joined(separator: ":") : group.value(.identifier).value?.text
        }
        return WindowIdentity(role: fields[.role]?.text, subrole: fields[.subrole]?.text, tabGroupID: tabs)
    }

    private func accent(_ source: WindowAccent, on display: DisplayFrame?) async -> PerceptualColor? {
        switch source {
        case .system: nil
        case .fixed(let accent): accent
        case .wallpaper:
            (try? await wallpaper.palette(for: .wallpaper, on: display)).map { palette in
                let swatch: ImagePalette.Swatch = palette.accents.primary
                let rgb = swatch.linearRGB
                return PerceptualColor(gamut: .sRGB, linear: SIMD3(Double(rgb.x), Double(rgb.y), Double(rgb.z)))
            }
        }
    }

    func write(_ requests: [FrameWriteRequest], motion: WindowMotion) async -> (writes: [CGWindowID: FrameWriteOutcome], failures: [DomainError<WindowServerReason>]) {
        let timing: FrameMotionPolicy =
            switch motion {
            case .instant: .instant
            case .frame(let duration, let interval), .proxy(let duration, let interval, _, _): await FrameMotionPolicy.system(.eased(over: duration, every: interval))
            }
        switch (motion, timing) {
        case (_, .instant), (.instant, _): return (await write(requests), [])
        case (.frame, .eased):
            let transitions = requests.compactMap { request -> (FrameWriteRequest, FrameMotion)? in
                let source = request.lane == .ordinary ? connection.window(id: request.windowID, reading: [])?.bounds : nil
                return source.flatMap { frame in frame == request.targetFrame ? nil : (request, FrameMotion(from: frame, to: request.targetFrame, policy: timing)) }
            }
            let animatedIDs = Set(transitions.map { request, _ in request.windowID })
            let immediate = await write(requests.filter { request in !animatedIDs.contains(request.windowID) })
            let schedule: FrameMotionPolicy = transitions.isEmpty ? .instant : timing
            await schedule.timings(clock: self.clock).prefix(while: { !$0.isFinal }).forEach { timing in
                _ = await write(transitions.map { request, path in
                    FrameWriteRequest(windowID: request.windowID, pid: request.pid, targetFrame: path.interpolated(at: timing.easedProgress), lane: request.lane, mode: request.mode)
                })
            }
            let settled = await write(transitions.map { request, _ in request })
            return (immediate.merging(settled) { _, final in final }, [])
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
            return await hud.animateProxy(items, policy: timing, rendering: rendering, on: connection) { await write(requests) }
        }
    }

    private func perform(_ action: SystemWindowAction, on windowID: WindowSnapshot.ID, pid: pid_t) async throws(DomainError<WindowServerReason>) {
        try await accessor.perform(pid: pid, priority: .medium) { [accessor] () throws(DomainError<WindowServerReason>) in try accessor.performSystemMenuAction(action, windowID.rawValue, pid) }
    }

    private func write(_ requests: [FrameWriteRequest]) async -> [CGWindowID: FrameWriteOutcome] {
        frames.enqueue(requests.span)
        return await frames.flush()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceLaunchTarget {
    fileprivate func launch(fallbackBundleID: String) async throws(DomainError<ApplicationReason>) {
        let workspace = NSWorkspace.shared
        let fallback = workspace.urlForApplication(withBundleIdentifier: fallbackBundleID)
        let (named, documents, arguments): (URL?, [URL], [String]) =
            switch self {
            case .appBundle(let bundleID): (workspace.urlForApplication(withBundleIdentifier: bundleID) ?? fallback, [], [])
            case .file(let url): (fallback, [url], [])
            case .url(let url): (nil, [url], [])
            case .executable(let url, let arguments): (url, [], arguments)
            }
        let application = named ?? documents.first.flatMap(workspace.urlForApplication(toOpen:))
        let kind = try DomainError<ApplicationReason>.catching(subject: application?.path(percentEncoded: false)) {
            try application?.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]).contentType
        }
        switch (application, kind) {
        case (let bundle?, .applicationBundle):
            _ = try await Installation(at: bundle).open(documents: documents) { configuration in
                configuration.arguments = arguments
                configuration.activates = false
                configuration.promptsUserIfNeeded = false
                configuration.addsToRecentItems = false
            }
        case (let executable?, _):
            switch FilePath(executable) {
            case let path?:
                let command = Subprocess.Configuration(executable: .path(path), arguments: Arguments(arguments))
                _ = try await DomainError<ApplicationReason>.catching(subject: path.description) { try await command.launch() }
            case nil: throw .init(subject: executable.absoluteString, reason: .noExecutable)
            }
        case (nil, _):
            switch documents.first {
            case let document?:
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                _ = try await DomainError<ApplicationReason>.catching(subject: document.absoluteString) { try await workspace.open(document, configuration: configuration) }
            case nil: throw .init(subject: fallbackBundleID, reason: .absent)
            }
        }
    }
}
