internal import Algorithms
internal import AppIntents
internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Desktop
public import Errors
internal import Foundation
public import KeyLayout
public import Logging
internal import Privacy
internal import os
public import ServiceLifecycle
public import System
public import Tagged
public import WindowLayout
public import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let ownPID = ProcessInfo.processInfo.processIdentifier

// --- [MODELS] --------------------------------------------------------------------------

public struct CommandExecutionSummary: Equatable, Codable, Sendable {
    public let command: WindowCommand
    public let effectCount: Int
    public let focusedWindowID: WindowSnapshot.ID?
}

public struct WindowControllerPolicy: Sendable {
    public static let `default` = Self()

    public var eventTap = EventTapPolicy.default
    public var multitouch = MultitouchPolicy.default
    public var windows = WindowFilterPolicy(excludedTags: [], minimumAlpha: .zero)
    public var hyperKey: HyperKeyPolicy?
    public var symbolicHotKeys: Set<UInt32> = []
    public var glassVariant: Int?
    public var lockScreenLevel: Int32?
    var focusBorder = FocusBorderConfiguration()
}

public struct WindowSettings: Codable, Equatable, Sendable {
    public static let `default` = Self()

    public var policy = DesktopPolicy.standard
    public var bindings = BindingStore<SystemShortcut>()
    public var rules = RuleMatcher()
    public var zones = ZoneStore()
}

public struct DesktopSnapshot: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case idle, radial, dragging, switcher, zoneEditing, swiping }

    public let displays: [DisplayFrame]
    public let activeDisplayID: DisplayFrame.ID?
    public let activeSpaceID: Tagged<Space, UInt64>?
    public let windows: [WindowSnapshot]
    public let focusedWindowID: WindowSnapshot.ID?
    public let zones: ZoneStore
    public let stashed: [StashEntry<WindowSnapshot.ID>]
    public let workspaceLayouts: [WorkspaceLayoutSnapshot]
    public let activeVirtualWorkspace: Tagged<VirtualWorkspace, Int>
    public let mode: Mode
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor WindowController: Service {
    // --- [PROPERTIES]

    private(set) var state: DesktopState {
        didSet {
            latest.withLock { [state] current in current = state }
            let previous = exchange(&published, with: snapshot)
            _ = (previous == published ? nil : published).map(changes.yield)
        }
    }
    private let stateDirectory: FilePath?
    private let inputPolicy: WindowControllerPolicy
    private let layoutPersistence: LayoutPersistence?
    private let effects: (@Sendable (DesktopEffect) async -> Void)?
    private let clock: any Clock<Duration>
    private let logger: Logging.Logger
    private let hud: HUDPresenter
    private let feedback: Broadcast<DesktopEvent>
    private let latest: OSAllocatedUnfairLock<DesktopState>
    private let changes = Broadcast<DesktopSnapshot>()
    private var published: DesktopSnapshot?
    private var session: WindowServerSession?
    private var registrar: Task<HotkeyRegistrar, Never>?
    private var reveals: [WindowSnapshot.ID: Task<Void, Never>] = [:]

    // --- [INITIALIZATION]

    public init(stateDirectory: FilePath? = nil, settings: WindowSettings = .default, input: WindowControllerPolicy = .default, logger: Logging.Logger = Logging.Logger(label: "WindowControl")) {
        self.init(stateDirectory: stateDirectory, initialState: DesktopState(settings), inputPolicy: input, logger: logger)
    }

    init(
        stateDirectory: FilePath? = nil, initialState: DesktopState = DesktopState(), inputPolicy: WindowControllerPolicy = .default, layoutPersistence: LayoutPersistence? = nil,
        effects: (@Sendable (DesktopEffect) async -> Void)? = nil, clock: any Clock<Duration> = ContinuousClock(), logger: Logging.Logger = Logging.Logger(label: "WindowControl")
    ) {
        let feedback = Broadcast<DesktopEvent>()
        state = initialState
        self.stateDirectory = stateDirectory
        self.inputPolicy = inputPolicy
        self.layoutPersistence = layoutPersistence ?? stateDirectory.map { directory in LayoutPersistence.file(directory: directory.appending("layouts")) }
        self.effects = effects
        self.clock = clock
        self.logger = logger
        self.feedback = feedback
        hud = HUDPresenter(clock: clock, focusBorder: inputPolicy.focusBorder, glassVariant: inputPolicy.glassVariant, lockScreenLevel: inputPolicy.lockScreenLevel, send: feedback.yield)
        latest = OSAllocatedUnfairLock(initialState: initialState)
    }

    // --- [LIFECYCLE]

    public func run() async throws(DomainError<ControlReason>) {
        let inputs = Broadcast<InputEvent>()
        let journal = stateDirectory.map { directory in directory.appending("hotkeys-journal.json") }
        let claimed: Task<HotkeyRegistrar, Never> =
            switch registrar {
            case nil: Task { @MainActor in HotkeyRegistrar(broadcast: inputs, journal: journal) }
            case _?: throw DomainError(subject: "window controller", reason: .alreadyRunning)
            }
        registrar = claimed
        defer { registrar = nil }
        unsafe AppDependencyManager.shared.add(dependency: self)
        await Permission.request([.accessibility, .listenEvent, .screenCapture]).forEach { missing in logger.warning("\(missing)") }
        let saved = try await layoutPersistence?.loadAll()
        state.workspaceLayouts.merge((saved ?? []).keyed(by: \.id)) { _, loaded in loaded }
        let session = try liveSession()
        let tap = EventTapRouter(
            broadcast: inputs, policy: inputPolicy.eventTap,
            environment: { [latest, windows = inputPolicy.windows] (cursor: CGPoint) -> DragEnvironmentSnapshot in
                let current = latest.withLock { state in state }
                let dropZones: DragEnvironmentSnapshot.DropPrecedence? =
                    switch current.display(containing: cursor).flatMap({ display in current.activeSpaceByDisplay[display.uuid] }).map(current.layoutMode(for:)) {
                    case .bsp, .dwindle, .containers: .preferred
                    case .float, .strip, nil: nil
                    }
                let zones = current.displays.compactMap { display in current.zones.layout(for: current.surfaceKey(for: display)).map { layout in (display.id, layout) } }
                return DragEnvironmentSnapshot(
                    displays: current.displays, zonesByDisplay: Dictionary(uniqueKeysWithValues: zones),
                    windows: session.connection.windows(matching: windows).filter { window in window.ownerPID != ownPID && window.tags.isDisjoint(with: [.minimized, .hidden]) && window.alpha > .zero
                    }, dropZones: dropZones, missionControlActive: session.connection.isMissionControlActive)
            }, isModalLayerActive: { [latest] in latest.withLock { state in state.interactionMode.isModal } }, clock: clock)
        let multitouch = MultitouchRecognizer(connection: session.connection, policy: inputPolicy.multitouch, broadcast: inputs)
        let hotkeys = await claimed.value
        let local = merge(inputs.stream().map(DesktopEvent.input), feedback.stream())
        let displays = DisplayTopology.changes(on: session.connection).map { (snapshot: DisplayTopology) -> DesktopEvent in
            .displaysChanged(
                displays: snapshot.workAreas.map(\.displayFrame), activeDisplayID: snapshot.activeDisplayID.map(DisplayFrame.ID.init(rawValue:)),
                spacesByDisplay: snapshot.spacesByDisplay.mapValues(Tagged<Space, UInt64>.init(rawValue:)))
        }
        let (desired, symbolicHotKeys, hyperKey) = (state.bindings.hotKeys, inputPolicy.symbolicHotKeys, inputPolicy.hyperKey)
        let started = await Result { () async throws(DomainError<ControlReason>) -> AsyncThrowingStream<WindowServerEvent, any Error> in
            try await DomainError<ControlReason>.catching {
                let server = try session.connection.notifications(for: Set(WindowServerNotification.allCases))
                try await hotkeys.restoreSymbolicHotKeys()
                try await hotkeys.takeOverSymbolicHotKeys(symbolicHotKeys)
                try await hotkeys.remap(hyperKey)
                try await hotkeys.reconcile(desired)
                try tap.start()
                do throws(DomainError<DesktopInputReason>) { try multitouch.start() } catch  where error.reason == .multitouchUnavailable { logger.info("No multitouch devices available: \(error)") }
                return server
            }
        }
        let failure: DomainError<ControlReason>? =
            switch started {
            case .failure(let error): error
            case .success(let server):
                await withDiscardingTaskGroup { group in
                    group.addTask { [clock, logger, interval = inputPolicy.multitouch.deviceRefreshInterval] in
                        await clock.ticks(every: interval, limit: interval > .zero ? .max : 0) {
                            do throws(DomainError<DesktopInputReason>) { try multitouch.start() } catch  where error.reason == .multitouchUnavailable {} catch {
                                logger.error("Multitouch device refresh failed: \(error)")
                            }
                        }
                    }
                    defer { group.cancelAll() }
                    let events = merge(server.map(DesktopEvent.windowServer), displays, local).cancelOnGracefulShutdown()
                    return switch await Result(catching: { () async throws in try await events.reduce(into: ()) { _, event in await receive(event, from: session, tap: tap) } }) {
                    case .success: nil
                    case .failure(let error): DomainError<ControlReason>(subject: "desktop event stream", error)
                    }
                }
            }
        tap.stop()
        multitouch.stop()
        await hotkeys.unregisterAll()
        let outcomes = await withTaskCancellationShield { () async -> [Result<Void, DomainError<ControlReason>>] in
            _ = await shutdown()
            return [
                await Result { () async throws(DomainError<ControlReason>) in _ = try await DomainError<ControlReason>.catching { try await hotkeys.restoreSymbolicHotKeys() } },
                Result { () throws(DomainError<ControlReason>) in try DomainError<ControlReason>.catching { try session.parkRegistry.shutdown() } }
            ]
        }
        try (outcomes + [failure.map(Result.failure) ?? .success(())]).reduce(Result<Void, DomainError<ControlReason>>.success(())) { outcome, next in outcome.flatMap { next } }.get()
    }

    private func receive(_ event: DesktopEvent, from session: WindowServerSession, tap: EventTapRouter) async {
        switch event {
        case .displaysChanged:
            _ = await dispatch(event)
            await dispatch(contentsOf: observations(in: session))
            tap.drag(.refresh)
        case .windowServer(.missionControlChanged(active: true)):
            tap.drag(.cancel)
            _ = await dispatch(event)
        case .windowServer(let change):
            let observed: [DesktopEvent] =
                switch change {
                case .windowCreated(let id), .windowShown(let id), .windowMoved(let id), .windowResized(let id), .windowTitleChanged(let id), .windowAddedToSpace(_, let id),
                    .windowRemovedFromSpace(_, let id):
                    session.connection.window(id: id).flatMap { record in observation(of: record) }.map { observed in [observed] } ?? []
                case .windowReordered, .frontmostApplicationChanged: observations(in: session)
                case .windowDestroyed, .windowHidden, .missionControlChanged, .activeSpaceChanged, .applicationUnresponsive, .applicationResponsive, .secureInputChanged: []
                }
            await dispatch(contentsOf: observed + [event])
        case .input(.trackpadGesture(let gesture)) where gesture.phase != .cancelled && state.claims(gesture.kind):
            tap.recordAppGesture(at: gesture.timestamp)
            _ = await dispatch(event)
        default: _ = await dispatch(event)
        }
    }

    // --- [OBSERVATION]

    public var snapshot: DesktopSnapshot {
        let mode: DesktopSnapshot.Mode =
            switch state.interactionMode {
            case .idle: .idle
            case .radial: .radial
            case .dragging: .dragging
            case .switcher: .switcher
            case .zoneEditing: .zoneEditing
            case .swiping: .swiping
            }
        return DesktopSnapshot(
            displays: state.displays, activeDisplayID: state.activeDisplayID, activeSpaceID: state.activeSpaceID, windows: state.orderedWindows, focusedWindowID: state.focusedWindowID,
            zones: state.zones, stashed: state.stash.entries.values.sorted { lhs, rhs in lhs.windowID < rhs.windowID },
            workspaceLayouts: state.workspaceLayouts.values.sorted { lhs, rhs in lhs.name < rhs.name }, activeVirtualWorkspace: state.activeVirtualWorkspace, mode: mode)
    }

    public func snapshots() -> AsyncStream<DesktopSnapshot> { changes.stream(initial: [snapshot], bufferingPolicy: .bufferingNewest(1)) }

    private func observations(in session: WindowServerSession) -> [DesktopEvent] {
        let records = session.connection.windows(matching: inputPolicy.windows).filter { record in record.ownerPID != ownPID }
        let spaces = Set(state.activeSpaceByDisplay.values.map(\.rawValue))
        let focused = records.first { record in record.tags.isDisjoint(with: [.minimized, .hidden]) && (record.spaceIDs.isEmpty || !spaces.isDisjoint(with: record.spaceIDs)) }
        return records.enumerated().compactMap { rank, record in observation(of: record, rank: rank) } + [.focusObserved(focused.map { record in WindowSnapshot.ID(rawValue: record.id) })]
    }

    private func observation(of record: WindowRecord, rank: Int? = nil) -> DesktopEvent? {
        let managed = record.ownerPID != ownPID && inputPolicy.windows.matches(record)
        let display = managed ? DisplayFrame.greatestOverlap(for: record.bounds, in: state.displays) ?? state.activeDisplay : nil
        return display.map { (display: DisplayFrame) -> DesktopEvent in
            let id = WindowSnapshot.ID(rawValue: record.id)
            let prior = state.windows[id]
            let application = NSRunningApplication(processIdentifier: record.ownerPID)
            let spaceID = record.spaceIDs.first.map(Tagged<Space, UInt64>.init(rawValue:)) ?? prior?.spaceID ?? state.activeSpaceByDisplay[display.uuid] ?? 0
            return .windowObserved(
                WindowSnapshot(
                    id: id, pid: record.ownerPID, bundleID: application?.bundleIdentifier ?? prior?.bundleID ?? "", appName: application?.localizedName ?? prior?.appName ?? "",
                    title: record.title ?? prior?.title ?? "", frame: record.bounds, displayID: display.id, spaceID: spaceID, role: prior?.role, subrole: prior?.subrole,
                    cornerRadii: record.resolvedCornerRadii, isMinimized: record.tags.contains(.minimized), isHidden: record.tags.contains(.hidden) || application?.isHidden == true,
                    isFullscreen: record.tags.contains(.fullscreen), isSticky: record.tags.contains(.sticky), opacity: record.alpha, mruRank: rank ?? prior?.mruRank ?? state.nextMRURank,
                    creationRank: prior?.creationRank ?? state.nextCreationRank, tabGroupID: prior?.tabGroupID))
        }
    }

    // --- [DISPATCH]

    @discardableResult func dispatch(_ event: DesktopEvent) async -> [DesktopEffect] {
        let effects = state.reduce(event)
        await effects.async.reduce(into: ()) { _, effect in await perform(effect) }
        return effects
    }

    private func dispatch(contentsOf events: [DesktopEvent]) async { await events.async.reduce(into: ()) { _, event in _ = await dispatch(event) } }

    public func execute(_ command: WindowCommand, target: WindowTarget = .focused, shiftHeld: Bool = false) async throws(DomainError<ControlReason>) -> CommandExecutionSummary {
        let effects: [DesktopEffect] =
            switch (state.resolveWindow(for: target), command.requiresTargetWindow(shiftHeld: shiftHeld)) {
            case (nil, true): throw DomainError(subject: "window target", reason: .windowNotFound)
            case (_?, _), (nil, false): await dispatch(.execute(command: command, target: target, shiftHeld: shiftHeld))
            }
        return CommandExecutionSummary(command: command, effectCount: effects.count, focusedWindowID: state.focusedWindowID)
    }

    func applyWorkspaceLayout(named name: String) async throws(DomainError<ControlReason>) -> [DesktopEffect] {
        switch state.workspaceLayouts.values.first(where: { layout in layout.name.caseInsensitiveCompare(name) == .orderedSame }) {
        case let layout?: await dispatch(.workspaceLayoutApply(id: layout.id))
        case nil: throw DomainError(subject: name, reason: .layoutNotFound(name))
        }
    }

    public func update(_ edit: @Sendable (inout WindowSettings) -> Void) async throws(DomainError<ControlReason>) {
        var next = state.settings
        edit(&next)
        let desired = next.bindings.hotKeys
        _ = try await DomainError<ControlReason>.catching { try await registrar?.value.reconcile(desired) }
        state.settings = next
    }

    @discardableResult func shutdown() async -> [DesktopEffect] {
        exchange(&reveals, with: [:]).values.forEach { reveal in reveal.cancel() }
        return await dispatch(.shutdown)
    }

    // --- [EFFECTS]

    private func perform(_ effect: DesktopEffect) async {
        do throws(DomainError<ControlReason>) {
            switch (effect, effects) {
            case (.persistWorkspaceLayout(let layout), _): try await layoutPersistence?.save(layout)
            case (.deleteWorkspaceLayout(let id), _): try await layoutPersistence?.delete(id)
            case (.scheduleStashReveal(let windowID, let delay), _):
                reveals.updateValue(Task { [weak self, clock] in await clock.ticks(every: delay, limit: 1) { _ = await self?.dispatch(.stashRevealDue(windowID: windowID)) } }, forKey: windowID)?
                    .cancel()
            case (.cancelStashReveal(let windowID), _): reveals.removeValue(forKey: windowID)?.cancel()
            case (_, let injected?): await injected(effect)
            case (_, nil): try await liveSession().perform(effect, policy: state.policy)
            }
        } catch { logger.error("Desktop effect failed: \(error)") }
    }

    private func liveSession() throws(DomainError<ControlReason>) -> WindowServerSession {
        let live: WindowServerSession =
            switch session {
            case let open?: open
            case nil: try DomainError<ControlReason>.catching { try WindowServerSession(stateDirectory: stateDirectory, hud: hud, clock: clock) }
            }
        session = live
        return live
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DesktopState {
    fileprivate init(_ settings: WindowSettings) {
        self.init()
        self.settings = settings
    }

    fileprivate var settings: WindowSettings {
        get { WindowSettings(policy: policy, bindings: bindings, rules: rules, zones: zones) }
        set {
            (policy, bindings, rules, zones) = (newValue.policy, newValue.bindings, newValue.rules, newValue.zones)
            policy.clamp()
        }
    }

    fileprivate func claims(_ gesture: TrackpadGestureEvent.Kind) -> Bool {
        switch interactionMode {
        case .radial, .swiping: true
        case .idle: gesture.binding.flatMap { binding in policy.gestureBindings[binding] } != nil
        case .dragging, .switcher, .zoneEditing: false
        }
    }
}

extension BindingStore<SystemShortcut> { fileprivate var hotKeys: [HotKeyBinding] { bindings.map { link in HotKeyBinding(id: link.id, shortcut: link.trigger) } } }

extension Clock where Duration == Swift.Duration {
    fileprivate func ticks(every interval: Duration, limit: Int, _ tick: () async -> Void) async {
        await AsyncTimerSequence(interval: interval, clock: self).prefix(limit).reduce(into: ()) { _, _ in await tick() }
    }
}
