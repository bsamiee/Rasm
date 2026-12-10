internal import AppKit
internal import Applications
public import CoreGraphics
public import Foundation
public import KeyLayout
public import Logging
internal import Observation
internal import SwiftUI
internal import Synchronization
public import System
public import WindowHUD
public import WindowLayout
public import WindowServer
internal import Windowing

// --- [MODELS] --------------------------------------------------------------------------

public struct CommandExecutionSummary: Equatable, Codable, Sendable {
    public let command: WindowCommand
    public let effectCount: Int
    public let focusedWindowID: CGWindowID?

    public init(command: WindowCommand, effectCount: Int, focusedWindowID: CGWindowID?) {
        self.command = command
        self.effectCount = effectCount
        self.focusedWindowID = focusedWindowID
    }
}

public struct DesktopStateSummary: Equatable, Codable, Sendable {
    public let displayCount: Int
    public let windowCount: Int
    public let focusedWindowID: CGWindowID?
    public let activeDisplayID: DisplayID?
    public let activeSpaceID: SpaceID?
    public let stashedWindowCount: Int
    public let workspaceLayoutCount: Int
    public let activeVirtualWorkspace: Int
    public let interactionMode: InteractionModeKind

    public init(from state: DesktopState) {
        displayCount = state.displays.count
        windowCount = state.windows.count
        focusedWindowID = state.focusedWindowID
        activeDisplayID = state.activeDisplayID
        activeSpaceID = state.activeSpaceID
        stashedWindowCount = state.stash.entries.count
        workspaceLayoutCount = state.workspaceLayouts.count
        activeVirtualWorkspace = state.activeVirtualWorkspace
        interactionMode = state.interactionMode.kind
    }
}

public struct WindowControlRuntime: Sendable {
    // --- [EFFECT_HANDLERS]

    public var writeFrames: @Sendable ([FrameWriteRequest]) async -> Void
    public var focusWindow: @Sendable (CGWindowID, pid_t, Bool) async -> Void
    public var warpCursor: @Sendable (CGPoint) async -> Void
    public var setWindowAlpha: @Sendable (CGWindowID, Float) async -> Void
    public var setWindowTransform: @Sendable (CGWindowID, CGAffineTransform) async -> Void
    public var performSystemCommand: @Sendable (CGWindowID, pid_t, String, SystemWindowCommand) async -> Void
    public var parkWindow: @Sendable (CGWindowID, pid_t, CGRect, CGRect, SpaceID?) async -> Void
    public var unparkWindow: @Sendable (CGWindowID, pid_t, SpaceID?) async -> Void
    public var switchNativeSpace: @Sendable (NativeSpaceTarget) async -> Void
    public var presentRadialMenu: @Sendable (RadialState, CGPoint, CGRect, Bool) async -> Void
    public var hideRadialMenu: @Sendable () async -> Void
    public var presentZonePreview: @Sendable (ZonePreviewSnapshot, CGPoint?) async -> Void
    public var hideZonePreview: @Sendable () async -> Void
    public var presentFocusBorder: @Sendable (FocusBorderTarget) async -> Void
    public var hideFocusBorder: @Sendable () async -> Void
    public var presentStripEdgePeeks: @Sendable (StripWorkspace<CGWindowID>, CGRect, [CGRect], Double) async -> Void
    public var hideStripEdgePeeks: @Sendable () async -> Void
    public var presentSwitcher: @Sendable (SwitcherState<CGWindowID>) async -> Void
    public var hideSwitcher: @Sendable () async -> Void
    public var presentZoneEditor: @Sendable (ZoneEditState) async -> Void
    public var hideZoneEditor: @Sendable () async -> Void
    public var flashToast: @Sendable (String, String?, DisplayID?, Duration) async -> Void
    public var launchTarget: @Sendable (WorkspaceLaunchTarget, String) async -> Void
    public var syncWindowNotifications: @Sendable ([CGWindowID]) async -> Void

    // --- [CONSTANTS]

    public static let headless = Self()

    // --- [INITIALIZATION]

    public init(
        writeFrames: @escaping @Sendable ([FrameWriteRequest]) async -> Void = { _ in },
        focusWindow: @escaping @Sendable (CGWindowID, pid_t, Bool) async -> Void = { _, _, _ in },
        warpCursor: @escaping @Sendable (CGPoint) async -> Void = { _ in },
        setWindowAlpha: @escaping @Sendable (CGWindowID, Float) async -> Void = { _, _ in },
        setWindowTransform: @escaping @Sendable (CGWindowID, CGAffineTransform) async -> Void = { _, _ in },
        performSystemCommand: @escaping @Sendable (CGWindowID, pid_t, String, SystemWindowCommand) async -> Void = { _, _, _, _ in },
        parkWindow: @escaping @Sendable (CGWindowID, pid_t, CGRect, CGRect, SpaceID?) async -> Void = { _, _, _, _, _ in },
        unparkWindow: @escaping @Sendable (CGWindowID, pid_t, SpaceID?) async -> Void = { _, _, _ in },
        switchNativeSpace: @escaping @Sendable (NativeSpaceTarget) async -> Void = { _ in },
        presentRadialMenu: @escaping @Sendable (RadialState, CGPoint, CGRect, Bool) async -> Void = { _, _, _, _ in },
        hideRadialMenu: @escaping @Sendable () async -> Void = {},
        presentZonePreview: @escaping @Sendable (ZonePreviewSnapshot, CGPoint?) async -> Void = { _, _ in },
        hideZonePreview: @escaping @Sendable () async -> Void = {},
        presentFocusBorder: @escaping @Sendable (FocusBorderTarget) async -> Void = { _ in },
        hideFocusBorder: @escaping @Sendable () async -> Void = {},
        presentStripEdgePeeks: @escaping @Sendable (StripWorkspace<CGWindowID>, CGRect, [CGRect], Double) async -> Void = { _, _, _, _ in },
        hideStripEdgePeeks: @escaping @Sendable () async -> Void = {},
        presentSwitcher: @escaping @Sendable (SwitcherState<CGWindowID>) async -> Void = { _ in },
        hideSwitcher: @escaping @Sendable () async -> Void = {},
        presentZoneEditor: @escaping @Sendable (ZoneEditState) async -> Void = { _ in },
        hideZoneEditor: @escaping @Sendable () async -> Void = {},
        flashToast: @escaping @Sendable (String, String?, DisplayID?, Duration) async -> Void = { _, _, _, _ in },
        launchTarget: @escaping @Sendable (WorkspaceLaunchTarget, String) async -> Void = { _, _ in },
        syncWindowNotifications: @escaping @Sendable ([CGWindowID]) async -> Void = { _ in },
    ) {
        self.writeFrames = writeFrames
        self.focusWindow = focusWindow
        self.warpCursor = warpCursor
        self.setWindowAlpha = setWindowAlpha
        self.setWindowTransform = setWindowTransform
        self.performSystemCommand = performSystemCommand
        self.parkWindow = parkWindow
        self.unparkWindow = unparkWindow
        self.switchNativeSpace = switchNativeSpace
        self.presentRadialMenu = presentRadialMenu
        self.hideRadialMenu = hideRadialMenu
        self.presentZonePreview = presentZonePreview
        self.hideZonePreview = hideZonePreview
        self.presentFocusBorder = presentFocusBorder
        self.hideFocusBorder = hideFocusBorder
        self.presentStripEdgePeeks = presentStripEdgePeeks
        self.hideStripEdgePeeks = hideStripEdgePeeks
        self.presentSwitcher = presentSwitcher
        self.hideSwitcher = hideSwitcher
        self.presentZoneEditor = presentZoneEditor
        self.hideZoneEditor = hideZoneEditor
        self.flashToast = flashToast
        self.launchTarget = launchTarget
        self.syncWindowNotifications = syncWindowNotifications
    }

    public static func live(
        stateDirectory: FilePath? = nil,
        clock: any Clock<Duration> = ContinuousClock(),
        logger: Logger = Logger(label: "WindowControl"),
    ) -> Self {
        let serverBridge = LiveServerBridge(
            spacesJournalPath: WindowController.spacesJournalPath(in: stateDirectory),
            logger: logger,
        )
        let hudBridge = LiveHUDBridge(clock: clock)
        return Self(
            writeFrames: { requests in
                await serverBridge.writeFrames(requests)
            },
            focusWindow: { windowID, pid, sameAppHandoff in
                await serverBridge.focusWindow(windowID: windowID, pid: pid, sameAppHandoff: sameAppHandoff)
            },
            warpCursor: { point in
                serverBridge.warpCursor(to: point)
            },
            setWindowAlpha: { windowID, alpha in
                serverBridge.setWindowAlpha(windowID: windowID, alpha: alpha)
            },
            setWindowTransform: { windowID, transform in
                serverBridge.setWindowTransform(windowID: windowID, transform: transform)
            },
            performSystemCommand: { windowID, pid, _, command in
                serverBridge.performSystemCommand(windowID: windowID, pid: pid, command: command)
            },
            parkWindow: { windowID, pid, originalFrame, displayBounds, currentSpaceID in
                await serverBridge.parkWindow(
                    windowID: windowID,
                    pid: pid,
                    originalFrame: originalFrame,
                    displayBounds: displayBounds,
                    currentSpaceID: currentSpaceID,
                )
            },
            unparkWindow: { windowID, pid, targetSpaceID in
                await serverBridge.unparkWindow(windowID: windowID, pid: pid, targetSpaceID: targetSpaceID)
            },
            switchNativeSpace: { target in
                serverBridge.switchNativeSpace(target)
            },
            presentRadialMenu: { radialState, pointer, displayBounds, isCenterSelected in
                await MainActor.run {
                    hudBridge.presentRadialMenu(
                        state: radialState,
                        pointer: pointer,
                        displayBounds: displayBounds,
                        isCenterSelected: isCenterSelected,
                    )
                }
            },
            hideRadialMenu: {
                await MainActor.run { hudBridge.hideRadialMenu() }
            },
            presentZonePreview: { snapshot, cursor in
                await MainActor.run { hudBridge.presentZonePreview(snapshot: snapshot, cursor: cursor) }
            },
            hideZonePreview: {
                await MainActor.run { hudBridge.hideZonePreview() }
            },
            presentFocusBorder: { target in
                await MainActor.run { hudBridge.presentFocusBorder(target) }
            },
            hideFocusBorder: {
                await MainActor.run { hudBridge.hideFocusBorder() }
            },
            presentStripEdgePeeks: { workspace, displayBounds, otherBounds, gap in
                await MainActor.run {
                    hudBridge.presentStripEdgePeeks(
                        workspace: workspace,
                        displayBounds: displayBounds,
                        otherDisplayBounds: otherBounds,
                        gap: gap,
                    )
                }
            },
            hideStripEdgePeeks: {
                await MainActor.run { hudBridge.hideStripEdgePeeks() }
            },
            presentSwitcher: { switcherState in
                await MainActor.run { hudBridge.presentSwitcher(switcherState) }
            },
            hideSwitcher: {
                await MainActor.run { hudBridge.hideSwitcher() }
            },
            presentZoneEditor: { editState in
                await MainActor.run { hudBridge.presentZoneEditor(editState) }
            },
            hideZoneEditor: {
                await MainActor.run { hudBridge.hideZoneEditor() }
            },
            flashToast: { title, subtitle, displayID, duration in
                await MainActor.run {
                    hudBridge.presentFlashToast(
                        title: title,
                        subtitle: subtitle,
                        displayID: displayID,
                        duration: duration,
                    )
                }
            },
            launchTarget: { target, bundleID in
                await LiveLaunchBridge.launch(target, fallbackBundleID: bundleID, logger: logger)
            },
            syncWindowNotifications: { windowIDs in
                serverBridge.syncWindowNotifications(windowIDs)
            },
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor WindowController {
    // --- [PROPERTIES]

    public let stateDirectory: FilePath?
    public private(set) var state: DesktopState
    private let runtime: WindowControlRuntime
    private let layoutStore: (any LayoutStore)?
    private let clock: any Clock<Duration>
    private let logger: Logger
    private var stashRevealTasks: [CGWindowID: Task<Void, Never>] = [:]

    // --- [DERIVED_PATHS]

    public static func spacesJournalPath(in directory: FilePath?) -> FilePath? {
        directory?.appending("spaces-journal.json")
    }

    public static func hotkeysJournalPath(in directory: FilePath?) -> FilePath? {
        directory?.appending("hotkeys-journal.json")
    }

    public static func layoutsDirectoryPath(in directory: FilePath?) -> FilePath? {
        directory?.appending("layouts")
    }

    // --- [INITIALIZATION]

    public init(
        stateDirectory: FilePath? = nil,
        initialState: DesktopState = DesktopState(),
        layoutStore: (any LayoutStore)? = nil,
        runtime: WindowControlRuntime? = nil,
        clock: any Clock<Duration> = ContinuousClock(),
        logger: Logger = Logger(label: "WindowControl"),
    ) {
        self.stateDirectory = stateDirectory
        self.state = initialState
        self.layoutStore = layoutStore ?? Self.layoutsDirectoryPath(in: stateDirectory).map(FileLayoutStore.init(directory:))
        self.runtime = runtime ?? .live(stateDirectory: stateDirectory, clock: clock, logger: logger)
        self.clock = clock
        self.logger = logger
    }

    // --- [DISPATCH]

    @discardableResult
    public func dispatch(_ event: DesktopEvent) async -> [DesktopEffect] {
        let effects = WindowControlReducer.reduce(state: &state, event: event)
        for effect in effects {
            await perform(effect)
        }
        return effects
    }

    public func execute(
        _ command: WindowCommand,
        target: WindowTarget = .focused,
        shiftHeld: Bool = false,
    ) async throws(ControlError) -> CommandExecutionSummary {
        if requiresTargetWindow(command, shiftHeld: shiftHeld), state.resolveWindow(for: target) == nil {
            throw ControlError(subject: "window target", reason: .windowNotFound)
        }
        let effects = await dispatch(.execute(command: command, target: target, shiftHeld: shiftHeld))
        return CommandExecutionSummary(
            command: command,
            effectCount: effects.count,
            focusedWindowID: state.focusedWindowID,
        )
    }

    public func query(_ kind: WindowQueryKind) -> WindowQueryResponse {
        switch kind {
            case .state:
                .state(DesktopStateSummary(from: state))
            case .windows:
                .windows(items: state.orderedWindows)
            case .displays:
                .displays(items: state.displays)
            case .focusedWindow:
                .focusedWindow(window: state.focusedWindowID.flatMap { id in state.windows[id] })
            case .zones:
                .zones(store: state.zones)
            case .stashed:
                .stashed(entries: state.stash.entries.values.sorted { lhs, rhs in lhs.windowID < rhs.windowID })
            case .workspaces:
                .workspaces(
                    layouts: state.workspaceLayouts.values.sorted { lhs, rhs in lhs.name < rhs.name },
                    activeVirtualWorkspace: state.activeVirtualWorkspace,
                )
            case .interactionMode:
                .interactionMode(mode: state.interactionMode.kind)
        }
    }

    public func applyWorkspaceLayout(named name: String) async throws(ControlError) -> [DesktopEffect] {
        guard
            let matched = state.workspaceLayouts.values.first(where: { layout in
                layout.name.caseInsensitiveCompare(name) == .orderedSame
            })
        else {
            throw ControlError(subject: name, reason: .layoutNotFound(name))
        }
        return await dispatch(.workspaceLayoutApply(id: matched.id))
    }

    public func loadSavedLayouts() async throws(ControlError) {
        guard let layoutStore else { return }
        let loaded = try await layoutStore.loadAll()
        for layout in loaded {
            state.workspaceLayouts[layout.id] = layout
        }
    }

    public func updatePolicy(_ edit: @Sendable (inout DesktopPolicy) -> Void) {
        var next = state.policy
        edit(&next)
        state.policy = next
    }

    public func updateBindings(_ bindings: BindingStore<SystemShortcut>) {
        state.bindings = bindings
    }

    @discardableResult
    public func shutdown() async -> [DesktopEffect] {
        for task in stashRevealTasks.values {
            task.cancel()
        }
        stashRevealTasks.removeAll()
        return await dispatch(.shutdown)
    }

    // --- [EFFECT_EXECUTION]

    private func perform(_ effect: DesktopEffect) async {
        switch effect {
            case .writeFrames(let requests):
                await runtime.writeFrames(requests)
            case .focusWindow(let windowID, let pid, let sameAppHandoff):
                await runtime.focusWindow(windowID, pid, sameAppHandoff)
            case .warpCursor(let point):
                await runtime.warpCursor(point)
            case .setWindowAlpha(let windowID, let alpha):
                await runtime.setWindowAlpha(windowID, alpha)
            case .setWindowTransform(let windowID, let transform):
                await runtime.setWindowTransform(windowID, transform)
            case .performSystemCommand(let windowID, let pid, let bundleID, let command):
                await runtime.performSystemCommand(windowID, pid, bundleID, command)
            case .parkWindow(let windowID, let pid, let originalFrame, let displayBounds, let currentSpaceID):
                await runtime.parkWindow(windowID, pid, originalFrame, displayBounds, currentSpaceID)
            case .unparkWindow(let windowID, let pid, let targetSpaceID):
                await runtime.unparkWindow(windowID, pid, targetSpaceID)
            case .switchNativeSpace(let target):
                await runtime.switchNativeSpace(target)
            case .presentRadialMenu(let radialState, let pointer, let displayBounds, let isCenterSelected):
                await runtime.presentRadialMenu(radialState, pointer, displayBounds, isCenterSelected)
            case .hideRadialMenu:
                await runtime.hideRadialMenu()
            case .presentZonePreview(let snapshot, let cursor):
                await runtime.presentZonePreview(snapshot, cursor)
            case .hideZonePreview:
                await runtime.hideZonePreview()
            case .presentFocusBorder(let target):
                await runtime.presentFocusBorder(target)
            case .hideFocusBorder:
                await runtime.hideFocusBorder()
            case .presentStripEdgePeeks(let workspace, let displayBounds, let otherDisplayBounds, let gap):
                await runtime.presentStripEdgePeeks(workspace, displayBounds, otherDisplayBounds, gap)
            case .hideStripEdgePeeks:
                await runtime.hideStripEdgePeeks()
            case .presentSwitcher(let switcherState):
                await runtime.presentSwitcher(switcherState)
            case .hideSwitcher:
                await runtime.hideSwitcher()
            case .presentZoneEditor(let editState):
                await runtime.presentZoneEditor(editState)
            case .hideZoneEditor:
                await runtime.hideZoneEditor()
            case .flashToast(let title, let subtitle, let displayID, let duration):
                await runtime.flashToast(title, subtitle, displayID, duration)
            case .launchTarget(let target, let bundleID):
                await runtime.launchTarget(target, bundleID)
            case .persistWorkspaceLayout(let layout):
                await performLayoutStoreOperation("persist workspace layout \(layout.name)") { store throws(ControlError) in
                    try await store.save(layout)
                }
            case .deleteWorkspaceLayout(let id):
                await performLayoutStoreOperation("delete workspace layout \(id)") { store throws(ControlError) in
                    try await store.delete(id: id)
                }
            case .syncWindowNotifications(let windowIDs):
                await runtime.syncWindowNotifications(windowIDs)
            case .scheduleStashReveal(let windowID, let delay):
                scheduleStashRevealTask(windowID: windowID, delay: delay)
            case .cancelStashReveal(let windowID):
                stashRevealTasks.removeValue(forKey: windowID)?.cancel()
        }
    }

    private func performLayoutStoreOperation(
        _ description: String,
        _ work: (any LayoutStore) async throws(ControlError) -> Void,
    ) async {
        guard let layoutStore else { return }
        do throws(ControlError) {
            try await work(layoutStore)
        } catch {
            logger.error("Failed to \(description): \(error)")
        }
    }

    private func scheduleStashRevealTask(windowID: CGWindowID, delay: Duration) {
        stashRevealTasks.removeValue(forKey: windowID)?.cancel()
        let activeClock = clock
        stashRevealTasks[windowID] = Task { [weak self] in
            do {
                try await activeClock.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await completeStashReveal(windowID: windowID)
        }
    }

    private func completeStashReveal(windowID: CGWindowID) async {
        stashRevealTasks.removeValue(forKey: windowID)
        _ = await dispatch(.stashRevealDue(windowID: windowID))
    }

    private func requiresTargetWindow(_ command: WindowCommand, shiftHeld: Bool) -> Bool {
        switch command {
            case .space, .unstash, .switcherMove, .switcherAction, .tileBalance, .tileFlatten, .tileLayout,
                .stripMove, .stripResize, .stripCenter, .stripToggleTabbed, .stripConsume, .stripExpel:
                false
            case .paired(let primary, let opposite):
                requiresTargetWindow(shiftHeld ? opposite : primary, shiftHeld: false)
            case .cycle(_, let steps, _):
                steps.contains { step in requiresTargetWindow(step, shiftHeld: false) }
            case .place, .custom, .snapEdge, .zone, .zoneSpan, .tileFocus, .tileSwap, .tileMove,
                .tilePromote, .tileToggleFloat, .display, .system, .stash, .undo, .initial:
                true
        }
    }
}

// --- [LIVE_BRIDGES] --------------------------------------------------------------------

private final class LiveServerBridge: Sendable {
    private struct Handles: Sendable {
        let connection: ServerConnection
        let parkRegistry: UnmanagedSpaceRegistry
        let spaceSwitcher: SpaceSwitcher
        let cursor: CursorController
        let accessor: AXWindowAccess
        let batchWriter: FrameBatchWriter
    }

    private let spacesJournalPath: FilePath?
    private let logger: Logger
    private let handles = Mutex<Handles?>(nil)

    init(spacesJournalPath: FilePath?, logger: Logger) {
        self.spacesJournalPath = spacesJournalPath
        self.logger = logger
    }

    func writeFrames(_ requests: [FrameWriteRequest]) async {
        guard !requests.isEmpty, let live = resolveHandles() else { return }
        live.batchWriter.enqueue(requests)
        let report = await live.batchWriter.flush()
        for (windowID, error) in report.failures {
            logger.error("Frame write failed for window \(windowID): \(error)")
        }
    }

    func focusWindow(windowID: CGWindowID, pid: pid_t, sameAppHandoff: Bool) async {
        await withHandlesAsync("Focus for window \(windowID)") { live throws(WindowServerError) in
            try await FrameWriter.focusWindow(
                windowID: windowID,
                pid: pid,
                accessor: live.accessor,
                sameAppHandoff: sameAppHandoff,
            )
        }
    }

    func warpCursor(to point: CGPoint) {
        withHandles("Cursor warp") { live throws(WindowServerError) in
            try live.cursor.warp(to: point)
        }
    }

    func setWindowAlpha(windowID: CGWindowID, alpha: Float) {
        withHandles("Set alpha for window \(windowID)") { live throws(WindowServerError) in
            try live.connection.setWindowAlpha(windowID, alpha: alpha)
        }
    }

    func setWindowTransform(windowID: CGWindowID, transform: CGAffineTransform) {
        withHandles("Set transform for window \(windowID)") { live throws(WindowServerError) in
            try live.connection.setWindowTransform(windowID, transform: transform)
        }
    }

    func performSystemCommand(windowID: CGWindowID, pid: pid_t, command: SystemWindowCommand) {
        switch command {
            case .hide:
                _ = NSRunningApplication(processIdentifier: pid)?.hide()
            case .quit:
                _ = NSRunningApplication(processIdentifier: pid)?.terminate()
            case .fullscreen:
                invokeSystemMenu(.enterFullScreen, command: command, windowID: windowID, pid: pid)
            case .minimize:
                invokeSystemMenu(.minimize, command: command, windowID: windowID, pid: pid)
            case .minimizeOthers:
                invokeSystemMenu(.minimizeAll, command: command, windowID: windowID, pid: pid)
            case .close:
                invokeSystemMenu(.close, command: command, windowID: windowID, pid: pid)
        }
    }

    func parkWindow(
        windowID: CGWindowID,
        pid: pid_t,
        originalFrame: CGRect,
        displayBounds: CGRect,
        currentSpaceID: SpaceID?,
    ) async {
        await withHandlesAsync("Park for window \(windowID)") { live throws(WindowServerError) in
            let parked = try live.parkRegistry.park(
                windowID: windowID,
                originalFrame: originalFrame,
                displayBounds: displayBounds,
                currentSpaceID: currentSpaceID,
            )
            if case .offscreenCorner(let origin) = parked.destination {
                let targetFrame = CGRect(origin: origin, size: originalFrame.size)
                await writeFrames([FrameWriteRequest(windowID: windowID, pid: pid, targetFrame: targetFrame, lane: .park)])
            }
        }
    }

    func unparkWindow(windowID: CGWindowID, pid: pid_t, targetSpaceID: SpaceID?) async {
        await withHandlesAsync("Unpark for window \(windowID)") { live throws(WindowServerError) in
            if let restored = try live.parkRegistry.unpark(windowID: windowID, targetSpaceID: targetSpaceID),
                restored.parkedFrame != nil
            {
                await writeFrames([FrameWriteRequest(windowID: windowID, pid: pid, targetFrame: restored.originalFrame, lane: .ordinary)])
            }
        }
    }

    func switchNativeSpace(_ target: NativeSpaceTarget) {
        withHandles("Native space switch for \(target)") { live throws(WindowServerError) in
            try live.spaceSwitcher.switchToNativeSpace(target)
        }
    }

    func syncWindowNotifications(_ windowIDs: [CGWindowID]) {
        guard let live = resolveHandles() else { return }
        live.connection.setObservedWindows(windowIDs)
    }

    private func invokeSystemMenu(_ action: SystemTilingAction, command: SystemWindowCommand, windowID: CGWindowID, pid: pid_t) {
        withHandles("System window command \(command.rawValue) for window \(windowID)") { live throws(WindowServerError) in
            try FrameWriter.invokeSystemTilingMenu(
                action,
                windowID: windowID,
                pid: pid,
                accessor: live.accessor,
            )
        }
    }

    private func withHandles(_ context: String, _ work: (Handles) throws(WindowServerError) -> Void) {
        guard let live = resolveHandles() else { return }
        do throws(WindowServerError) {
            try work(live)
        } catch {
            logger.error("\(context) failed: \(error)")
        }
    }

    private func withHandlesAsync(_ context: String, _ work: (Handles) async throws(WindowServerError) -> Void) async {
        guard let live = resolveHandles() else { return }
        do throws(WindowServerError) {
            try await work(live)
        } catch {
            logger.error("\(context) failed: \(error)")
        }
    }

    private func resolveHandles() -> Handles? {
        if let existing = handles.withLock({ current in current }) {
            return existing
        }
        do throws(WindowServerError) {
            let connection = try ServerConnection()
            let parkRegistry = UnmanagedSpaceRegistry(connection: connection, journalPath: spacesJournalPath)
            do throws(WindowServerError) {
                _ = try parkRegistry.recoverPendingJournal()
            } catch {
                logger.error("Failed to recover pending spaces journal: \(error)")
            }
            let spaceSwitcher = SpaceSwitcher(connection: connection)
            let cursor = CursorController(connection: connection)
            let accessor = AXWindowAccess.live(connectionID: connection.sharedConnectionID)
            let batchWriter = FrameBatchWriter(accessor: accessor)
            let created = Handles(
                connection: connection,
                parkRegistry: parkRegistry,
                spaceSwitcher: spaceSwitcher,
                cursor: cursor,
                accessor: accessor,
                batchWriter: batchWriter,
            )
            return handles.withLock { current in
                if let winner = current { return winner }
                current = created
                return created
            }
        } catch {
            logger.error("Failed to open WindowServer connection: \(error)")
            return nil
        }
    }
}

private enum LiveLaunchBridge {
    static func launch(_ target: WorkspaceLaunchTarget, fallbackBundleID: String, logger: Logger) async {
        switch target {
            case .appBundle(let bundleID):
                await launchBundle(bundleID.isEmpty ? fallbackBundleID : bundleID, documents: [], arguments: [], logger: logger)
            case .file(let path):
                let fileURL = URL(filePath: path)
                if fallbackBundleID.isEmpty {
                    await MainActor.run {
                        _ = NSWorkspace.shared.open(fileURL)
                    }
                } else {
                    await launchBundle(fallbackBundleID, documents: [fileURL], arguments: [], logger: logger)
                }
            case .url(let urlString):
                guard let url = URL(string: urlString) else { return }
                await MainActor.run {
                    _ = NSWorkspace.shared.open(url)
                }
            case .executable(let path, let arguments):
                await launchExecutable(at: path, arguments: arguments, logger: logger)
        }
    }

    private static func launchExecutable(at path: String, arguments: [String], logger: Logger) async {
        let executableURL = URL(filePath: path)
        guard executableURL.pathExtension.lowercased() != "app" else {
            await openApplicationBundle(at: executableURL, documents: [], arguments: arguments, label: path, logger: logger)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.activates = false
        do {
            _ = try await NSWorkspace.shared.openApplication(at: executableURL, configuration: configuration)
        } catch {
            logger.error("Failed to launch executable \(path): \(error)")
        }
    }

    private static func launchBundle(_ bundleID: String, documents: [URL], arguments: [String], logger: Logger) async {
        guard !bundleID.isEmpty, let bundleURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            logger.error("Application bundle \(bundleID) not found")
            return
        }
        await openApplicationBundle(at: bundleURL, documents: documents, arguments: arguments, label: bundleID, logger: logger)
    }

    private static func openApplicationBundle(
        at bundleURL: URL,
        documents: [URL],
        arguments: [String],
        label: String,
        logger: Logger,
    ) async {
        do throws(ApplicationError) {
            let installation = try Installation(at: bundleURL)
            _ = try await ApplicationLaunch.open(
                installation,
                documents: documents,
                options: ApplicationLaunch.Options(arguments: arguments),
            )
        } catch {
            logger.error("Failed to launch \(label): \(error)")
        }
    }
}

private struct FlashToastContent: View {
    let title: String
    let subtitle: String?

    var body: some View {
        VStack(alignment: .center, spacing: 2) {
            Text(title)
                .font(.headline)
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }
}

@MainActor
@Observable
private final class ZoneEditorBox {
    var model: ZoneEditorModel

    init(model: ZoneEditorModel) {
        self.model = model
    }
}

private struct ZoneEditorPanelContent: View {
    let box: ZoneEditorBox

    var body: some View {
        @Bindable var bindable = box
        ZoneLayoutEditorView(model: $bindable.model)
    }
}

@MainActor
private final class LiveHUDBridge {
    private let clock: any Clock<Duration>
    private lazy var radialController = RadialMenuOverlayController()
    private lazy var zonePreviewController = ZonePreviewOverlayController()
    private lazy var focusBorderController = FocusBorderOverlayController()
    private lazy var stripPeekController = StripEdgePeekController<CGWindowID>()
    private var stripPeekPanel: SurfacePanel<StripEdgePeekOverlayView<CGWindowID>>?
    private lazy var switcherController = SwitcherPanelController<CGWindowID>()
    private var switcherPanel: SurfacePanel<SwitcherPanelView<CGWindowID>>?
    private var zoneEditorBox: ZoneEditorBox?
    private var zoneEditorPanel: SurfacePanel<ZoneEditorPanelContent>?
    private var flashPanel: SurfacePanel<FlashToastContent>?
    private var flashDismissTask: Task<Void, Never>?

    nonisolated init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    func presentRadialMenu(
        state: RadialState,
        pointer: CGPoint,
        displayBounds: CGRect,
        isCenterSelected: Bool,
    ) {
        radialController.show(
            state: state,
            pointer: pointer,
            displayBounds: displayBounds,
            isCenterSelected: isCenterSelected,
        )
    }

    func hideRadialMenu() {
        radialController.hide()
    }

    func presentZonePreview(snapshot: ZonePreviewSnapshot, cursor: CGPoint?) {
        let localZones = snapshot.zoneRects.map { rect in
            rect.offsetBy(dx: -snapshot.canvasBounds.minX, dy: -snapshot.canvasBounds.minY)
        }
        let model = CanvasZoneModel(referenceSize: snapshot.canvasBounds.size, zones: localZones)
        let layout = ZoneLayout(name: "Preview", kind: .canvas(model), showSpacing: false, spacing: 0)
        zonePreviewController.presentZones(
            layout: layout,
            displayBounds: snapshot.canvasBounds,
            displayID: snapshot.displayID,
            activeIndices: snapshot.activeIndices,
            spannedIndices: snapshot.spannedIndices,
            guide: snapshot.guide,
            cursorLocation: cursor,
        )
    }

    func hideZonePreview() {
        zonePreviewController.dismiss()
    }

    func presentFocusBorder(_ target: FocusBorderTarget) {
        focusBorderController.show(target: target)
    }

    func hideFocusBorder() {
        focusBorderController.hide()
    }

    func presentStripEdgePeeks(
        workspace: StripWorkspace<CGWindowID>,
        displayBounds: CGRect,
        otherDisplayBounds: [CGRect],
        gap: Double,
    ) {
        stripPeekController.workspace = workspace
        stripPeekController.displayFrame = displayBounds
        stripPeekController.otherDisplayFrames = otherDisplayBounds
        stripPeekController.gap = gap
        let panel = stripPeekPanel ?? stripPeekController.makeSurfacePanel()
        stripPeekPanel = panel
        if stripPeekController.indicators.isEmpty {
            panel.dismiss(animated: false)
        } else {
            panel.show(at: .frame(displayBounds), size: displayBounds.size)
        }
    }

    func hideStripEdgePeeks() {
        stripPeekPanel?.dismiss(animated: false)
    }

    func presentSwitcher(_ state: SwitcherState<CGWindowID>) {
        if let existingIndex = switcherController.profiles.firstIndex(where: { profile in profile.slot == state.profile.slot }) {
            switcherController.profiles[existingIndex] = state.profile
        } else {
            switcherController.profiles.append(state.profile)
        }
        switcherController.activeSlot = state.profile.slot
        switcherController.query = state.query
        switcherController.update(candidates: state.items)
        if let selected = state.selectedCandidate {
            switcherController.selectCandidate(selected.id)
        }
        let panel = switcherPanel ?? switcherController.makeSurfacePanel()
        switcherPanel = panel
        panel.show(at: .center())
    }

    func hideSwitcher() {
        switcherPanel?.dismiss(animated: false)
    }

    func presentZoneEditor(_ editState: ZoneEditState) {
        let baseModel = ZoneEditorModel(layout: editState.layout, referenceSize: editState.displayBounds.size)
        let editorModel = editState.selectedZoneIndices.sorted().reduce(baseModel) { model, index in
            model.togglingZoneSelection(index)
        }
        let box = zoneEditorBox ?? ZoneEditorBox(model: editorModel)
        box.model = editorModel
        zoneEditorBox = box
        let panel =
            zoneEditorPanel
            ?? SurfacePanel(archetype: .launcher) {
                ZoneEditorPanelContent(box: box)
            }
        zoneEditorPanel = panel
        panel.show(at: .center(displayID: editState.displayID))
    }

    func hideZoneEditor() {
        zoneEditorPanel?.dismiss(animated: false)
    }

    func presentFlashToast(
        title: String,
        subtitle: String?,
        displayID: DisplayID?,
        duration: Duration,
    ) {
        flashDismissTask?.cancel()
        let content = FlashToastContent(title: title, subtitle: subtitle)
        let panel =
            flashPanel
            ?? SurfacePanel(archetype: .hud) {
                content
            }
        flashPanel = panel
        panel.updateContent(content)
        panel.show(at: .screenEdge(edge: .top, displayID: displayID))
        guard duration > .zero else { return }
        let activeClock = clock
        flashDismissTask = Task { @MainActor [weak self] in
            do {
                try await activeClock.sleep(for: duration)
            } catch {
                return
            }
            self?.flashPanel?.dismiss(animated: true)
        }
    }
}
