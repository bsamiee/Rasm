private import AppKit
private import Applications
private import AsyncAlgorithms
private import Concurrency
private import CoreGraphics
internal import CoreHID
private import Desktop
private import Files
internal import Foundation
private import HIDDevices
internal import Hosting
internal import InputMapping
private import Keyboard
internal import Observation
private import ServiceManagement
private import Synchronization
internal import Tagged
private import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum KeyboardRemappingError: LocalizedError {
    case unverified
    case outdated(String)
    case service(KeyboardRemapper.Reply.Failure)

    var errorDescription: String? {
        switch self {
        case .outdated(let build): String(localized: "Keyboard service build \(build) differs from the running app.")
        case .unverified: String(localized: "The keyboard service in this copy of the app couldn’t be verified.")
        case .service(.storage): String(localized: "The keyboard service couldn’t update the settings used before login.")
        case .service(.discovery): String(localized: "The keyboard service lost contact with the connected keyboards.")
        case .service(.delivery): String(localized: "The virtual keyboard stopped. macOS has control of the keyboards.")
        case .service(.light): String(localized: "A keyboard’s Caps Lock light couldn’t be set.")
        case .service(.power): String(localized: "The keyboard service couldn’t answer a sleep request.")
        }
    }
}

extension LaunchKey {
    fileprivate var application: ActionValue {
        let identifier =
            switch self {
            case .music: "com.apple.Music"
            case .wordProcessor: "com.apple.iWork.Pages"
            case .textEditor: "com.apple.TextEdit"
            case .spreadsheet: "com.apple.iWork.Numbers"
            case .presentation: "com.apple.iWork.Keynote"
            case .mail: "com.apple.mail"
            case .calculator: "com.apple.calculator"
            case .files: "com.apple.finder"
            case .browser: "com.apple.Safari"
            case .dictionary: "com.apple.Dictionary"
            }
        return .application(.init(rawValue: identifier))
    }
}

@Observable final class KeyboardRemapping {
    private enum Configuration: Equatable, Sendable {
        case disabled
        case paused
        case active(RuleSnapshot<ActionValue>, keyboards: [KeyboardRemapper.Device], pointers: [KeyboardRemapper.Device], KeyboardRemapper.Options, standardKeys: Bool, secured: Bool)
    }

    private var status = SMAppService.Status.notRegistered
    private var availability = LoginSession.Availability.notOnConsole
    private var retryID = UUID()
    private var secure = false
    private var client: KeyboardRemapper.Client<ActionValue>?
    private var removal: Deferred<Bool, Never>?
    var unavailable: Set<Device.ID> { Set((client?.unavailable ?? []).map(Device.ID.init(rawValue:))) }
    var virtualDeviceID: UInt64? { client?.virtualDeviceID }
    private nonisolated let senders = Mutex<Set<UInt64>>([])
    @ObservationIgnored private weak var session: Session?
    @ObservationIgnored private var daemon: LaunchdService?
    @ObservationIgnored private var paused: Deferred<Void, DeviceError>?
    @ObservationIgnored private let stickyID = UUID()

    var enabled: Bool { status == .enabled }
    var connected: Bool { active && client?.connected == true }
    var needsApproval: Bool { status == .requiresApproval }

    nonisolated func isVirtual(_ sender: UInt64) -> Bool { senders.withLock { $0.contains(sender) } }
    func isActive(_ id: Device.ID) -> Bool { connected && client?.opened.contains(id.rawValue) == true }

    private var active: Bool { enabled && availability == .available && session?.store.keyboard.remap == true }

    enum Banner {
        case approval(LaunchdService)
        case failed(HostingError)
        case unavailable
        case unregister
    }

    func banner(remap: Bool, endpoint: Result<(service: LaunchdService, name: String), HostingError>?) -> Banner? {
        switch (remap, enabled, endpoint) {
        case (true, false, .success(let endpoint)?): .approval(endpoint.service)
        case (true, false, .failure(let error)?): .failed(error)
        case (true, true, _) where !connected || !unavailable.isEmpty: .unavailable
        case (false, true, _): .unregister
        case (true, false, nil), (true, true, _), (false, false, _): nil
        }
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        defer {
            disconnect()
            self.session = nil
        }
        do throws(HostingError) {
            let resolved = await Observations { session.access.keyboardService }.first { $0 != nil }
            let endpoint = try HostingError.require(resolved ?? nil, or: .missingDaemon(Bundle.main.bundleURL)).get()
            daemon = endpoint.service
            switch endpoint.service.status {
            case .enabled: await reconcile(endpoint.service, in: session)
            case let current: status = current
            }
            await observe(endpoint.service, name: endpoint.name, in: session)
        } catch { session.report(error) }
    }

    private func reconcile(_ service: LaunchdService, in session: Session) async {
        do throws(HostingError) {
            try await service.register(beforeReplacing: { () async throws(HostingError) in try await HostingError.catching { try await self.drain() } })
            status = service.status
        } catch {
            disconnect()
            session.report(error)
        }
    }

    private func drain() async throws(DeviceError) {
        switch (client, session) {
        case (let client?, let session?):
            defer { disconnect() }
            let acknowledgement = Deferred<Void, DeviceError>()
            paused = acknowledgement
            try DeviceError.require(client.send(.pause), .closed)
            try await Task.withDeadline(in: session.devices.timing.request, clock: ContinuousClock(), or: .deadline) { () async throws(DeviceError) in try await acknowledgement.value() }
        default: return
        }
    }

    private func observe(_ service: LaunchdService, name: String, in session: Session) async {
        let statuses = service.statuses(refreshingOn: session.access.permissions.refreshes)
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
                            case .available: self.retryID = UUID()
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
                    switch (status, self.status) {
                    case (.enabled, .enabled): return
                    case (.enabled, _): await self.reconcile(service, in: session)
                    default:
                        self.status = status
                        self.disconnect()
                    }
                }
            }
            group.addTask { @MainActor in
                var requested = session.store.keyboard.remap
                await plans.forEach { plan in
                    let previous = exchange(&requested, with: session.store.keyboard.remap)
                    let removing = previous && !session.store.keyboard.remap && self.enabled
                    self.removal = self.removal ?? (removing ? Deferred() : nil)
                    self.publish(plan, in: session)
                }
            }
            group.addTask { @MainActor in
                let activation = Observations {
                    let requested = session.store.keyboard.remap || self.removal != nil
                    return requested && self.enabled && self.availability == .available ? self.retryID : nil
                }
                await activation.removeDuplicates().compactMap(\.self).forEach { _ in await self.connect(to: name, verifying: service, in: session) }
            }
        }
    }

    func disable() async throws(any Error) {
        defer { status = daemon?.status ?? .notFound }
        session?.store.keyboard.remap = false
        let acknowledged = await Result { () async throws(any Error) in
            switch session {
            case let session? where enabled:
                let removed = removal ?? Deferred<Bool, Never>()
                removal = removed
                client?.send(.disable)
                let confirmed = try await Task.withDeadline(in: session.devices.timing.request, clock: ContinuousClock()) { try await removed.value() }
                try DeviceError.require(confirmed == true && !session.store.keyboard.remap, .deadline)
            default: return
            }
        }
        try await daemon?.unregister()
        try acknowledged.get()
    }

    private func connect(to name: String, verifying service: LaunchdService, in session: Session) async {
        secure = CGEventSource.isSecureInputEnabled
        let monitor = Task { await observeSecureInput(in: session) }
        do {
            let program = try HostingError.require(service.program, or: .missingDaemon(Bundle.main.bundleURL))
            let requirement: String =
                switch try await CodeSignature(of: program.localPath)?.designatedRequirement.text {
                case let text?: text
                case nil: throw KeyboardRemappingError.unverified
                }
            let client = KeyboardRemapper.Client(
                machService: name, serverRequirement: requirement, capacity: session.devices.timing.capacity, router: session.input.router,
                secure: { [weak self] in self?.secure != false || CGEventSource.isSecureInputEnabled }, receive: { [weak self, weak session] event in self?.receive(event, in: session) },
                onFailure: { [weak session] error in session?.report(error) })
            self.client = client
            try await client.run()
        } catch {
            let failures: [any Error] = Task.isCancelled ? [] : [error]
            failures.forEach { session.report($0) }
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
                case .secureInputChanged(true):
                    self.secure = true
                    session.input.stopRecording()
                case .secureInputChanged(false): self.secure = false
                default: return
                }
            }
        } catch .cancelled { return } catch { session.report(error) }
    }

    private func disconnect() {
        client.take()?.invalidate()
        paused.take()?.resolve(with: .failure(.closed))
    }

    // --- [INPUT]

    func update(_ context: RuleContext) { client?.send(.context(context, at: .inputTime)) }
    func advance(to watermark: Duration, cancellingAt time: Duration? = nil) { client?.send(.progress(through: watermark, cancellation: time)) }
    func recording(_ enabled: Bool) { client?.record(enabled) }
    func resolve(_ decision: InputRouter<ActionValue>.Decision) { client?.resolve(decision) }

    func emit(_ output: KeyboardRemapper.Output, for context: ActionContext) -> Bool {
        let trigger = context.trigger ?? output.trigger ?? .anyKey
        let event = context.event ?? PhysicalEvent(trigger: trigger, edge: context.edge, timestamp: .inputTime, device: context.device, modifiers: context.flags, location: context.location)
        return client?.perform(.init(action: output, flags: context.flags, hold: context.hold), edge: context.edge, press: context.press, for: event) == true
    }

    func retry() {
        disconnect()
        retryID = UUID()
    }

    private func configuration(in session: Session) -> Configuration {
        let settings = session.store.keyboard
        switch (settings.remap, active) {
        case (false, _): return .disabled
        case (true, false): return .paused
        case (true, true):
            let (profiles, imported) = (session.store.profiles, session.store.imported)
            let profile = imported?.current?.options
            func selected(_ device: Device) -> KeyboardRemapper.Device {
                var options = settings[device, under: profile]
                options.enabled = settings.routes(device, under: profile)
                return KeyboardRemapper.Device(
                    id: device.id.rawValue, profile: profiles.profile(for: device.id)?.rawValue, references: device.registryIDs, builtIn: device.isBuiltIn, options: options,
                    interfaces: device.identities)
            }
            let keyboards = session.devices.all.filter { $0.kind == .keyboard }
            let pointers = session.devices.all.filter { ($0.kind == .mouse || $0.kind == .controller) && $0.isConnected && settings.routes($0, under: profile) }
            let timing = session.devices.timing
            let held = session.actionUses.lazy.filter { !$0.isBinding }.compactMap(\.action).flatMap(\.descriptor.mapping.output.usages).map(Trigger.init)
            let base = KeyboardRemapper.Options(
                heldKeys: Set(held), runsUnattended: settings.beforeLogin, cancelWindow: settings.cancelWindow, acquisitionTimeout: timing.request, capacity: timing.capacity)
            var options = imported.flatMap { document in profile.map { base.applying($0, document.global) } } ?? base
            options.standardType = settings.layout
            return .active(
                session.store.snapshot, keyboards: keyboards.map { selected($0) }, pointers: pointers.map { selected($0) }, options, standardKeys: session.input.preferences.usesStandardFunctionKeys,
                secured: secure)
        }
    }

    private func publish(_ configuration: Configuration, in session: Session) {
        switch configuration {
        case .disabled: client?.send(.disable)
        case .paused: client?.send(.pause)
        case .active(let snapshot, let keyboards, let pointers, let options, let standardKeys, _):
            removal.take()?.resolve(false)
            let repeatTiming = (Duration.seconds(NSEvent.keyRepeatDelay), Duration.seconds(NSEvent.keyRepeatInterval))
            let launches = LaunchKey.allCases.map { key in (key.usage, key.application) }
            let functionKeys = FunctionKeys(areStandard: standardKeys, launches: Dictionary(uniqueKeysWithValues: launches))
            let rules = snapshot.keyboardRules(repeating: repeatTiming, includingPointing: !pointers.isEmpty, functionKeys: functionKeys, \.descriptor.mapping.output)
            client?.configure(rules, devices: keyboards, pointers: pointers, options: options, context: session.input.context, at: .inputTime)
        }
    }

    private func receive(_ event: KeyboardRemapper.Client<ActionValue>.Event, in session: Session?) {
        switch (event, session) {
        case (_, nil): return
        case (.ready(let build), let session?) where build != (Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String):
            session.report(KeyboardRemappingError.outdated(build))
            disconnect()
        case (.ready, let session?): publish(configuration(in: session), in: session)
        case (.revoked, _): disconnect()
        case (.paused, _): paused.take()?.resolve()
        case (.disabled, let session?) where !session.store.keyboard.remap:
            removal.take()?.resolve(true)
            disconnect()
        case (.disabled, _): return
        case (.failed(let problem), let session?):
            session.report(KeyboardRemappingError.service(problem))
            switch problem {
            case _ where problem.isFatal: disconnect()
            case .storage: removal.take()?.resolve(false)
            case .light, .power, .delivery, .discovery: return
            }
        case (.sticky(let modifiers), let session?):
            let isShown = !modifiers.isEmpty && session.store.imported?.current?.options.showsStickyModifiers != false
            session.indicators.layer(isShown ? modifiers.symbols : nil, for: stickyID)
        case (.senders(let ids), _): senders.withLock { $0 = ids }
        case (.variable(let name, let value), let session?): session.input.update { $0.variables[name] = value }
        case (.progress(let time), let session?): session.input.watermark(through: time)
        case (.performed(let decision, let delivered, let sent), let session?): session.input.perform(decision, delivered: delivered, sent: sent)
        }
    }
}
