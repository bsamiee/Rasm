internal import AppKit
internal import AsyncAlgorithms
internal import Atomics
internal import Concurrency
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import IdentifiedCollections
internal import InputMapping
internal import Observation
internal import Pointer
internal import Synchronization
internal import Tagged
internal import WindowControl
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class Motion {
    nonisolated static let tag = Int64.random(in: 1...Int64.max)
    private nonisolated let input = MotionInput()
    private let writes = AsyncLock<Never>()
    private let requests = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    @ObservationIgnored private weak var session: Session?
    @ObservationIgnored private var screens: [Display] = []
    @ObservationIgnored private var display: Display?
    @ObservationIgnored private var link: DisplayLink?
    @ObservationIgnored private var delivery: ScrollDelivery?
    private var devices: [Device.ID: MotionDevice] = [:]
    private(set) var active: Device.ID?
    private(set) var application: String?

    var readings: [Device.ID: Reading] { devices.mapValues(\.reading) }
    nonisolated var filter: WindowController.InputFilter { input.filter }
    nonisolated func observeContacts(_ observation: WindowController.ContactObservation) { input.observe(observation) }

    func replay(_ event: NormalizedInput, opening: NormalizedInput) { do { try input.replay(event, opening: opening) } catch { session?.report(error) } }

    func release(_ id: Device.ID) async { await withTaskCancellationShield { do { try await writes.withLock { await retire(id) } } catch { session?.report(error) } } }

    private func retire(_ id: Device.ID, reportingTo owner: Session? = nil) async {
        input.retire(id)
        await delivery?.remove(id)
        let unit = devices.removeValue(forKey: id)
        active = id == active ? nil : active
        await unit?.close()
        switch unit?.reading.failure {
        case let failure?: (owner ?? session)?.report(failure)
        case nil: break
        }
    }

    func withSuspendedWrites<Value: Sendable>(_ operation: () async throws(any Error) -> Value) async throws(any Error) -> Value {
        let result: Result<Value, any Error> = try await writes.withLock {
            input.suspend()
            await delivery?.suspend()
            let failures = await withTaskCancellationShield {
                await Array(
                    devices.values.async.map { unit -> DeviceError? in
                        do throws(DeviceError) {
                            try await unit.stopReporting()
                            return nil
                        } catch {
                            await unit.record(error)
                            return error
                        }
                    })
            }
            defer {
                await withTaskCancellationShield {
                    switch (session, delivery) {
                    case (let session?, let output?): await configure(session, output: output)
                    default: break
                    }
                }
            }
            switch DeviceError(failures) {
            case let error?: return .failure(error)
            case nil: return await Result(catching: operation)
            }
        }
        return try result.get()
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        let reports = session.devices.reports()
        let failures = session.devices.reportFailures()
        let timing = session.devices.timing
        let output = ScrollDelivery(input: input, capacity: timing.capacity)
        delivery = output
        screens = Display.screens()
        input.routes.store(.init(devices: [:], screens: screens, session: session), ordering: .releasing)
        await select(CGEvent(source: nil)?.location)
        let connections = session.devices.transitions().filter { @Sendable previous, current in !current.sameInputs(as: previous) }
        let policy = Observations { Policy(session) }
        await withDiscardingTaskGroup { group in
            group.addTask { await output.run(reports) }
            group.addTask { await failures.forEach { await output.lost($0.connectionID, error: $0.error) } }
            group.addTask { await output.frames.stream.forEach { await output.advance($0) } }
            group.addTask { [input] in await input.signals.stream.forEach { await output.drain() } }
            group.addTask { [input] in await input.observations.stream.forEach { await output.observe($0) } }
            group.addTask { await AsyncTimerSequence(interval: timing.confirmation, clock: SuspendingClock()).forEach { _ in await output.publish() } }
            group.addTask { @MainActor in
                let timer = AsyncTimerSequence(interval: timing.connection, clock: ContinuousClock())
                do { try await timer.forEach { _ async throws(CancellationError) in try await self.writes.withLock { await self.devices.values.async.forEach { await $0.maintain() } } } } catch {
                    session.report(error)
                }
            }
            group.addTask { @MainActor in
                let updates = output.changes.stream.coalesced(
                    by: { change -> Device.ID? in
                        switch change {
                        case .samples(let unit, _): unit.id
                        default: nil
                        }
                    }, limit: timing.capacity)
                await updates.forEach { await self.receive($0, in: session) }
            }
            group.addTask { @MainActor in
                do {
                    try await Display.changes().forEach { screens in
                        self.screens = screens
                        await self.select(CGEvent(source: nil)?.location, force: true)
                    }
                } catch { session.report(error) }
            }
            group.addTask { @MainActor in
                let revisions = merge(connections.map { _ in () }, policy.removeDuplicates().map { _ in () })
                await revisions.forEach { _ in self.requests.continuation.yield(()) }
            }
            group.addTask { @MainActor in
                do { try await self.requests.stream.forEach { _ async throws(CancellationError) in try await self.writes.withLock { await self.configure(session, output: output) } } } catch {
                    session.report(error)
                }
            }
        }
        self.session = nil
        input.suspend()
        link?.invalidate()
        link = nil
        await output.suspend()
        await withTaskCancellationShield {
            do {
                try await writes.withLock {
                    await devices.keys.async.forEach { await retire($0, reportingTo: session) }
                    delivery = nil
                }
            } catch { session.report(error) }
        }
    }

    private struct Policy: Equatable, Sendable {
        let profiles: Profiles
        let application: String?
        let keyboard: KeyboardSettings
        let timing: InputTiming
        let thumbs: Set<Device.ID>

        @MainActor init(_ session: Session) {
            let preferences = session.store.preferences
            let context = session.input.context
            let recording = session.input.recording != nil
            profiles = preferences.profiles
            keyboard = preferences.keyboard
            timing = preferences.input.timing
            application = context.application
            let rules = preferences.bindings.rules.filter(\.enabled)
            thumbs = Set(
                session.devices.all.compactMap { device -> Device.ID? in
                    switch device.hidpp {
                    case nil: return nil
                    case .some where recording: return device.id
                    case .some:
                        var current = context
                        current.device = device.id.rawValue
                        current.profile = preferences.profiles.profile(for: device.id)?.rawValue
                        let groups = rules.lazy.filter { $0.condition.matches(current) }
                        let matches = groups.flatMap(\.rows).contains { row in
                            row.enabled && row.trigger.leaves.contains(.wheel(.thumb)) && row.condition.matches(current)
                                && (row.disposition == .consume || row.disposition == .run && row.outputs.contains { $0.condition.matches(current) })
                        }
                        return matches ? device.id : nil
                    }
                })
        }
    }

    private func select(_ point: CGPoint?, force: Bool = false) async {
        let screen = point.flatMap { screens.display(at: $0, leaving: display?.id) } ?? display.flatMap { screens[id: $0.id] } ?? screens.first(where: \.isUsable)
        switch (display, screen) {
        case (let prior?, let next?) where !force && prior.id == next.id: return
        case (nil, nil): return
        default: display = screen
        }
        link?.invalidate()
        let generation = UUID()
        let frames = delivery?.frames.continuation
        let panel: NSScreen? = screen?.id.screen
        link = panel.map { screen in DisplayLink(on: screen, paused: true) { _, time in frames?.yield((generation, time)) } }
        await delivery?.attach(link, generation: generation)
        requests.continuation.yield(())
    }

    // --- [DEVICE SETTINGS]

    private func configure(_ session: Session, output: ScrollDelivery) async {
        let policy = Policy(session)
        application = policy.application
        let connected = session.devices.all.filter { $0.isPointing && $0.isConnected && $0.hardware?.switching != true }
        func senders(for device: Device) -> Set<UInt64> { device.serviceIDs.filter { session.devices.device(for: $0) == device.id } }
        func current(_ device: Device, _ unit: MotionDevice) -> Bool { device.sameInputs(as: session.devices.all[id: device.id]) && unit.senders == senders(for: device) }
        let retired = devices.values.filter { unit in connected[id: unit.device.id].map { unit.device.sameInputs(as: $0) && unit.senders == senders(for: $0) } != true }
        await retired.async.forEach { await retire($0.device.id) }
        let services = Result { () throws(PointerError) in try connected.allSatisfy { devices[$0.id] != nil } ? [] : PointerFilter.services() }
        var routes = input.routes.load(ordering: .acquiring)?.devices.filter { $0.value.contacts.live.load(ordering: .acquiring) } ?? [:]
        func publishRoutes() { input.routes.store(.init(devices: routes, screens: screens, session: session), ordering: .releasing) }
        publishRoutes()
        await connected.async.prefix { _ in !Task.isCancelled }.forEach { device in
            let id = device.id
            let unit = devices[id] ?? MotionDevice(device, senders: senders(for: device), timeout: session.devices.timing.request)
            switch devices[id] {
            case nil:
                devices[id] = unit
                switch services {
                case .success(let services): await unit.open(services: services, display: display)
                case .failure(let error):
                    unit.record(error)
                    await unit.open(services: [], display: display)
                }
            case .some: break
            }
            let reading = unit.reading
            var settings = PointerSettings.overrides(in: policy.profiles, for: id, application: policy.application, trackpad: reading.isTrackpad)
            settings.glide = settings.padScroll == .custom ? settings.glide ?? reading.systemGlide : nil
            switch devices[id] {
            case let live? where live === unit && !Task.isCancelled && current(device, unit): await unit.configure(settings, display: display)
            default: return
            }
            let claim = unit.diversion(binding: policy.thumbs.contains(id))
            @MainActor func install(_ claim: MotionDevice.Diversion) async throws(any Error) {
                try Task.checkCancellation()
                try DeviceError.require(current(device, unit), .staleTarget)
                let plan = try ScrollDelivery.Plan(unit, settings: settings, claim: claim)
                routes[id] = plan.unit
                publishRoutes()
                try await unit.install(plan, in: output)
            }
            do { try await install(claim) } catch {
                unit.record(error)
                do { try await unit.stopReporting() } catch { unit.record(error) }
                do { try await install(.init()) } catch { unit.record(error) }
            }
        }
    }

    // --- [READINGS]

    private func receive(_ change: ScrollDelivery.Change, in session: Session) async {
        func current(_ unit: MotionInput.Unit) -> MotionDevice? { devices[unit.id].flatMap { $0.contacts === unit.contacts ? $0 : nil } }
        switch change {
        case .used(let unit, let point) where current(unit) != nil:
            session.devices.used(unit.id)
            active = unit.id
            await select(point)
        case .samples(let unit, let project):
            switch current(unit) {
            case let device?:
                var reading = device.reading
                let rate = project(&reading)
                do {
                    try reading.updateCalibration(for: display, reportRate: rate)
                    try reading.seedCurves()
                } catch { reading.record(error) }
                let previous = device.reading
                device.reading = reading
                switch reading.observed {
                case previous.observed where previous.fineStepsPerNotch == reading.fineStepsPerNotch: break
                default: requests.continuation.yield(())
                }
            case nil: break
            }
        case .failed(let unit, let error) where current(unit) != nil:
            current(unit)?.record(error)
            session.report(error)
        case .lost(let unit, let boundary, let error):
            do {
                try await writes.withLock {
                    switch current(unit) {
                    case let device?:
                        device.record(error)
                        do { try await device.stopReporting(interruptedAt: boundary) } catch { device.record(error) }
                        requests.continuation.yield(())
                    case nil: break
                    }
                }
            } catch { session.report(error) }
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Device {
    fileprivate nonisolated func sameInputs(as other: Device?) -> Bool {
        switch other {
        case let other?:
            kind == other.kind && isConnected == other.isConnected && serviceIDs == other.serviceIDs && hardware?.switching == other.hardware?.switching && hidpp?.target == other.hidpp?.target
                && interfaces.mapValues(\.connectionID) == other.interfaces.mapValues(\.connectionID) && usages == other.usages
        case nil: false
        }
    }
}
