internal import AppIntents
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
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
    struct Opening: Equatable {
        let tap: UUID
        let revision: UInt64
    }

    var registrar: HotkeyRegistrar?
    var tap: EventTapRouter?
    var multitouch: MultitouchRecognizer?
    var keyboards: DeviceWatch?
    var layouts: [KeyboardLayout]? { didSet { shortcuts = nil } }
    private var shortcuts: (bindings: [SystemWindowCommand: KeyChord], resolved: OrderedDictionary<SystemShortcut, SystemWindowCommand>)?
    var registrations: [SystemShortcut: GlobalHotKey.Availability] = [:]
    var shortcutError: WindowControlError?
    var tapError: WindowControlError?
    private var trackpadError: WindowControlError?
    var drags = DragConfirmation()
    var isInstalled = false
    var isOnConsole = true
    let recovery = Broadcast<Duration>()
    private var requested: EventTapPolicy?
    private var revision: UInt64 = 0

    var awaitsTap: Bool { tap?.isRunning != true || requested != nil }
    var opening: Opening? { tap.flatMap { tap in isInstalled && tap.isAdmitted ? Opening(tap: tap.id, revision: revision) : nil } }

    func availability(of shortcuts: BindingStore<SystemShortcut>) -> DesktopInputAvailability {
        let permissions: [Permission] = [.accessibility, .listenEvent, .screenCapture]
        return DesktopInputAvailability(
            admitsHeldSwitcher: tap?.admitsHeldInput == true, trackpadCount: multitouch?.activeDeviceCount ?? 0, shortcuts: shortcuts, registrations: registrations, shortcutError: shortcutError,
            eventTapError: tapError, trackpadError: trackpadError, permissions: Dictionary(uniqueKeysWithValues: permissions.map { permission in (permission, permission.status()) }))
    }

    mutating func project(_ state: DesktopState) {
        let configuration = state.settings.overlays.switcher
        let bindings = configuration.commandShortcuts
        let resolved = shortcuts.flatMap { cached in cached.bindings == bindings ? cached.resolved : nil } ?? configuration.switcherShortcuts(on: layouts ?? [])
        shortcuts = (bindings, resolved)
        tap?.project(state, shortcuts: resolved)
    }

    mutating func request(_ policy: EventTapPolicy) {
        requested = policy
        recovery.yield(policy.recoveryDelay)
    }

    mutating func renewOpening() { revision &+= 1 }

    mutating func startTap(secureInputActive: Bool) throws(WindowControlError) {
        let opens = awaitsTap
        do throws(WindowControlError) {
            try tap?.start(policy: requested, secureInputActive: secureInputActive)
            (requested, tapError) = (nil, opens ? nil : tapError)
            revision &+= opens ? 1 : 0
        } catch {
            tapError = error
            throw error
        }
    }

    mutating func refreshDevices(policy: MultitouchPolicy? = nil) throws(WindowControlError) {
        let devices = isInstalled ? multitouch : nil
        do throws(WindowControlError) {
            switch policy {
            case let policy?: try devices?.configure(policy)
            case nil: try devices?.start()
            }
            trackpadError = nil
        } catch {
            trackpadError = error
            throw error
        }
    }

    mutating func stop() {
        renewOpening()
        (isInstalled, keyboards) = (false, nil)
        tap.take()?.stop()
        multitouch.take()?.stop()
        recovery.finish()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowController {
    func observeDesktop() async throws(WindowControlError) {
        unsafe AppDependencyManager.shared.add { [weak self] () async throws(any Error) -> WindowController in
            try await self?.ready?.value()
            return try WindowControlError.require(self?.stop.isResolved == false ? self : nil, or: .windowServer(.notOpen))
        }
        let events = Broadcast<InputEvent>()
        let hotkeys = await HotkeyRegistrar(broadcast: events, journal: stateDirectory.map(Self.systemOverrides), recovery: recovery, clock: clock)
        inputs.registrar = hotkeys
        let session = try await withDesktop { () async throws(WindowControlError) in try await liveSession() }
        let watch = try WindowControlError.catching { try WindowSubscription(session.connection.notifications(for: Set(WindowServerNotification.allCases))) }
        let (activeSpaces, trigger) = AsyncStream<Void>.makeStream()
        observer.windows = watch
        defer {
            observer.end(watch)
            trigger.finish()
        }
        let topology = try WindowControlError.catching { try DisplayTopology.changes(on: session.connection, including: activeSpaces) }
        let host = merge(await WindowServerSession.workspaceEvents(excluding: ownPID), KeyboardLayout.layoutChanges.map(DesktopEvent.keyboardLayoutChanged))
        let console = Result(catching: { () throws(DesktopError) in try LoginSession.systemEvents() })
        let accessibility = Result(catching: { () throws(PrivacyError) in try Permission.observe([.accessibility], requiringAll: true).changes })
        let keyboards = await UserKeyMappings.discovery()
        defer { keyboards.cancel() }
        let trackpads = await MultitouchDevice.discovery()
        defer { trackpads.cancel() }
        let (keyboardWatch, trackpadWatch) = (DeviceWatch(keyboards), DeviceWatch(trackpads))
        let refresh: @Sendable () async -> DeviceRefreshPolicy = { await self.state.settings.input.deviceRefresh }
        let missing = await access(to: .accessibility)
        try WindowControlError.checkCancellation()
        inputs.isOnConsole = LoginSession.isOnConsole != false
        let router = EventTapRouter(
            broadcast: events, policy: state.settings.input.eventTap, context: TapContext(missionControlActive: state.isMissionControlActive, desktop: .init(state)),
            acceptsHeldKeys: { GlobalHotKey.acceptsInput && hotkeys.acceptsInput }, clock: clock,
            raise: { [weak self] request async throws(WindowControlError) in try await self?.raise(request) ?? false })
        router.setCondition(.onConsole, isMet: inputs.isOnConsole)
        router.setCondition(.accessible, isMet: missing == nil)
        let coordinator = MultitouchRecognizer(
            client: .live { [weak self] origin in await self?.confirmsRegion(of: origin) == true }, watch: trackpadWatch, policy: state.settings.input.multitouch, broadcast: events,
            projection: router.desktop.projection, sendersChanged: { [weak router] senders in router?.update { context in context.gestureSenders = senders } },
            terminated: { [weak router] gesture in router?.recordAppGesture(gesture) })
        router.connect(coordinator)
        (inputs.tap, inputs.multitouch, inputs.keyboards) = (router, coordinator, keyboardWatch)
        let capacity = state.settings.input.eventBufferCapacity
        let missed: @Sendable (Int) -> Void = { [logger] count in
            coordinator.interrupt()
            logger.warning("Missed \(count) desktop events. Cancelling the interrupted interaction.")
        }
        let controls = events.stream(bufferingNewest: capacity) { event in DesktopEvent.input(event).coalescingKey }.desktopEvents(onDrop: missed, mapping: DesktopEvent.input)
        let moves = router.pointerMoves.stream(bufferingPolicy: .bufferingNewest(1)).map(DesktopEvent.input)
        let local = merge(merge(controls, moves), feedback.stream(), host)
        let (native, notices) = AsyncStream<DesktopEvent>.makeStream()
        let socket = state.settings.socket
        let failure = await withTaskGroup(of: WindowControlError?.self) { group in
            group.addTask {
                await watch.retries.forEach { _ in await self.retryWindowWatch(in: session, watch: watch.id) }
                return nil
            }
            group.addTask {
                defer { notices.finish() }
                return await WindowControlError.failure { () async throws(WindowControlError) in
                    try await WindowControlError.catching {
                        try await watch.events.forEach { change in
                            session.wallpaper.invalidate(for: change, on: session.connection)
                            await self.receiveInputCondition(change, watch: watch.id)
                            switch change {
                            case .activeSpaceChanged: trigger.yield()
                            default: notices.yield(.windowServer(change))
                            }
                        }
                    }
                }
            }
            group.addTask {
                await WindowControlError.failure { () async throws(WindowControlError) in
                    try await self.installInputs(observing: trackpadWatch)
                    let events = merge(native, topology.map(DesktopEvent.init), local).coalesced(by: \.coalescingKey, limit: capacity).cancelOnGracefulShutdown()
                    await events.forEach { event in await self.receive(event, from: session, watch: watch.id) }
                }
            }
            group.addTask {
                await self.follow("trackpads") { () async throws(any Error) in
                    defer { coordinator.stop() }
                    try await trackpadWatch.follow(clock: self.clock, policy: refresh, applying: { change in coordinator.devicesChanged(change) }, refreshing: { await self.refreshTrackpads() })
                }
            }
            group.addTask {
                await self.follow("keyboards") { () async throws(any Error) in
                    try await keyboardWatch.follow(
                        clock: self.clock, policy: refresh, applying: { change in await self.keyboardChanged(change, for: hotkeys) },
                        refreshing: {
                            await self.remapHyperKey()
                            return true
                        })
                }
            }
            group.addTask {
                await self.monitorEventTap()
                return nil
            }
            group.addTask {
                await self.follow("the login session") { () async throws(any Error) in
                    let events = try console.get()
                    await self.updateConsole()
                    await events.forEach { _ in await self.updateConsole() }
                }
            }
            group.addTask {
                await self.follow("Accessibility") { () async throws(any Error) in
                    try await accessibility.get().forEach { statuses in await self.admitEventTap(where: .accessible, isMet: statuses[.accessibility] == .granted) }
                }
            }
            group.addTask { await self.serve(socket) }
            let first = await group.next()
            observer.end(watch)
            group.cancelAll()
            var failures = [first.flatMap(\.self)]
            while let failure = await group.next() { failures.append(failure == .cancelled ? nil : failure) }
            return WindowControlError(failures)
        }
        try failure?.raise()
    }

    private func follow(_ subject: String, _ observation: @Sendable () async throws(any Error) -> Void) async -> WindowControlError? {
        do { try await observation() } catch where Task.isCancelled { return nil } catch { logger.warning("Stopped observing \(subject)", error: error) }
        do { try await Task.waitForCancellation() } catch { return nil }
    }

    private func serve(_ socket: WindowSettings.Socket) async -> WindowControlError? {
        switch (socket.enabled, stateDirectory) {
        case (true, let directory?):
            await WindowControlError.failure { [logger] () async throws(WindowControlError) in
                try await serve(at: directory.appending("window-control.sock"), socket, onDrop: { error in logger.warning("\(error)") })
            }
        case (_, _): await follow("requests") {}
        }
    }

    // --- [INSTALLATION]

    public func setShortcutsSuspended(_ suspended: Bool) async {
        await observe {
            await inputs.registrar?.setSuspended(suspended)
            inputs.registrations = await inputs.registrar?.registrationAvailability ?? [:]
            inputs.tap?.cancelSwitcher()
        }
    }

    func configureHotKeys(_ settings: WindowSettings, compensating: Bool = false) async throws(WindowControlError) -> BindingStore<SystemShortcut>? {
        do throws(WindowControlError) {
            let evidence = inputs.keyboards?.evidence()
            let shortcuts = try await inputs.registrar?.configure(
                bindings: settings.bindings, input: settings.input, eventTap: inputs.tap, layouts: inputs.layouts, onConsole: inputs.isOnConsole, compensating: compensating,
                whileCurrent: { evidence?() ?? true })
            (inputs.shortcutError, inputs.registrations) = await (nil, inputs.registrar?.registrationAvailability ?? [:])
            return shortcuts
        } catch {
            inputs.shortcutError = error
            throw error
        }
    }

    private func installInputs(observing trackpads: DeviceWatch) async throws(WindowControlError) {
        await trackpads.caughtUp()
        await inputs.keyboards?.caughtUp()
        try WindowControlError.checkCancellation()
        let layouts = await KeyboardLayout.layouts()
        try await withDesktop { () async throws(WindowControlError) in
            inputs.layouts = layouts
            do throws(WindowControlError) { state.bindings = try await configureHotKeys(state.settings) ?? state.bindings } catch { logger.warning("Desktop shortcuts unavailable", error: error) }
            inputs.project(state)
            await access(to: .listenEvent)
            try WindowControlError.checkCancellation()
            inputs.isInstalled = true
            await configureEventTap(state.settings.input.eventTap)
            refreshTrackpads(policy: state.settings.input.multitouch)
        }
    }

    @discardableResult private func access(to permission: Permission) async -> PrivacyError? {
        let missing = requesting.contains(permission) ? await Permission.request([permission]).first : permission.missing
        do throws(PrivacyError) { try missing?.raise() } catch { logger.warning("\(error)") }
        return missing
    }

    // --- [EVENT_TAP]

    @discardableResult func configureEventTap(_ policy: EventTapPolicy) async -> WindowControlError? {
        inputs.request(policy)
        return await openEventTap()
    }

    @discardableResult private func openEventTap() async -> WindowControlError? {
        inputs.renewOpening()
        let opening = inputs.opening
        return openEventTap(opening, secureInputActive: await CGEventSource.isSecureInputEnabled)
    }

    private func openEventTap(_ opening: DesktopInputs.Opening?, secureInputActive isSecured: Bool) -> WindowControlError? {
        switch opening {
        case let opening? where opening == inputs.opening && !stop.isResolved && !Task.isCancelled:
            do throws(WindowControlError) { try inputs.startTap(secureInputActive: isSecured) } catch {
                logger.warning("Desktop event tap could not adopt the requested settings", error: error)
                return error
            }
            return nil
        case .some, nil: return nil
        }
    }

    private func admitEventTap(where condition: TapCondition, isMet: Bool) async {
        inputs.tap?.setCondition(condition, isMet: isMet)
        await openEventTap()
    }

    private func monitorEventTap() async {
        let intervals = inputs.recovery.stream(initial: [state.settings.input.eventTap.recoveryDelay], bufferingPolicy: .bufferingNewest(1))
        await intervals.flatMapLatest { [clock] delay in AsyncTimerSequence(interval: delay, clock: clock) }.forEach { _ in
            await updateConsole()
            let recovers = inputs.isInstalled && inputs.awaitsTap
            await admitEventTap(where: .accessible, isMet: Permission.accessibility.status() == .granted)
            switch (recovers, inputs.awaitsTap, inputs.tapError) {
            case (true, false, nil):
                await GlobalHotKey.retryUnavailable()
                logger.info("Restored desktop event tap")
            default: ()
            }
        }
    }

    private func receiveInputCondition(_ change: WindowServerEvent, watch: UUID) async {
        let isCurrent = current(watch: watch)
        switch change {
        case .secureInputChanged(let enabled) where isCurrent:
            inputs.renewOpening()
            inputs.tap?.update { context in context.secureInputActive = enabled }
            _ = openEventTap(inputs.awaitsTap ? inputs.opening : nil, secureInputActive: enabled)
        case .missionControlChanged(let active) where isCurrent: inputs.tap?.update { context in context.missionControlActive = active }
        case .window(let id, .moved) where isCurrent: await hud.followBorder(of: id)
        default: ()
        }
    }

    private func raise(_ request: EventTapRouter.Raise) async throws(WindowControlError) -> Bool {
        try await withDesktop { () async throws(WindowControlError) -> Bool in
            let tap = inputs.tap
            let isPending: @Sendable () -> Bool = { tap?.remaining(for: request) != nil }
            let window = isPending() ? state.current(request.window) : nil
            let pointed = try window.flatMap { window throws(WindowControlError) -> WindowRecord? in try WindowControlError.catching { try session?.pointed(window, at: request.location) } }
            switch (window, session, pointed, tap?.remaining(for: request)) {
            case (let window?, let session?, let pointed?, let remaining?):
                let (policy, isHandoff) = (state.policy, state.handsOffFocus(to: window))
                try await WindowControlError.catching { try await session.focus(pointed, raises: true, isHandoff: isHandoff, under: policy, within: remaining, whileCurrent: isPending) }
                return isPending() && !stop.isResolved && !Task.isCancelled && acceptFocus(of: window)
            default: return false
            }
        }
    }

    private func acceptFocus(of window: WindowSnapshot) -> Bool {
        state.acceptFocus(of: window, by: application(owning: window))
        return true
    }

    func application(owning window: WindowSnapshot) -> RunningApplication? { window.pid == ownPID ? nil : window.process.flatMap { process in try? RunningApplication(process) } }

    // --- [CONSOLE]

    private func updateConsole() async {
        switch LoginSession.isOnConsole != false {
        case let current where current != inputs.isOnConsole && !stop.isResolved:
            inputs.isOnConsole = current
            await admitEventTap(where: .onConsole, isMet: current)
            await remapHyperKey()
        default: ()
        }
    }

    // --- [KEYBOARDS]

    private func keyboardChanged(_ change: HIDDiscovery.Change, for hotkeys: HotkeyRegistrar) async {
        do throws(WindowControlError) {
            switch change {
            case .removed: try await hotkeys.setKeyboardServicePresent(WindowControlError.catching { try UserKeyMappings.hasKeyboardService })
            case .matched: ()
            }
        } catch { logger.warning("Keyboard service loss remains unresolved", error: error) }
    }

    private func remapHyperKey() async {
        do throws(WindowControlError) {
            try await withDesktop { () async throws(WindowControlError) in
                let evidence = inputs.keyboards?.evidence()
                let isCurrent: @Sendable () -> Bool = { evidence?() ?? false }
                let hotkeys = inputs.isInstalled && isCurrent() ? inputs.registrar : nil
                try await hotkeys?.setKeyboardServicePresent(WindowControlError.catching { try UserKeyMappings.hasKeyboardService })
                try await hotkeys?.remap(state.settings.input.hyperKey, onConsole: inputs.isOnConsole, whileCurrent: isCurrent)
            }
        } catch .cancelled {} catch { logger.warning("The hyper key could not follow the keyboards or the login session", error: error) }
    }

    // --- [TRACKPADS]

    @discardableResult private func refreshTrackpads(policy: MultitouchPolicy? = nil) -> Bool {
        do throws(WindowControlError) {
            try inputs.refreshDevices(policy: policy)
            return true
        } catch {
            logger.warning("Trackpads could not be opened", error: error)
            return false
        }
    }

    private func confirmsRegion(of origin: TrackpadGestureEvent.Origin) async -> Bool {
        do throws(WindowControlError) {
            switch origin.region {
            case .anywhere: return true
            case .titlebar(let height):
                let record = try WindowControlError.catching { try session?.connection.window(at: origin.location, reading: []) }
                return record.map { record in record.acceptsPointerInput && origin.target?.matches(record) == true && (0...max(0, height)).contains(origin.location.y - record.bounds.minY) } == true
            case .titleElement:
                let titled = try await hit(at: origin.location)?.titled
                return titled.flatMap { window in origin.target.map(window.matches) } == true
            }
        } catch {
            logger.warning("Could not resolve the trackpad gesture region", error: error)
            return false
        }
    }

    // --- [DRAG_TARGETS]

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
        return windows[id]?.matches(window) == true && !isParked(id) && window.ownerPID != ProcessInfo.processInfo.processIdentifier && window.acceptsPointerInput && !window.tags.contains(.fullscreen)
            && window.matches(visibleSpaces: activeSpaceByDisplay.values)
    }
}
