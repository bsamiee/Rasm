private import Algorithms
private import AsyncAlgorithms
private import Concurrency
private import CoreGraphics
internal import CoreHID
private import Desktop
private import Encoding
internal import Foundation
private import HIDDevices
private import HamvarKeyboardProtocol
private import Hosting
private import IdentifiedCollections
internal import InputMapping
private import Interface
private import Keyboard
internal import Observation
private import ServiceManagement
private import Synchronization
internal import Tagged
private import WindowControl
private import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class KeyRoute {
    private enum Configuration: Equatable, Sendable {
        case disabled
        case paused(beforeLogin: Bool)
        case active(KeyboardPlan)
    }

    private var status = SMAppService.Status.notRegistered
    private var availability = LoginSession.Availability.notOnConsole
    private var secure = false {
        didSet {
            switch session {
            case let session? where secure && !oldValue:
                session.input.stopRecording()
                cancelInput()
            default: break
            }
        }
    }
    private var rules: KeyboardRules?
    private var removal: Deferred<Bool, Never>?
    private var opened: Set<Device.ID> = []
    private(set) var unavailable: Set<Device.ID> = []
    private(set) var virtualDeviceID: UInt64?
    private nonisolated let senders = Mutex<Set<UInt64>>([])
    @ObservationIgnored private weak var session: Session?
    @ObservationIgnored private var daemon: LaunchdService?
    @ObservationIgnored private var connection: NSXPCConnection?
    @ObservationIgnored private var channel: KeyboardChannel<KeyboardRequest>?
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var capture: UUID?
    @ObservationIgnored private var supported: Set<InputTrigger> = []
    @ObservationIgnored private var forwarded: Set<InputSource> = []
    @ObservationIgnored private var held: [UUID: (device: UUID?, output: InputOutput<ActionValue>)] = [:]

    var enabled: Bool { status == .enabled }
    var connected: Bool { active && virtualDeviceID != nil && !opened.isEmpty }
    var needsApproval: Bool { status == .requiresApproval }
    nonisolated var virtualServiceIDs: Set<UInt64> { senders.withLock { $0 } }

    nonisolated func isVirtual(_ sender: UInt64) -> Bool { senders.withLockIfAvailable { $0.contains(sender) } ?? true }
    func isActive(_ id: Device.ID) -> Bool { connected && opened.contains(id) }

    private var active: Bool { enabled && availability == .available && session?.store.preferences.keyboard.remap == true && session?.access.keyboardBusy == false }

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        defer {
            disconnect()
            self.session = nil
        }
        do throws(HostingError) {
            let service = try LaunchdService.declared().first { service in
                switch service.kind {
                case .daemon: service.machServices.contains(service.label)
                default: false
                }
            }
            switch service {
            case nil: session.report("The keyboard service is missing from the app bundle.")
            case let service?:
                daemon = service
                switch service.status {
                case .enabled: do throws(HostingError) { try await service.register() } catch { session.report(error) }
                default: break
                }
                await observe(service, in: session)
            }
        } catch { session.report(error) }
    }

    private func observe(_ service: LaunchdService, in session: Session) async {
        let statuses = service.statuses(refreshingOn: session.access.refreshes)
        let plans = Observations { self.configuration(in: session) }.removeDuplicates()
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in
                do throws(DesktopError) {
                    try await LoginSession.changes().forEach { result in
                        switch result {
                        case .success(let current):
                            self.secure = CGEventSource.isSecureInputEnabled
                            self.availability = current.availability
                            switch current.availability {
                            case .available: break
                            case .screenLocked, .displayAsleep, .notOnConsole:
                                session.input.stopRecording()
                                self.disconnect()
                            }
                        case .failure(let error):
                            self.availability = .notOnConsole
                            session.input.stopRecording()
                            self.disconnect()
                            session.report(error)
                        }
                    }
                } catch { session.report(error) }
            }
            group.addTask { @MainActor in
                await statuses.forEach { status in
                    self.status = status
                    switch status {
                    case .enabled: break
                    default: self.disconnect()
                    }
                }
            }
            group.addTask { @MainActor in
                var requested = session.store.preferences.keyboard.remap
                await plans.forEach { plan in
                    let previous = exchange(&requested, with: session.store.preferences.keyboard.remap)
                    switch plan {
                    case .disabled where previous && self.enabled && self.removal == nil: self.removal = Deferred()
                    default: break
                    }
                    self.publish(plan, in: session)
                }
            }
            group.addTask { @MainActor in
                let activation = Observations {
                    let requested = session.store.preferences.keyboard.remap || self.removal != nil
                    return requested && self.enabled && self.availability == .available && !Task.isCancelled
                }
                while await activation.contains(true) {
                    await self.connect(to: service.label, in: session)
                    do { try await Task.sleep(for: session.devices.timing.request) } catch { return }
                }
            }
        }
    }

    func allow() async {
        defer { status = daemon?.status ?? .notFound }
        do throws(HostingError) {
            switch try await daemon?.register() {
            case .awaitingApproval, .requestedApproval: LaunchdService.openSettings()
            default: break
            }
        } catch { session?.report(error) }
    }

    func disable() async {
        defer { status = daemon?.status ?? .notFound }
        session?.store.preferences.keyboard.remap = false
        do {
            switch session {
            case let session? where enabled:
                let removed = removal ?? Deferred<Bool, Never>()
                removal = removed
                send(.disable)
                let confirmed = try await Task.withDeadline(in: session.devices.timing.request, clock: ContinuousClock()) { try await removed.value() }
                try DeviceError.require(confirmed == true && !session.store.preferences.keyboard.remap, .deadline)
            default: break
            }
            try await daemon?.unregister()
        } catch { session?.report(error) }
    }

    private func connect(to service: String, in session: Session) async {
        secure = CGEventSource.isSecureInputEnabled
        let monitor = Task { await observeSecureInput(in: session) }
        let replies = AsyncThrowingStream<KeyboardReply, any Error>.makeStream(bufferingPolicy: .bufferingOldest(session.devices.timing.capacity))
        let connection = NSXPCConnection(machServiceName: service, options: .privileged)
        self.connection = connection
        channel = KeyboardChannel(
            connection,
            receive: { (reply: KeyboardReply) in
                switch replies.continuation.yield(reply) {
                case .dropped: replies.continuation.finish(throwing: DeviceError.inputLost)
                default: break
                }
            }, ended: replies.continuation.finish(throwing:))
        connection.activate()
        send(.pause)
        do {
            try await replies.stream.prefix { _ in !Task.isCancelled }.forEach { reply in
                switch self.connection {
                case let current? where current === connection: self.receive(reply, in: session)
                default: break
                }
            }
        } catch {
            switch self.connection {
            case let current? where current === connection && !Task.isCancelled: session.report(error)
            default: break
            }
        }
        monitor.cancel()
        disconnect()
        await monitor.value
    }

    private func observeSecureInput(in session: Session) async {
        do throws(WindowServerError) {
            let server = try ServerConnection()
            defer { server.close() }
            let changes = try server.notifications(for: [.secureInputEnabled, .secureInputDisabled])
            defer { changes.cancel() }
            secure = CGEventSource.isSecureInputEnabled
            try await changes.forEach { event in
                switch event {
                case .secureInputChanged(let enabled): self.secure = enabled
                default: break
                }
            }
        } catch .cancelled { return } catch { session.report(error) }
    }

    private func disconnect() {
        connection?.invalidate()
        (connection, channel, ready) = (nil, nil, false)
        retire()
        unavailable.removeAll()
    }

    private func retire() {
        senders.withLock { $0.removeAll(keepingCapacity: true) }
        (virtualDeviceID, supported) = (nil, [])
        cancelInput()
        opened.removeAll()
    }

    private func cancelInput() {
        forwarded.removeAll(keepingCapacity: true)
        held.removeAll()
        opened.forEach { session?.input.router.cancel(device: $0.rawValue) }
    }

    // --- [INPUT]

    func update(_ snapshot: RuleSnapshot<ActionValue>) { rules = KeyboardRules(snapshot) }
    func update(_ context: InputContext) { send(.context(context, at: .inputTime)) }
    func advance(to watermark: Duration, cancellingAt time: Duration? = nil) { send(.progress(through: watermark, cancellation: time)) }

    func recording(_ enabled: Bool) {
        capture = enabled && !secure && !CGEventSource.isSecureInputEnabled ? UUID() : nil
        send(.record(capture))
    }

    func resolve(_ decision: InputDecision<ActionValue>) {
        let event = decision.event
        let press = InputSource(event)
        switch event.trigger {
        case .key where !decision.isVirtual && forwarded.contains(press):
            switch event.edge {
            case .up where decision.route != .deferInput, .cancel: forwarded.remove(press)
            case .down, .up: break
            case .change, .pulse: return
            }
            send(.resolve(press, edge: event.edge, route: decision.route))
        default: break
        }
    }

    func hold(_ usages: [HIDUsage], for press: UUID) -> Bool {
        let keys = usages.map(InputTrigger.init)
        return connected && (keys.isEmpty || !secure && !CGEventSource.isSecureInputEnabled) && supported.isSuperset(of: keys) && send(.hold(keys, press: press))
    }

    func setCapsLockLED(_ enabled: Bool) -> Bool { connected && send(.light(enabled)) }

    func retry() {
        switch session {
        case let session? where active:
            unavailable.removeAll()
            publish(configuration(in: session), in: session)
        default: break
        }
    }

    private func configuration(in session: Session) -> Configuration {
        let settings = session.store.preferences.keyboard
        switch rules {
        case _ where !settings.remap: return .disabled
        case let rules? where active:
            let profiles = session.store.preferences.profiles
            let devices = session.devices.all.filter { $0.kind == .keyboard && $0.isConnected && !$0.registryIDs.isEmpty }
            let keyboards = devices.map { device in
                KeyboardInput(id: device.id.rawValue, profile: profiles.profile(for: device.id)?.rawValue, references: device.registryIDs, builtIn: device.isBuiltIn, options: settings[device.id])
            }
            let timing = session.devices.timing
            let extra = session.actionUses.lazy.filter { !$0.isBinding }.compactMap(\.action?.emittedTrigger).filter { $0.usage != nil }
            let outputs = rules.outputKeys.union(extra)
            return .active(
                KeyboardPlan(
                    snapshot: secure ? rules.secured : rules.snapshot, forwarded: secure ? [] : rules.forwarded, outputKeys: outputs, layout: settings.layout, keyboards: keyboards,
                    allowsSessionInput: !secure, beforeLogin: settings.beforeLogin, cancelWindow: settings.cancelWindow, acquisitionTimeout: timing.request,
                    serviceDelays: [timing.services.delay] + timing.services.retries, capacity: timing.capacity))
        default: return .paused(beforeLogin: settings.beforeLogin)
        }
    }

    // --- [MESSAGES]

    private func publish(_ configuration: Configuration, in session: Session) {
        switch configuration {
        case .disabled: send(.disable)
        case .paused(let beforeLogin): send(beforeLogin ? .pause : .disable)
        case .active(let plan):
            removal.take()?.resolve(false)
            unavailable.formIntersection(plan.keyboards.lazy.map { Device.ID(rawValue: $0.id) })
            send(.configure(plan, context: session.input.context, at: .inputTime, recording: CGEventSource.isSecureInputEnabled ? nil : capture))
        }
    }

    @discardableResult private func send(_ request: KeyboardRequest) -> Bool {
        let permitted =
            switch request {
            case .pause: true
            case .disable: ready
            default: ready && active
            }
        switch channel {
        case let channel? where permitted:
            do throws(KeyboardChannel<KeyboardRequest>.Failure) {
                try channel.send(request)
                return true
            } catch {
                session?.report(error)
                disconnect()
                return false
            }
        default: return false
        }
    }

    private func receive(_ reply: KeyboardReply, in session: Session) {
        switch reply {
        case .ready:
            ready = true
            publish(configuration(in: session), in: session)
        case .revoked: disconnect()
        case .disabled where !session.store.preferences.keyboard.remap:
            removal.take()?.resolve(true)
            disconnect()
        case .disabled: break
        case .retired: retire()
        case .failed(let failure):
            let message =
                switch failure {
                case .preferences: "The keyboard service couldn’t update the settings used before login."
                case .discovery: "The keyboard service lost contact with the connected keyboards."
                case .delivery: "The virtual keyboard stopped. macOS has control of the keyboards."
                }
            session.report(message)
            removal.take()?.resolve(false)
            disconnect()
        case _ where !active || !ready: break
        case .device(let id, let state):
            let device = Device.ID(rawValue: id)
            opened[contains: device] = state == .opened
            unavailable[contains: device] = state == .unavailable
            switch state {
            case .opened: break
            case .detached, .unavailable:
                forwarded = forwarded.filter { $0.device != id }
                held = held.filter { $0.value.device != id }
                session.input.router.cancel(device: id)
            }
        case .virtualDevice(let id, let services, let keys):
            senders.withLock { $0 = services }
            (virtualDeviceID, supported) = (id, keys)
            send(.activate(id))
        case .route(let event) where secure || CGEventSource.isSecureInputEnabled: send(.resolve(InputSource(event), edge: event.edge, route: .pass))
        case _ where secure || CGEventSource.isSecureInputEnabled: break
        case .variable(let name, let value, _): session.input.setVariable(name, to: value)
        case .interrupt(let time): session.input.interrupt(at: time)
        case .progress(let time): session.input.watermark(through: time)
        case .recorded(let id, let input) where id == capture:
            capture = nil
            session.input.receive(input)
        case .recorded: break
        case .route(let event):
            let press = InputSource(event)
            switch (event.trigger, event.device, event.instance, event.edge) {
            case (.key, .some, .some, .down):
                forwarded.insert(press)
                session.input.route(event)
            case _ where forwarded.contains(press): session.input.route(event)
            default: break
            }
        case .performed(let decision, let sent): submit(decision, sent: sent, in: session)
        }
    }

    private func submit(_ decision: InputDecision<KeyboardOutput>, sent: Duration, in session: Session) {
        let opening = decision.opening
        let emissions = decision.emissions.compactMap { item -> (emission: InputEmission<ActionValue>, app: Bool)? in
            let output: InputOutput<ActionValue>?
            switch item.edge {
            case .cancel, .up: output = held.removeValue(forKey: item.press)?.output
            case .down:
                output = rules?.outputs[item.output.id]
                held[item.press] = output.map { (opening.device, $0) }
            case .change, .pulse: output = rules?.outputs[item.output.id]
            }
            return output.map { (InputEmission(output: $0, edge: item.edge, press: item.press), item.output.action == .action) }
        }
        let (delivered, app) = emissions.partitioned(by: \.app)
        let command = InputDecision(
            row: decision.row, event: decision.event, target: decision.target, route: decision.route, emissions: app.map(\.emission), opening: opening, isTerminal: decision.isTerminal,
            interruptsPress: false)
        session.input.perform(command, delivered: delivered.map(\.emission), sent: sent)
    }
}
