internal import Algorithms
internal import AppKit
internal import Applications
internal import CasePathsCore
internal import Clocks
internal import Color
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Imaging
internal import Privacy
internal import Processes
internal import Synchronization
internal import System
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowServer
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

struct WindowServerSession: Sendable {
    let connection: ServerConnection
    let wallpaper: WallpaperPaletteService
    let parkRegistry: UnmanagedSpaceRegistry
    let hud: HUDPresenter
    let clock: AnyClock<Duration>
    let alphas: WindowAlphaJournal
    private let menuBar: MenuBarClearanceMonitor
    private let requestingScreenCapture: Bool
    let logger = Logger(subsystem: "WindowControl", category: "Session")

    init(
        stateDirectory: FilePath?, hud: HUDPresenter, settings: WindowSettings, server: WindowController.ServerPolicy, requestingScreenCapture: Bool, clock: AnyClock<Duration>
    ) async throws(WindowServerError) {
        connection = try ServerConnection(accessibility: server.accessibility, windows: server.windows)
        parkRegistry = UnmanagedSpaceRegistry(
            connection: connection, policy: server.parking, framePolicy: settings.policy.frameWrite, settlingWithin: settings.policy.spaceSwitchTimeout, stateDirectory: stateDirectory)
        wallpaper = WallpaperPaletteService(capture: CaptureService(connection: connection))
        menuBar = MenuBarClearanceMonitor(connection: connection, messagingTimeout: server.menuBarMessagingTimeout, maximumStatusItemWidthFraction: server.maximumStatusItemWidthFraction)
        alphas = WindowAlphaJournal(at: stateDirectory?.appending("hidden-windows.json"), on: connection)
        (self.hud, self.clock, self.requestingScreenCapture) = (hud, clock, requestingScreenCapture)
        let parked = await WindowServerError.failure { () async throws(WindowServerError) in _ = try await parkRegistry.recoverPendingJournal() }
        let (failures, pending) = [parked, WindowServerError.failure(of: alphas.restore)].compactMap(\.self).partitioned { failure in failure.is(\.recoveryPending) }
        pending.forEach { failure in logger.warning("Windows remain pending recovery: \(String(describing: failure), privacy: .public)") }
        do throws(WindowServerError) {
            try WindowServerError(failures)?.raise()
            try WindowServerError.checkCancellation()
            try await hud.configure(settings.overlays, settlingWithin: settings.policy.spaceSwitchTimeout)
            try WindowServerError.checkCancellation()
        } catch {
            throw await withTaskCancellationShield {
                await hud.shutdown()
                return await close(after: error) ?? error
            }
        }
    }

    func close(after startupFailure: WindowServerError? = nil) async -> WindowServerError? {
        let parking = await WindowServerError.failure { () async throws(WindowServerError) in try await parkRegistry.shutdown() }
        let restoration = startupFailure == nil ? WindowServerError.failure(of: alphas.restore) : nil
        await connection.finish()
        return WindowServerError([startupFailure, parking, restoration])
    }

    // --- [IDENTITY]

    static func isLiving(_ process: ProcessInstance?) throws(WindowServerError) -> Bool {
        let process = try WindowServerError.require(process, or: .unanswered)
        do throws(Errno) { return try process.presence() == .living } catch { throw .system(error) }
    }

    func current(_ snapshot: WindowSnapshot, reading fields: WindowRecord.Fields = []) throws(WindowServerError) -> WindowRecord {
        try Self.confirm(snapshot, in: connection.window(id: snapshot.id.rawValue, reading: fields))
    }

    static func confirm(_ snapshot: WindowSnapshot, in record: WindowRecord?) throws(WindowServerError) -> WindowRecord {
        try WindowServerError.require(snapshot.hasIdentity, .unanswered)
        let record = try WindowServerError.require(record, or: .absent)
        try WindowServerError.require(record.ownerConnection != 0, .unanswered)
        try WindowServerError.require(snapshot.matches(record), .noSuchProcess)
        try WindowServerError.require(isLiving(snapshot.process), .noSuchProcess)
        return record
    }

    func pointed(_ window: WindowSnapshot, at point: CGPoint) throws(WindowServerError) -> WindowRecord? {
        let hit = try connection.window(at: point, reading: [])
        let selected = try current(window)
        return hit?.acceptsPointerInput == true && hit?.sameOwner(as: selected) == true ? selected : nil
    }

    static func source(of record: WindowRecord) throws(WindowServerError) -> SpaceRecord.ID {
        let spaces = try WindowServerError.require(record.spaceIDs.flatMap { spaces in spaces.contains(0) ? nil : spaces }, or: .unanswered)
        return try WindowServerError.require(spaces.count == 1 ? spaces.first : nil, or: .refused)
    }

    // --- [EFFECTS]

    var operations: WindowController.Operations {
        WindowController.Operations(
            write: write,
            activate: { target, display, timeout throws(WindowServerError) in
                let switched = try await connection.switchSpace(to: target, settlingWithin: timeout, on: display, clock: clock)
                return (switched, await connection.spaceLayout)
            }, launch: { target, bundleID throws(ApplicationError) in try await target.launch(fallbackBundleID: bundleID) },
            perform: { effect, desktop, isCurrent throws(WindowControlError) in try await WindowControlError.catching { try await perform(effect, in: desktop, whileCurrent: isCurrent) } },
            hover: { window, front throws(WindowControlError) in try await WindowControlError.catching { try await connection.isHovering(window, from: front) } },
            hit: { point, desktop throws(WindowControlError) in try await WindowControlError.catching { try await hit(at: point, in: desktop) } }, isCurrent: \.isCurrentAttachment, read: current,
            move: { record, source, destination, timeout throws(WindowServerError) in
                try await connection.move([record], toManagedSpace: destination, from: source, settlingWithin: timeout, clock: clock)
            }, topology: { () throws(WindowServerError) in (await connection.spaceLayout, connection.managedDisplays()) },
            submit: { command, record throws(WindowServerError) in try await connection.perform(command == .minimize ? .minimize : .unminimize, on: record, clock: clock) })
    }

    func focus(
        _ window: WindowRecord, raises: Bool, isHandoff: Bool, under policy: DesktopPolicy, within limit: Duration? = nil, whileCurrent isCurrent: @escaping @Sendable () -> Bool
    ) async throws(WindowServerError) {
        try await connection.focus(
            window, raises: raises, handoffDelay: isHandoff ? policy.focusHandoffDelay : nil, notClicking: policy.unclickedApplications,
            verifying: FocusVerification(timeout: limit ?? policy.focusVerificationTimeout, interval: policy.focusVerificationInterval), clock: clock, whileCurrent: isCurrent)
    }

    private func perform(_ effect: DesktopEffect, in desktop: DesktopState, whileCurrent isCurrent: @escaping @Sendable () -> Bool) async throws(any Error) {
        let (policy, overlays) = (desktop.settings.policy, desktop.settings.overlays)
        func window(_ selected: WindowSnapshot) throws(WindowServerError) -> WindowRecord {
            try WindowServerError.require(desktop.current(selected) != nil, .noSuchProcess)
            return try current(selected)
        }
        switch effect {
        case .focusWindow(let selected, let isHandoff, let raises): try await focus(window(selected), raises: raises, isHandoff: isHandoff, under: policy, whileCurrent: isCurrent)
        case .activateApplication(let application):
            try application.requireLive()
            try await connection.activateApplication(application.process, verifying: policy.focusVerification, clock: clock)
        case .hideApplication(let application): try await Self.request(.hide, of: application, whileCurrent: isCurrent)
        case .quitApplication(let application): try await Self.request(.quit, of: application, whileCurrent: isCurrent)
        case .warpCursor(let point): try DesktopCursor.warp(to: point)
        case .setWindowAlpha(let selected, let alpha): try connection.setAlpha(alpha, for: window(selected))
        case .performSystemCommand(let selected, .fullscreen): try await connection.perform(.toggleFullScreen, on: window(selected), clock: clock)
        case .performSystemCommand(let selected, .close): try await connection.perform(.close, on: window(selected), clock: clock)
        case .performSystemCommand(let selected, let command):
            _ = try window(selected)
            try await Self.request(command, of: RunningApplication(WindowServerError.require(selected.process, or: .unanswered)), whileCurrent: isCurrent)
        case .parkWindow(let selected, let displayBounds, let requiringSpace):
            _ = try await parkRegistry.park(windowID: window(selected).id, displayBounds: displayBounds, requiringSpace: requiringSpace)
        case .unparkWindow(let selected, let spaceID): _ = try await WindowServerError.require(parkRegistry.unpark(windowID: window(selected).id, targetSpaceID: spaceID), or: .absent)
        case .flashToast(let title, let subtitle, let displayID):
            let clearances = await clearances(under: overlays)
            try WindowServerError.require(isCurrent(), .cancelled)
            await hud.flash(title: title, subtitle: subtitle, on: displayID ?? desktop.activeDisplay?.id, in: desktop, clearances: clearances)
        case .launchTarget, .moveWindowToSpace, .moveToSpace, .switchNativeSpace, .writeFrames, .persistWorkspaceLayout, .deleteWorkspaceLayout, .reconcileHotKeys: throw WindowServerError.refused
        }
    }

    @MainActor private static func request(_ command: SystemWindowCommand, of application: RunningApplication, whileCurrent isCurrent: @Sendable () -> Bool) throws(ApplicationError) {
        try application.requireLive()
        try ApplicationError.checkCancellation()
        try ApplicationError.require(isCurrent(), .cancelled)
        let isAccepted =
            switch command {
            case .hide: application.application.isHidden || application.application.hide()
            case .quit: application.application.terminate()
            case .close, .fullscreen, .minimize, .minimizeOthers, .unminimize: false
            }
        let refused = isAccepted ? nil : application
        try refused?.requireLive()
        try ApplicationError.require(refused == nil, .refused)
    }

    private func write(_ requests: [FrameWriteRequest], in desktop: DesktopState, motion: WindowMotion, policy: FrameWritePolicy) async -> (report: FrameWriteReport, failures: [WindowServerError]) {
        let writer = FrameBatch(requests: requests, desktop: desktop, policy: policy, session: self)
        switch motion {
        case .instant: return (await writer.write(motion: .instant), [])
        case .frame(let timing): return (await writer.write(motion: .system(.eased(over: timing.duration, every: timing.interval))), [])
        case .proxy(let timing, let mode, let rendering):
            let eased = await FrameMotion.system(.eased(over: timing.duration, every: timing.interval))
            do throws(WindowServerError) {
                try WindowServerError.checkCancellation()
                let animates = eased != .instant && timing.duration > .zero && timing.interval.map { $0 > .zero } != false && requests.contains(where: \.animates)
                let pending = animates ? try alphas.pending() : []
                let moves = animates ? try writer.moves(excluding: Set(pending.lazy.map(\.id))) : []
                let pictures = moves.isEmpty ? nil : await hud.proxy(moves, mode: mode, rendering: rendering, on: connection, displays: desktop.displays)
                return moves.isEmpty ? (await writer.write(motion: .instant), []) : await WindowAnimation(of: moves, showing: pictures, pending: pending, for: writer).run(eased)
            } catch { return (await writer.write(motion: .instant), [error]) }
        }
    }

    // --- [OVERLAYS]

    func show(_ overlays: DesktopOverlays, in desktop: DesktopState) async {
        await hud.show(overlays, in: desktop, on: connection) { display in await accent(desktop.settings.overlays.accent, on: display) }
    }

    func presentSwitcherActivationFailure(_ failure: WindowControlError, from panel: SwitcherState, in desktop: DesktopState) async {
        await hud.presentSwitcherActivationFailure(failure, from: panel, in: desktop, clearances: await clearances(under: desktop.settings.overlays))
    }

    private func clearances(under overlays: WindowSettings.Overlays) async -> Result<[MenuBarClearance], WindowServerError>? {
        overlays.avoidsOccupiedMenuBar ? await Result { () async throws(WindowServerError) in try await menuBar.clearances() } : nil
    }

    private func accent(_ source: WindowAccent, on display: Display?) async -> PerceptualColor? {
        switch source {
        case .system: return nil
        case .fixed(let accent): return accent
        case .wallpaper:
            let isCurrent = { !Task.isCancelled && display?.isRetired != true }
            do throws(WindowServerError) {
                let palette = try await isCurrent() ? palette(on: display, whileCurrent: isCurrent) : nil
                return isCurrent() ? palette?.accent.color : nil
            } catch {
                logger.debug("Wallpaper palette unavailable: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }

    private func palette(on display: Display?, whileCurrent isCurrent: () -> Bool) async throws(WindowServerError) -> ImagePalette? {
        do throws(WindowServerError) { return try await wallpaper.palette(on: display) } catch .privacy(.notDetermined) where requestingScreenCapture {
            try WindowServerError.require(isCurrent(), .cancelled)
            try await Permission.request([.screenCapture]).first.map(WindowServerError.privacy)?.raise()
            try WindowServerError.require(isCurrent(), .cancelled)
            return try await wallpaper.palette(on: display)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WorkspaceLaunchTarget {
    func launch(fallbackBundleID: String) async throws(ApplicationError) -> ProcessInstance {
        let workspace = NSWorkspace.shared
        let fallback = { workspace.urlForApplication(withBundleIdentifier: fallbackBundleID) }
        let (named, documents, arguments): (URL?, [URL], [String]) =
            switch self {
            case .appBundle(let bundleID): (workspace.urlForApplication(withBundleIdentifier: bundleID) ?? (bundleID == fallbackBundleID ? nil : fallback()), [], [])
            case .file(let url), .url(let url): (fallback(), [url], [])
            case .executable(let url, let arguments): (url, [], arguments)
            }
        let application = named ?? documents.first.flatMap(workspace.urlForApplication(toOpen:))
        let kind = try ApplicationError.catching { try application?.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]).contentType }
        try ApplicationError.checkCancellation()
        switch (application, kind, self) {
        case (let bundle?, .applicationBundle, _):
            return try await Installation(at: bundle).open(documents: documents, stateRestoration: .restore) { configuration in
                configuration.arguments = arguments
                configuration.activates = false
                configuration.promptsUserIfNeeded = false
                configuration.addsToRecentItems = false
            }.process
        case (let executable?, _, .executable):
            let path = try ApplicationError.require(FilePath(executable), or: .noExecutable)
            return try ApplicationError.catching { try ProcessInstance.spawn(executable: path, arguments: arguments).process }
        case (.some, _, _): throw .noExecutable
        case (nil, _, _):
            let document = try ApplicationError.require(documents.first, or: .absent)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            let application = try await ApplicationError.catching { try await workspace.open(document, configuration: configuration) }
            return try RunningApplication(application).process
        }
    }
}
