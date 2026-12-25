internal import AppKit
internal import Applications
internal import Color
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

// --- [TYPES] ---------------------------------------------------------------------------

struct WindowServerSession: Sendable {
    let connection: ServerConnection
    let parkRegistry: UnmanagedSpaceRegistry
    let wallpaper: WallpaperPaletteService
    private let menuBar: MenuBarClearanceMonitor
    private let hud: HUDPresenter
    private let clock: any Clock<Duration>
    let logger = Logger(subsystem: "WindowControl", category: "Session")

    init(stateDirectory: FilePath?, hud: HUDPresenter, clock: any Clock<Duration>) throws(WindowServerError) {
        connection = try ServerConnection()
        parkRegistry = UnmanagedSpaceRegistry(client: .live(connection), stateDirectory: stateDirectory)
        wallpaper = WallpaperPaletteService(captureService: CaptureService(connection: connection))
        menuBar = MenuBarClearanceMonitor(connection: connection)
        self.hud = hud
        self.clock = clock
    }

    // --- [EFFECTS]

    func perform(_ effect: DesktopEffect, settings: WindowSettings, on display: Display?) async throws(WindowControlError) {
        try await WindowControlError.catching { [clock] in
            switch effect {
            case .focusWindow(let windowID, let pid, let sameAppHandoff):
                try await connection.focus(
                    window(windowID, of: pid), handoffDelay: sameAppHandoff ? settings.policy.focusHandoffDelay : nil, verifying: settings.policy.focusVerification, clock: clock)
            case .activateApplication(let pid): try await connection.activateApplication(pid, verifying: settings.policy.focusVerification, clock: clock)
            case .hideApplication(let pid), .performSystemCommand(_, let pid, .hide): try NSRunningApplication.request(pid) { application in application.isHidden || application.hide() }
            case .quitApplication(let pid), .performSystemCommand(_, let pid, .quit): try NSRunningApplication.request(pid) { application in application.terminate() }
            case .warpCursor(let point): try WindowServerError.check(CGWarpMouseCursorPosition(point))
            case .setWindowAlpha(let windowID, let alpha): try connection.performTransaction([.alpha(windowID.rawValue, alpha)])
            case .performSystemCommand(let windowID, let pid, .fullscreen): try await connection.perform(.enterFullScreen, on: window(windowID, of: pid))
            case .performSystemCommand(let windowID, let pid, .minimize): try await connection.perform(.minimize, on: window(windowID, of: pid))
            case .performSystemCommand(let windowID, let pid, .minimizeOthers): try await connection.perform(.minimizeAll, on: window(windowID, of: pid))
            case .performSystemCommand(let windowID, let pid, .close): try await connection.perform(.close, on: window(windowID, of: pid))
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

    private func window(_ id: WindowSnapshot.ID, of pid: pid_t) throws(WindowServerError) -> WindowRecord {
        switch connection.window(id: id.rawValue, reading: []) {
        case let record? where record.ownerPID == pid: record
        case .some, nil: throw .init(.absent)
        }
    }

    func launch(_ target: WorkspaceLaunchTarget, bundleID: String) async throws(WindowControlError) -> ProcessInstance {
        try await WindowControlError.catching { try await target.launch(fallbackBundleID: bundleID) }
    }

    func write(
        _ requests: [FrameWriteRequest], in displays: [Display], motion: WindowMotion, proxyStyle: WindowProxyStyle, fallbackCornerRadii: BezelRadii
    ) async -> (writes: [CGWindowID: FrameWriteOutcome], failures: [WindowServerError]) {
        @Sendable func apply(_ requests: [FrameWriteRequest]) async -> (writes: [CGWindowID: FrameWriteOutcome], failures: [WindowServerError]) {
            connection.frameWriter.enqueue(requests.span)
            let report = await connection.frameWriter.flush(in: displays)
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
                        bounds: window.bounds.applying(.quartzToAppKit), targetBounds: request.targetFrame.applying(.quartzToAppKit), progress: 0,
                        cornerRadii: window.cornerRadii ?? fallbackCornerRadii, opacity: window.alpha, pixelBlockSize: proxyStyle.pixelBlockSize, edgePeekExtent: proxyStyle.edgePeekExtent,
                        feather: proxyStyle.feather, shadowPad: proxyStyle.shadowPad)
                    return ProxyAnimationItem(id: window.id, proxy: proxy, mode: mode, ownerPID: window.ownerPID)
                }
            }
            return await hud.animateProxy(items, policy: timing, rendering: rendering, on: connection) { await apply(requests) }
        }
    }

    // --- [HUD]

    func refreshNavigation(_ key: LogicalWorkspaceKey, in desktop: DesktopState) async {
        let projection = WorkspaceNavigation(key, in: desktop)
        let tint = projection == nil ? nil : await accent(desktop.settings.overlays.accent, on: projection?.display)
        await hud.refreshNavigation(projection, on: key.surface.displayUUID, accent: tint)
    }

    func presentSwitcherActivationFailure(_ failure: WindowControlError, session: UInt64, on displayID: Display.ID?, settings: WindowSettings) async {
        let clearance = settings.overlays.avoidsOccupiedMenuBar ? await menuBar.refresh() : []
        await hud.presentSwitcherActivationFailure(failure, session: session, on: displayID, for: settings.policy.flashDuration, clearance: clearance.first { $0.displayID == displayID?.rawValue })
    }

    private func accent(_ source: WindowAccent, on display: Display?) async -> PerceptualColor? {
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
