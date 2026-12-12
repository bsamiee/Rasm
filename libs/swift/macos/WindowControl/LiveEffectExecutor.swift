internal import AppKit
internal import Applications
internal import Errors
internal import Foundation
internal import Logging
internal import System
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowLayout
internal import WindowServer

// --- [SERVICES] ------------------------------------------------------------------------

struct WindowServerSession: Sendable {
    let connection: ServerConnection
    let catalog: WindowCatalog
    let parkRegistry: UnmanagedSpaceRegistry
    let accessor: AXWindowAccess
    let batchWriter: FrameBatchWriter

    init(stateDirectory: FilePath?) throws(DomainError<WindowServerReason>) {
        connection = try ServerConnection()
        catalog = WindowCatalog(connection: connection)
        parkRegistry = UnmanagedSpaceRegistry(connection: connection, stateDirectory: stateDirectory)
        accessor = .live(connectionID: connection.sharedConnectionID)
        batchWriter = FrameBatchWriter(accessor: accessor)
    }
}

struct LiveEffectExecutor: Sendable {
    let session: WindowServerSession
    let hud: HUDPresenter
    let logger: Logger
    let clock: any Clock<Duration>

    func perform(_ effect: DesktopEffect, policy: DesktopPolicy) async {
        do {
            switch effect {
            case .writeFrames(let requests): await write(requests)
            case .focusWindow(let windowID, let pid, let sameAppHandoff):
                try await FrameWriter.focusWindow(windowID: windowID.rawValue, pid: pid, accessor: session.accessor, sameAppHandoff: sameAppHandoff, clock: clock)
            case .warpCursor(let point): try CursorController(connection: session.connection).warp(to: point)
            case .setWindowAlpha(let windowID, let alpha): try session.connection.setWindowAlpha(windowID.rawValue, alpha: alpha)
            case .setWindowTransform(let windowID, let transform): try session.connection.setWindowTransform(windowID.rawValue, transform: transform)
            case .performSystemCommand(_, let pid, _, .hide): _ = NSRunningApplication(processIdentifier: pid)?.hide()
            case .performSystemCommand(_, let pid, _, .quit): _ = NSRunningApplication(processIdentifier: pid)?.terminate()
            case .performSystemCommand(let windowID, let pid, _, .fullscreen): try session.accessor.performSystemMenuAction(.enterFullScreen, windowID.rawValue, pid)
            case .performSystemCommand(let windowID, let pid, _, .minimize): try session.accessor.performSystemMenuAction(.minimize, windowID.rawValue, pid)
            case .performSystemCommand(let windowID, let pid, _, .minimizeOthers): try session.accessor.performSystemMenuAction(.minimizeAll, windowID.rawValue, pid)
            case .performSystemCommand(let windowID, let pid, _, .close): try session.accessor.performSystemMenuAction(.close, windowID.rawValue, pid)
            case .parkWindow(let windowID, let pid, let frame, let displayBounds, let spaceID):
                let parked = try session.parkRegistry.park(windowID: windowID.rawValue, originalFrame: frame, displayBounds: displayBounds, currentSpaceID: spaceID?.rawValue)
                await write(parked.parkedFrame.map { offscreen in [FrameWriteRequest(windowID: parked.windowID, pid: pid, targetFrame: offscreen, lane: .park)] } ?? [])
            case .unparkWindow(let windowID, _, let spaceID): _ = try session.parkRegistry.unpark(windowID: windowID.rawValue, targetSpaceID: spaceID?.rawValue)
            case .switchNativeSpace(let target): try await SpaceSwitcher(connection: session.connection, catalog: session.catalog, clock: clock).switchToNativeSpace(target)
            case .presentRadialMenu(let state, let pointer, let displayBounds, let isCenterSelected):
                await hud.presentRadialMenu(state: state, pointer: pointer, displayBounds: displayBounds, isCenterSelected: isCenterSelected, policy: policy)
            case .hideRadialMenu: await hud.hideRadialMenu()
            case .presentZonePreview(let snapshot, let cursor): await hud.presentZonePreview(snapshot: snapshot, cursor: cursor)
            case .hideZonePreview: await hud.hideZonePreview()
            case .presentFocusBorder(let window): try await hud.presentFocusBorder(window, connection: session.connection)
            case .hideFocusBorder: await hud.hideFocusBorder()
            case .presentStripEdgePeeks(let workspace, let displayBounds, let otherDisplayBounds, let gap):
                await hud.presentStripEdgePeeks(workspace: workspace, displayBounds: displayBounds, otherDisplayBounds: otherDisplayBounds, gap: gap)
            case .hideStripEdgePeeks: await hud.hideStripEdgePeeks()
            case .presentSwitcher(let switcher):
                await hud.presentSwitcher(switcher, profiles: policy.switcherProfiles, capture: CaptureService(connection: session.connection, catalog: session.catalog))
            case .hideSwitcher: await hud.hideSwitcher()
            case .presentZoneEditor(let editState): await hud.presentZoneEditor(editState)
            case .hideZoneEditor: await hud.hideZoneEditor()
            case .flashToast(let title, let subtitle, let displayID, let duration): await hud.presentFlashToast(title: title, subtitle: subtitle, displayID: displayID, duration: duration)
            case .launchTarget(let target, let bundleID): try await launch(target, fallbackBundleID: bundleID)
            case .syncWindowNotifications(let windowIDs): session.connection.setObservedWindows(windowIDs.map(\.rawValue))
            case .persistWorkspaceLayout, .deleteWorkspaceLayout, .scheduleStashReveal, .cancelStashReveal: break
            }
        } catch { logger.error("Desktop effect failed: \(error)") }
    }

    private func write(_ requests: [FrameWriteRequest]) async {
        session.batchWriter.enqueue(requests)
        await session.batchWriter.flush().failures.forEach { windowID, error in logger.error("Frame write failed for window \(windowID): \(error)") }
    }

    private func launch(_ target: WorkspaceLaunchTarget, fallbackBundleID: String) async throws {
        let workspace = NSWorkspace.shared
        let (application, document, arguments): (URL?, URL?, [String]) =
            switch target {
            case .appBundle(let bundleID): (workspace.urlForApplication(withBundleIdentifier: bundleID) ?? workspace.urlForApplication(withBundleIdentifier: fallbackBundleID), nil, [])
            case .file(let path): (workspace.urlForApplication(withBundleIdentifier: fallbackBundleID), URL(filePath: path), [])
            case .url(let url): (nil, url, [])
            case .executable(let path, let arguments): (URL(filePath: path), nil, arguments)
            }
        switch (application, try application?.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey]).contentType, document) {
        case (let bundle?, .applicationBundle, _): _ = try await Installation(at: bundle).open(documents: [document].compactMap(\.self)) { configuration in configuration.arguments = arguments }
        case (let executable?, _, _):
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.arguments = arguments
            configuration.activates = false
            _ = try await workspace.openApplication(at: executable, configuration: configuration)
        case (nil, _, let document?): _ = try await workspace.open(document, configuration: NSWorkspace.OpenConfiguration())
        case (nil, _, nil): throw DomainError<ApplicationReason>(subject: fallbackBundleID, reason: .absent)
        }
    }
}
