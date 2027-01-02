internal import AppIntents
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import IdentifiedCollections
internal import Keyboard
internal import Logging
internal import MacOSSPI
internal import OrderedCollections
internal import Pointer
internal import Privacy
internal import ServiceLifecycle
internal import System
internal import Tagged
internal import Trackpad
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct DesktopInputs {
    @MainActor final class Console {
        enum Interruption: Hashable, Sendable {
            case sleep
            case inactiveSession
        }

        private var interruptions: Set<Interruption> = []
        private var suspended = false
        private var availability: LoginSession.Availability?

        nonisolated init() {}

        var available: Bool { availability == .available }
        var secured: Bool { !available || CGEventSource.isSecureInputEnabled }

        func setSuspended(_ suspended: Bool, for hotkeys: HotkeyRegistrar?) -> [SystemShortcut: GlobalHotKey.Availability] {
            self.suspended = suspended
            hotkeys?.setSuspended(suspended || !available)
            return hotkeys?.registrationAvailability ?? [:]
        }

        func begin(_ interruption: Interruption, _ router: EventTapRouter?, hotkeys: HotkeyRegistrar?) {
            interruptions.insert(interruption)
            revoke(router, hotkeys: hotkeys)
        }

        func end(_ interruption: Interruption) { interruptions.remove(interruption) }

        func revoke(_ router: EventTapRouter?, hotkeys: HotkeyRegistrar?) {
            availability = nil
            router?.setCondition(.onConsole, isMet: false)
            hotkeys?.setSuspended(true)
        }

        func refresh(_ router: EventTapRouter, hotkeys: HotkeyRegistrar, logger: Logging.Logger, stop: Deferred<WindowController.Shutdown, Never>) -> Bool {
            let reading = Result { () throws(DesktopError) -> LoginSession.Availability in interruptions.isEmpty ? try LoginSession.currentAvailability() : .notOnConsole }
            logger.log(level: reading.failure == nil ? .trace : .warning, "Read the login session", error: reading.failure)
            let next = reading.success ?? .notOnConsole
            switch next {
            case _ where stop.isResolved || Task.isCancelled || availability == next: return false
            case .available:
                router.update { $0.secureInputActive = true }
                router.setCondition(.onConsole, isMet: true)
                hotkeys.setSuspended(suspended)
            case .displayAsleep, .notOnConsole, .screenLocked: revoke(router, hotkeys: hotkeys)
            }
            availability = next
            return true
        }
    }

    fileprivate struct Devices {
        let tap: EventTapRouter
        let multitouch: MultitouchRecognizer
        let keyboards: DeviceWatch
        var isInstalled = false
    }

    var registrar: HotkeyRegistrar?
    fileprivate var devices: Devices?
    fileprivate var installed: Devices? { devices.flatMap { devices in devices.isInstalled ? devices : nil } }
    var tap: EventTapRouter? { devices?.tap }
    var multitouch: MultitouchRecognizer? { devices?.multitouch }
    var layouts: [KeyboardLayout]? { didSet { shortcuts = nil } }
    private var shortcuts: (bindings: [SystemWindowCommand: KeyChord], resolved: OrderedDictionary<SystemShortcut, SystemWindowCommand>)?
    var registrations: [SystemShortcut: GlobalHotKey.Availability] = [:]
    var shortcutError: WindowControlError?
    var tapError: WindowControlError?
    fileprivate var trackpadError: WindowControlError?
    var drags = DragConfirmation()
    fileprivate let console = Console()
    fileprivate let recovery = Broadcast<Duration>()
    fileprivate var revision: UInt64 = 0

    fileprivate var needsBindings: Bool { shortcutError != nil || registrations.values.contains(.cancelled) }
    func availability(of shortcuts: BindingStore<SystemShortcut>) -> DesktopInputAvailability {
        let readings = [Permission.accessibility, .eventTap, .screenCapture].compactMap { permission in permission.preflight.map { status in (permission, status) } }
        return DesktopInputAvailability(
            acceptsHeldSwitcher: tap?.acceptsHeldInput == true, trackpadCount: multitouch?.activeDeviceCount ?? 0, shortcuts: shortcuts, registrations: registrations, shortcutError: shortcutError,
            eventTapError: tapError, trackpadError: trackpadError, permissions: Dictionary(uniqueKeysWithValues: readings))
    }

    mutating func project(_ state: DesktopState) {
        let configuration = state.settings.overlays.switcher
        let resolved = shortcuts.flatMap { cached in cached.bindings == configuration.shortcuts ? cached.resolved : nil } ?? configuration.shortcuts(on: layouts ?? [])
        shortcuts = (configuration.shortcuts, resolved)
        tap?.project(state, shortcuts: resolved)
    }

    mutating func refreshDevices(_ policy: MultitouchPolicy, retrying: Bool = false) -> WindowControlError? {
        let refreshed = retrying && trackpadError == nil ? nil : installed?.multitouch
        let failure = refreshed.flatMap { coordinator in WindowControlError.failure { () throws(WindowControlError) in try coordinator.configure(policy) } }
        trackpadError = refreshed == nil ? trackpadError : failure
        return failure
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowController {
    func observeDesktop() async throws(WindowControlError) {
        try requireOpen()
        unsafe AppDependencyManager.shared.add { [weak self, ready, stop] () async throws(any Error) -> WindowController in
            try await ready?.value()
            try WindowControlError.require(!stop.isResolved, .windowServer(.notOpen))
            return try WindowControlError.require(self, or: .windowServer(.notOpen))
        }
        let session = try await withDesktop { () async throws(WindowControlError) in try await liveSession() }
        let watch = try WindowControlError.catching { try WindowSubscription(session.connection.notifications(for: Set(WindowServerNotification.allCases))) }
        let (activeSpaces, trigger) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observer.windows = watch
        defer {
            observer.end(watch)
            trigger.finish()
        }
        let topology = try WindowControlError.catching { try DisplayTopology.changes(on: session.connection, including: activeSpaces) }
        let host = merge(await WindowServerSession.workspaceEvents(excluding: ownPID), KeyboardLayout.layoutChanges.map(DesktopEvent.keyboardLayoutChanged))
        let keyboards = await UserKeyMappings.discovery()
        defer { keyboards.cancel() }
        let trackpads = await MultitouchDevice.discovery()
        defer { trackpads.cancel() }
        let (keyboardWatch, trackpadWatch) = (DeviceWatch(keyboards), DeviceWatch(trackpads))
        let refresh: @Sendable () async -> DeviceRefreshPolicy = { await self.state.settings.input.deviceRefresh }
        try WindowControlError.require(current(watch: watch.id), .cancelled)
        let permissions = [Permission.accessibility, .eventTap].filter(requesting.contains)
        let denied = permissions.isEmpty ? [] : await Permission.request(permissions)
        denied.forEach { error in logger.warning("\(error)") }
        try WindowControlError.require(current(watch: watch.id), .cancelled)
        let events = Broadcast<InputEvent>()
        let hotkeys = await HotkeyRegistrar(broadcast: events, journal: stateDirectory.map(Self.systemOverrides), recovery: recovery, clock: clock)
        try WindowControlError.require(current(watch: watch.id), .cancelled)
        let capacity = state.settings.input.eventBufferCapacity
        let router = EventTapRouter(
            broadcast: events, policy: state.settings.input.eventTap, context: TapContext(secureInputActive: true, missionControlActive: state.isMissionControlActive, desktop: .init(state)),
            inputFilters: inputFilters, capacity: capacity, acceptsHeldKeys: { [weak hotkeys] in GlobalHotKey.acceptsInput && hotkeys?.acceptsInput == true }, clock: clock,
            raise: { [weak self] request async throws(WindowControlError) in try await self?.raise(request) ?? false })
        router.setCondition(.onConsole, isMet: false)
        router.setCondition(.accessible, isMet: false)
        let coordinator = MultitouchRecognizer(
            client: .live(capacity: capacity) { [weak self] origin in await self?.confirmsRegion(of: origin) == true }, watch: trackpadWatch, policy: state.settings.input.multitouch,
            broadcast: events, projection: router.desktop.projection, frames: contacts, observeContacts: observeContacts, capacity: capacity,
            sendersChanged: { [weak router] senders in router?.update { context in context.gestureSenders = senders } }, terminated: { [weak router] gesture in router?.recordAppGesture(gesture) })
        router.connect(coordinator)
        inputs.devices = DesktopInputs.Devices(tap: router, multitouch: coordinator, keyboards: keyboardWatch)
        let workspace = NSWorkspace.shared.notificationCenter
        let (refreshes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let console = inputs.console
        let observers = [
            workspace.addObserver(of: NSWorkspace.self, for: .willSleep) { [weak router, weak hotkeys] _ in
                console.begin(.sleep, router, hotkeys: hotkeys)
                signal.yield()
            },
            workspace.addObserver(of: NSWorkspace.self, for: .didWake) { _ in
                console.end(.sleep)
                signal.yield()
            },
            workspace.addObserver(of: NSWorkspace.self, for: .sessionDidResignActive) { [weak router, weak hotkeys] _ in
                console.begin(.inactiveSession, router, hotkeys: hotkeys)
                signal.yield()
            },
            workspace.addObserver(of: NSWorkspace.self, for: .sessionDidBecomeActive) { _ in
                console.end(.inactiveSession)
                signal.yield()
            }
        ]
        let buffered = events.stream(bufferingNewest: capacity) { event in DesktopEvent.input(event).coalescingKey }
        let controls = buffered.prefix { [stop] _ in !Task.isCancelled && !stop.isResolved }.desktopEvents(
            onDrop: { [weak router, logger] count in
                router?.interrupt()
                logger.warning("Missed \(count) desktop events. Cancelling the interrupted interaction.")
            }, mapping: DesktopEvent.input)
        let moves = router.pointerMoves.stream(bufferingPolicy: .bufferingNewest(1)).map(DesktopEvent.input)
        let local = merge(merge(controls, moves), feedback.stream(), host)
        let (native, notices) = AsyncStream<DesktopEvent>.makeStream()
        let socket = state.settings.socket
        let socketPath = socket.enabled ? stateDirectory?.appending("window-control.sock") : nil
        let failure = await withTaskGroup(of: WindowControlError?.self) { group in
            group.addTask { [stop] in
                await watch.retries.prefix { _ in !stop.isResolved && !Task.isCancelled }.forEach { _ in await self.retryWindowWatch(in: session, watch: watch.id) }
                return nil
            }
            group.addTask { [stop] in
                defer { notices.finish() }
                return await WindowControlError.failure { () async throws(WindowControlError) in
                    try await WindowControlError.catching {
                        try await watch.events.prefix { _ in !Task.isCancelled && !stop.isResolved }.forEach { change in
                            session.wallpaper.invalidate(for: change, on: session.connection)
                            await self.receiveInputCondition(change, watch: watch.id, refreshing: signal)
                            switch change {
                            case .activeSpaceChanged: trigger.yield()
                            case .window, .application, .frontmostApplicationChanged, .missionControlChanged, .secureInputChanged: notices.yield(.windowServer(change))
                            }
                        }
                    }
                }
            }
            group.addTask { [stop] in
                await WindowControlError.failure { () async throws(WindowControlError) in
                    try await self.installInputs(hotkeys, observing: trackpadWatch, watch: watch.id)
                    let events = merge(native, topology.map(DesktopEvent.init), local).coalesced(by: \.coalescingKey, limit: capacity).cancelOnGracefulShutdown()
                    await events.prefix { _ in !stop.isResolved && !Task.isCancelled }.forEach { event in await self.receive(event, from: session, watch: watch.id) }
                }
            }
            async let _: Void = follow("trackpads") { () async throws(any Error) in
                defer { coordinator.stop() }
                try await trackpadWatch.follow(clock: self.clock, policy: refresh, applying: { change in coordinator.devicesChanged(change) }, refreshing: { await self.refreshTrackpads() })
            }
            async let _: Void = follow("keyboards") { () async throws(any Error) in
                try await keyboardWatch.follow(clock: self.clock, policy: refresh, applying: { _ in await self.keyboardsChanged(for: hotkeys) }, refreshing: { await self.refreshKeyboards() })
            }
            async let _: Void = follow("the login session") { () async throws(any Error) in
                try await LoginSession.systemEvents().prefix { _ in !Task.isCancelled && !self.stop.isResolved }.forEach { _ in signal.yield() }
            }
            async let _: Void = monitorInputs(refreshingOn: refreshes)
            group.addTask { [logger, stop] in
                switch socketPath {
                case let path?:
                    return await WindowControlError.failure { () async throws(WindowControlError) in try await self.serve(at: path, socket, onDrop: { error in logger.warning("\(error)") }) }
                case nil:
                    _ = await stop.outcome()
                    return nil
                }
            }
            let first = await withTaskCancellationHandler {
                await group.next()
            } onCancel: { [stop] in
                stop.resolve(.ended)
                router.setCondition(.onConsole, isMet: false)
            }
            stop.resolve(.ended)
            stopInputs()
            group.cancelAll()
            observers.forEach(workspace.removeObserver)
            signal.finish()
            observer.end(watch)
            await console.revoke(router, hotkeys: hotkeys)
            var remaining: [WindowControlError?] = []
            while let error = await group.next() { remaining.append(error) }
            return WindowControlError([first.flatMap(\.self)] + remaining.filter { $0 != .cancelled })
        }
        await withTaskCancellationShield {
            await router.finish()
            await coordinator.finish()
        }
        try failure?.raise()
    }

    private func follow(_ subject: String, _ observation: @Sendable () async throws(any Error) -> Void) async {
        do { try await observation() } catch where Task.isCancelled { return } catch { logger.warning("Stopped observing \(subject)", error: error) }
    }

    // --- [INSTALLATION] ----------------------------------------------------------------

    func stopInputs() {
        let devices = inputs.devices.take()
        devices?.tap.stop()
        devices?.multitouch.stop()
        inputs.recovery.finish()
    }

    public func setShortcutsSuspended(_ suspended: Bool) async {
        await observe { () async throws(WindowControlError) in
            let registrations = await inputs.console.setSuspended(suspended, for: inputs.registrar)
            try requireOpen()
            inputs.registrations = registrations
            inputs.tap?.cancelSwitcher()
        }
    }

    func configureHotKeys(_ settings: WindowSettings, compensating: Bool = false) async throws(WindowControlError) -> BindingStore<SystemShortcut>? {
        switch inputs.registrar {
        case nil: return nil
        case let hotkeys?:
            let evidence = inputs.devices?.keyboards.evidence()
            let configure = { @MainActor [tap = inputs.tap, layouts = inputs.layouts, console = inputs.console, stop] () throws(WindowControlError) in
                try WindowControlError.checkCancellation()
                try WindowControlError.require(!stop.isResolved, .windowServer(.notOpen))
                let bindings = try hotkeys.configure(
                    bindings: settings.bindings, input: settings.input, eventTap: tap, layouts: layouts, onConsole: console.available, compensating: compensating,
                    whileCurrent: { !stop.isResolved && evidence?() != false })
                return (bindings, hotkeys.registrationAvailability)
            }
            do throws(WindowControlError) {
                let (bindings, registrations) = try await configure()
                try WindowControlError.require(!stop.isResolved && inputs.registrar === hotkeys, .windowServer(.notOpen))
                (inputs.shortcutError, inputs.registrations) = (nil, registrations)
                return bindings
            } catch {
                inputs.shortcutError = error
                throw error
            }
        }
    }

    private func installInputs(_ hotkeys: HotkeyRegistrar, observing trackpads: DeviceWatch, watch: UUID) async throws(WindowControlError) {
        await trackpads.caughtUp()
        await inputs.devices?.keyboards.caughtUp()
        let router = try WindowControlError.require(inputs.tap, or: .cancelled)
        let layouts = await KeyboardLayout.layouts()
        _ = await inputs.console.refresh(router, hotkeys: hotkeys, logger: logger, stop: stop)
        try await withDesktop { () async throws(WindowControlError) in
            try WindowControlError.require(current(watch: watch), .cancelled)
            (inputs.registrar, inputs.layouts) = (hotkeys, layouts)
            do throws(WindowControlError) {
                let bindings = try await configureHotKeys(state.settings)
                try WindowControlError.require(current(watch: watch), .cancelled)
                state.bindings = bindings ?? state.bindings
            } catch where !current(watch: watch) { throw .cancelled } catch {
                logger.warning("Desktop shortcuts unavailable", error: error)
                inputs.project(state)
            }
            inputs.devices?.isInstalled = true
        }
        await openEventTap()
        try WindowControlError.require(current(watch: watch), .cancelled)
        await refreshTrackpads()
    }

    // --- [EVENT_TAP] -------------------------------------------------------------------

    func configureEventTap() async -> WindowControlError? {
        inputs.recovery.yield(state.settings.input.eventTap.recoveryDelay)
        return await openEventTap()
    }

    @discardableResult private func openEventTap() async -> WindowControlError? {
        inputs.revision &+= 1
        let opening = (inputs.installed?.tap.id, inputs.revision)
        let secured = await inputs.console.secured
        let tap = opening == (inputs.installed?.tap.id, inputs.revision) && !stop.isResolved && !Task.isCancelled ? inputs.installed?.tap : nil
        let (previous, wasRunning) = (inputs.tapError, tap?.isRunning == true)
        let failure = tap.flatMap { tap in WindowControlError.failure { () throws(WindowControlError) in try tap.start(policy: state.settings.input.eventTap, secureInputActive: secured) } }
        let isCutOff = wasRunning && previous?[case: \.eventTapCutOff] != nil
        inputs.tapError = failure ?? (tap?.isRunning == true && !isCutOff ? nil : previous)
        logger.log(level: failure == nil ? .trace : .warning, "Opened the desktop event tap", error: failure)
        return failure
    }

    private func monitorInputs(refreshingOn changes: AsyncStream<Void>) async {
        let intervals = inputs.recovery.stream(initial: [state.settings.input.eventTap.recoveryDelay], bufferingPolicy: .bufferingNewest(1))
        let ticks = intervals.removeDuplicates().flatMapLatest { [clock] delay in AsyncTimerSequence(interval: delay, clock: clock) }
        let refreshes = chain(CollectionOfOne(()).async, merge(changes, ticks.map { _ in () }))
        await refreshes.prefix { [stop] _ in !stop.isResolved && !Task.isCancelled }.forEach { _ in await refreshInputs(Permission.accessibility.currentStatus()) }
    }

    private func refreshInputs(_ accessibility: Permission.Status) async {
        inputs.tap?.setCondition(.accessible, isMet: accessibility == .granted)
        switch (inputs.installed, inputs.registrar) {
        case (let devices?, let hotkeys?):
            let changed = await inputs.console.refresh(devices.tap, hotkeys: hotkeys, logger: logger, stop: stop)
            await openEventTap()
            await refreshKeyboards(changed || inputs.needsBindings)
            await GlobalHotKey.retryUnavailable()
            await refreshTrackpads(retrying: true)
        case (nil, _), (_, nil): return
        }
    }

    private func receiveInputCondition(_ change: WindowServerEvent, watch: UUID, refreshing signal: AsyncStream<Void>.Continuation) async {
        let isCurrent = current(watch: watch)
        switch change {
        case .secureInputChanged(true) where isCurrent:
            inputs.revision &+= 1
            inputs.tap?.update { context in context.secureInputActive = true }
        case .secureInputChanged(false) where isCurrent: signal.yield()
        case .missionControlChanged(let active) where isCurrent: inputs.tap?.update { context in context.missionControlActive = active }
        case .window(let id, .moved) where isCurrent: await hud.followBorder(of: id)
        case .secureInputChanged, .missionControlChanged, .window, .application, .frontmostApplicationChanged, .activeSpaceChanged: return
        }
    }

    private func raise(_ request: EventTapRouter.Raise) async throws(WindowControlError) -> Bool {
        try await withDesktop { () async throws(WindowControlError) -> Bool in
            let tap = inputs.tap
            let isPending: @Sendable () -> Bool = { [stop] in !stop.isResolved && !Task.isCancelled && tap?.focusAction(for: request) != nil }
            func frontmost() async throws(WindowControlError) -> RunningApplication? { try await RunningApplication.observedFrontmost().mapError(WindowControlError.application).get() }
            let window = isPending() ? state.current(request.window) : nil
            let pointed = try window.flatMap { window throws(WindowControlError) in
                try session.flatMap { session throws(WindowControlError) in
                    try WindowControlError.catching { try session.pointed(window, at: request.location) }.map { record in (window: window, session: session, record: record) }
                }
            }
            switch (pointed, tap?.focusAction(for: request)) {
            case (let target?, .readFocus?):
                let owner = try await frontmost()
                let isOwner = owner.map { owner in owner.process == target.window.process } == true && isPending()
                let focused = isOwner ? try await target.session.readFocus(of: owner).get() : nil
                let current = isOwner ? try await frontmost() : nil
                return focused == target.window.id.rawValue && current?.process == owner?.process && isPending() && state.current(target.window) != nil && acceptFocus(of: target.window)
            case (let target?, .raise(let remaining)?):
                let (policy, isHandoff) = (state.policy, state.handsOffFocus(to: target.window))
                try await WindowControlError.catching { try await target.session.focus(target.record, raises: true, isHandoff: isHandoff, under: policy, within: remaining, whileCurrent: isPending) }
                return isPending() && acceptFocus(of: target.window)
            case (nil, _), (.some, nil): return false
            }
        }
    }

    private func acceptFocus(of window: WindowSnapshot) -> Bool {
        state.acceptFocus(of: window, by: application(owning: window))
        return true
    }

    func application(owning window: WindowSnapshot) -> RunningApplication? { window.pid == ownPID ? nil : window.process.flatMap { process in try? RunningApplication(process) } }

    // --- [KEYBOARDS] -------------------------------------------------------------------

    private func keyboardsChanged(for hotkeys: HotkeyRegistrar) async {
        do throws(WindowControlError) {
            try requireOpen()
            try await hotkeys.setKeyboardServicePresent(WindowControlError.catching { try UserKeyMappings.hasKeyboardService })
        } catch where Task.isCancelled || stop.isResolved { return } catch { logger.warning("Keyboard service loss remains unresolved", error: error) }
    }

    @discardableResult private func refreshKeyboards(_ isStale: Bool = true) async -> Bool {
        do throws(WindowControlError) {
            return try await withDesktop { () async throws(WindowControlError) in
                switch (isStale ? inputs.installed : nil, inputs.registrar) {
                case (let devices?, let hotkeys?):
                    let evidence = devices.keyboards.evidence()
                    let isCurrent: @Sendable () -> Bool = { [stop] in !stop.isResolved && !Task.isCancelled && evidence() }
                    let remap = { @MainActor [console = inputs.console, policy = state.settings.input.userKeyMapping] () throws(WindowControlError) in
                        try WindowControlError.require(isCurrent(), .cancelled)
                        try hotkeys.setKeyboardServicePresent(WindowControlError.catching { try UserKeyMappings.hasKeyboardService })
                        try hotkeys.remap(policy, onConsole: console.available, whileCurrent: isCurrent)
                    }
                    try await remap()
                    try requireOpen()
                    let shortcuts = inputs.needsBindings ? try await configureHotKeys(state.settings) : nil
                    let isLive = isCurrent()
                    state.bindings = (isLive ? shortcuts : nil) ?? state.bindings
                    return isLive
                case (nil, _), (_, nil): return false
                }
            }
        } catch where Task.isCancelled || stop.isResolved { return true } catch {
            inputs.shortcutError = error
            logger.warning("Desktop shortcuts could not follow the keyboards or the login session", error: error)
            return false
        }
    }

    // --- [TRACKPADS] -------------------------------------------------------------------

    @discardableResult private func refreshTrackpads(retrying: Bool = false) async -> Bool {
        do throws(WindowControlError) {
            return try await withDesktop { () async throws(WindowControlError) in
                try inputs.refreshDevices(state.settings.input.multitouch, retrying: retrying)?.raise()
                return inputs.installed != nil
            }
        } catch where Task.isCancelled || stop.isResolved { return true } catch {
            logger.warning("Trackpads could not be opened", error: error)
            return false
        }
    }

    private func confirmsRegion(of origin: TrackpadGestureEvent.Origin) async -> Bool {
        do throws(WindowControlError) {
            switch origin.region {
            case _ where inputs.installed == nil || stop.isResolved || Task.isCancelled: return false
            case .anywhere: return true
            case .titlebar, .edge:
                let record = try WindowControlError.catching { try session?.connection.window(at: origin.location, reading: []) }
                return record.map { record in record.acceptsPointerInput && origin.target?.matches(record) == true && origin.region.contains(origin.location, in: record.bounds) } == true
            case .titleElement:
                let titled = try await hit(at: origin.location).titled
                return !stop.isResolved && !Task.isCancelled && titled.flatMap { window in origin.target.map(window.matches) } == true
            }
        } catch {
            logger.warning("Could not resolve the trackpad gesture region", error: error)
            return false
        }
    }

    // --- [DRAG_TARGETS] ----------------------------------------------------------------

    func refreshDragTargets() throws(WindowControlError) {
        let input = state.settings.input
        let selection: WindowSelection = inputs.tap != nil && input.eventTap.drag != nil ? .onscreen : .ids([])
        let records = try WindowControlError.catching { try session?.connection.windows(selection, excludingDesktopElements: true, matching: input.windows, reading: [.spaces]) }
        let targets = records?.filter(state.acceptsDragTarget).elements ?? []
        inputs.tap?.update { context in context.windows = targets }
    }
}

extension AsyncSequence where Self: Sendable, Failure == Never {
    func desktopEvents<Input: Sendable>(onDrop: @escaping @Sendable (Int) -> Void, mapping: @escaping @Sendable (Input) -> DesktopEvent) -> some AsyncSequence<DesktopEvent, Never> & Sendable
    where Element == (missed: Int, element: Input) {
        flatMap { missed, element -> AsyncSyncSequence<[DesktopEvent]> in
            switch missed {
            case 0: return [mapping(element)].async
            default:
                onDrop(missed)
                return [.interactionCancelled, mapping(element)].async
            }
        }
    }
}

extension DesktopState {
    func acceptsDragTarget(_ window: WindowRecord) -> Bool {
        let id = WindowSnapshot.ID(rawValue: window.id)
        return windows[id]?.matches(window) == true && !isHiddenByWorkspace(id) && window.ownerPID != ProcessInfo.processInfo.processIdentifier && window.acceptsPointerInput
            && !window.tags.contains(.fullscreen) && window.matches(visibleSpaces: activeSpaceByDisplay.values)
    }
}
