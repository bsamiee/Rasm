internal import AsyncAlgorithms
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
internal import Tagged
internal import Trackpad
internal import WindowControl
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct Attachment: Equatable, Sendable {
    let id: Device.ID
    let isTrackpad: Bool
    let senders: Set<UInt64>
    let registryIDs: Set<UInt64>
    let connections: Set<HIDConnection.ID>
    let mouse: HIDPP.Device?

    @MainActor init(_ device: Device, in devices: Devices) {
        (id, isTrackpad, mouse) = (device.id, device.kind == .trackpad, device.hidpp)
        (senders, registryIDs) = (device.serviceIDs.filter { sender in devices.device(for: sender) == device.id }, device.registryIDs)
        connections = Set(device.interfaces.values.map(\.connectionID))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.id, lhs.isTrackpad, lhs.senders, lhs.registryIDs, lhs.connections, lhs.mouse?.target) == (rhs.id, rhs.isTrackpad, rhs.senders, rhs.registryIDs, rhs.connections, rhs.mouse?.target)
    }
}

@MainActor @Observable final class Motion {
    nonisolated struct Reading: Identifiable, Sendable {
        enum Source: Hashable, Sendable {
            case tracking
            case scrolling
            case hardware
            case trackpad
            case delivery

            init(_ subject: PointerFilter.Subject) { self = subject == .tracking ? .tracking : .scrolling }
        }

        let id: Device.ID
        var response: PointerResponse
        var presses: PressMeasurement.Reading?
        private(set) var trackpad: HeldSettings<TrackpadSettings.Snapshot>?
        private(set) var observed = PointerSettings()
        private(set) var failures: [Source: any Error] = [:]

        init(id: Device.ID, response: PointerResponse) { (self.id, self.response) = (id, response) }

        var wasReplaced: Bool { response.wasReplaced || trackpad?.replaced != nil }

        mutating func record(_ error: (any Error)?, from source: Source) { failures[source] = error.flatMap { error in error.isCancellation ? nil : error } }

        mutating func receive(_ result: Result<HeldSettings<PointerFilter.Snapshot>, PointerError>, for subject: PointerFilter.Subject) {
            response[subject] = result.success ?? response[subject]
            record(result.failure, from: Source(subject))
        }

        mutating func receive(_ hardware: PointerHardware, _ error: DeviceError?) {
            response.hardware = hardware
            record(error, from: .hardware)
        }

        mutating func receive(_ result: Result<PointingDevice.Measured, any Error>) {
            let measured = result.success
            presses = response.isTrackpad ? measured?.presses ?? presses : nil
            let applied = Result { () throws(PointerError) in try response.receive(measured?.pointer ?? response.measured) }
            record(result.failure ?? applied.failure, from: .delivery)
        }

        mutating func receive(_ result: Result<HeldSettings<TrackpadSettings.Snapshot>, TrackpadError>) {
            trackpad = result.success ?? trackpad
            record(result.failure, from: .trackpad)
        }

        mutating func observe() {
            func settings(_ subject: PointerFilter.Subject, along axis: WheelEvent.Axis = .vertical) -> ResponseSettings {
                let reading = Result { () throws(PointerError) in try response.observed(subject, along: axis) }
                failures[Source(subject)] = failures[Source(subject)] ?? reading.failure
                return reading.success ?? ResponseSettings()
            }
            (observed.trackpad, observed.hardware) = (trackpad?.original.driver ?? TrackpadSettings(), response.hardware.observed)
            switch response.destination {
            case .trackpad: (observed.padTracking, observed.padScroll) = (settings(.tracking), settings(.scrolling))
            case .mouse, .shared: (observed.tracking, observed.wheel, observed.thumb) = (settings(.tracking), settings(.scrolling), settings(.scrolling, along: .horizontal))
            }
        }
    }

    private nonisolated struct Request: Equatable, Sendable {
        let settings: ResponseSettings
        let application: String?
        let resolution: Double?
        let density: Double?
        let scale: Double?
    }

    nonisolated static let tag = Int64.random(in: 1...Int64.max)
    nonisolated static let pointsPerLine = CGEventSource.pointsPerLine()
    nonisolated static let minimumLines = 1 / pointsPerLine
    private nonisolated let input = PointingInput<ActionValue>(capacity: HIDConnection.Selection().capacity, taggedWith: Motion.tag, pointsPerLine: Motion.pointsPerLine)
    private let suspensions = AsyncLock<Never>()
    @ObservationIgnored private weak var session: Session?
    private var screens: [Display] = []
    private var display: Display?
    private var devices: [Device.ID: (attachment: Attachment, device: PointingDevice)] = [:]
    private var diverting: Set<Device.ID> = []
    private var released: [Device.ID: Attachment] = [:]
    private var isSuspended = false
    private(set) var readings: [Device.ID: Reading] = [:]
    private(set) var active: Device.ID?

    var application: String? { session?.input.context.application }
    nonisolated var filter: WindowController.InputFilter { input.filter }
    nonisolated func observeContacts(_ observation: WindowController.ContactObservation) { input.observe(observation) }

    func replay(_ event: PhysicalEvent, opening: PhysicalEvent) { do throws(PointerError) { try input.replay(event, opening: opening) } catch { session?.report(error) } }

    // --- [SUSPENSION]

    func release(_ id: Device.ID) async {
        released[id] = devices[id]?.attachment
        defer { released[id] = nil }
        await settled { [self] in devices[id] == nil }
    }

    func withSuspendedWrites<Value: Sendable>(_ operation: () async throws(any Error) -> Value) async throws(any Error) -> Value {
        try await suspensions.withLock { () async -> Result<Value, any Error> in
            isSuspended = true
            defer { isSuspended = false }
            await settled { [self] in diverting.isEmpty }
            return await Result(catching: operation)
        }.get()
    }

    private func settled(_ isSettled: @escaping @MainActor @Sendable () -> Bool) async {
        await withTaskCancellationShield { extendLifetime(await Observations { isSettled() }.first { isSettled in isSettled }) }
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        screens = Display.screens()
        select(CGEvent(source: nil)?.location)
        let attachments = Observations { [self] () -> [Device.ID: Attachment] in
            let pointing = session.devices.all.filter { $0.isPointing && $0.isConnected && $0.hardware?.switching != true }
            return Dictionary(
                uniqueKeysWithValues: pointing.compactMap { device in
                    let attachment = Attachment(device, in: session.devices)
                    return released[device.id] == attachment ? nil : (device.id, attachment)
                })
        }
        let routes = Observations { [self] () -> PointingInput<ActionValue>.Routes? in
            let keyboard = session.store.keyboard
            let excluded = session.devices.all.lazy.filter { device in device.kind == .keyboard && !keyboard[device.id].enabled }.flatMap(\.serviceIDs)
            return isSuspended
                ? nil
                : .init(
                    devices.values.map(\.device), screens: screens, router: session.input.router, usesKeys: keyboard.keysWithoutDevice, excludedKeyboards: Set(excluded),
                    menu: session.actions.menu.input.intercept, media: session.indicators.keys.intercept, isVirtual: session.keyboard.isVirtual)
        }
        await withDiscardingTaskGroup { group in
            group.addTask { await attachments.removeDuplicates().forEachKeyed { _, attachment in await self.follow(attachment, in: session) } }
            group.addTask { [input] in await routes.forEach { routes in input.store(routes) } }
            group.addTask { @MainActor in
                do throws(DesktopError) {
                    try await Display.changes().forEach { screens in
                        self.screens = screens
                        self.select(CGEvent(source: nil)?.location)
                    }
                } catch { session.report(error) }
            }
        }
        input.store(nil)
        (active, self.session) = (nil, nil)
    }

    private func use(_ id: Device.ID) {
        active = id
        session?.devices.used(id)
    }

    private func select(_ location: CGPoint?) {
        display = location.flatMap { location in screens.display(at: location, leaving: display?.id) } ?? display.flatMap { prior in screens[id: prior.id] } ?? screens.first(where: \.isUsable)
        readings.keys.forEach(measure)
    }

    private func measure(_ id: Device.ID) {
        readings[id]?.response.pointsPerMillimeter = display?.configuration.pointsPerMillimeter
        readings[id]?.response.backingScale = display?.effectiveScale
    }

    private func edit(_ id: Device.ID, _ change: (inout Reading) -> Void) {
        readings[id] = readings[id].map { reading in
            var reading = reading
            change(&reading)
            reading.observe()
            return reading
        }
    }

    // --- [DEVICES]

    @concurrent private nonisolated static func open(
        _ attachment: Attachment, reportingStepsAlong axes: WheelEvent.Axes, capacity: Int
    ) async throws(any Error) -> (device: PointingDevice, filters: [(subject: PointerFilter.Subject, filter: PointerFilter)]) {
        let services = try PointerFilter.services().filter { service in service.id.map(attachment.senders.contains) == true }
        let filters = try PointerFilter.Subject.allCases.compactMap { subject in try PointerFilter.Service.filter(of: subject, among: services).map { filter in (subject, filter) } }
        let pads = try attachment.isTrackpad ? MultitouchDevice.attached() : []
        let matches = pads.filter { pad in pad.registryID.map(attachment.registryIDs.contains) == true || pad.senderID.map(attachment.senders.contains) == true }
        return (
            try PointingDevice(
                id: attachment.id.rawValue, senders: attachment.senders, isTrackpad: attachment.isTrackpad, taggedWith: tag, pad: matches.count == 1 ? matches.first : nil, reportingStepsAlong: axes,
                pointsPerLine: pointsPerLine, capacity: capacity), filters
        )
    }

    private func follow(_ attachment: Attachment, in session: Session) async {
        let (id, timing) = (attachment.id, session.devices.timing)
        let usages = Set(attachment.connections.flatMap { connection in session.devices.decoders[connection]?.usages ?? [] })
        let reported = WheelEvent.Axes(horizontal: usages.contains(.consumer(.acPan)), vertical: usages.contains(.genericDesktop(.wheel)))
        do {
            let (device, filters) = try await Self.open(attachment, reportingStepsAlong: reported, capacity: timing.capacity)
            readings[id] = Reading(id: id, response: try PointerResponse(attachment.isTrackpad ? .trackpad : .mouse, pointsPerLine: Self.pointsPerLine))
            devices[id] = (attachment, device)
            measure(id)
            await hold(device, of: attachment, through: filters, in: session)
            input.remove(device)
        } catch { session.report(error) }
        readings[id]?.failures.values.forEach(session.report)
        (devices[id], readings[id], active) = (nil, nil, active == id ? nil : active)
    }

    private func hold(_ device: PointingDevice, of attachment: Attachment, through filters: [(subject: PointerFilter.Subject, filter: PointerFilter)], in session: Session) async {
        let (id, timeout, interval) = (attachment.id, session.devices.timing.request, session.devices.timing.confirmation)
        let samples = session.devices.axes.stream().filter { @Sendable sample in sample.id == id }
        let configurations = Observations { [self] in configuration(for: id, in: session) }.compacted().removeDuplicates()
        let trackpad = Observations { [self] in trackpadSettings(for: id, in: session) }.compacted().removeDuplicates()
        let hardware = Observations { [self] in settings(for: id, in: session)?.hardware }.compacted()
        let events = session.devices.events.stream().filter { @Sendable event in event.id == id }.map { @Sendable event in event.event }
        let (diversions, diversion) = AsyncStream<[Device.ID: PointingDevice.Diversion]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        await withDiscardingTaskGroup { group in
            filters.forEach { subject, filter in
                let requests = self.requests(for: subject, of: id, in: session)
                group.addTask { await filter.hold(subject, to: requests) { held in await self.edit(id) { reading in reading.receive(held, for: subject) } } }
            }
            group.addTask {
                await device.pad?.hold(trackpad) { held in
                    device.setThresholds(held.success?.live.driver)
                    await self.edit(id) { reading in reading.receive(held) }
                }
            }
            group.addTask { await attachment.mouse?.hold(hardware, rechecking: events, timeout: timeout) { hardware, error in await self.edit(id) { reading in reading.receive(hardware, error) } } }
            group.addTask { @MainActor in await diversions.forEachKeyed { _, diversion in await self.divert(diversion, device, of: attachment, timeout: timeout, in: session) } }
            group.addTask {
                await configurations.forEach { configuration in
                    device.apply(configuration)
                    diversion.yield(configuration.diversion.map { diversion in [id: diversion] } ?? [:])
                }
            }
            group.addTask { @MainActor in await Observations { [self] in display?.id }.removeDuplicates().forEachLatest { screen in await device.draw(on: screen) } }
            group.addTask { await samples.forEach { sample in device.receive(sample.sample) } }
            group.addTask { @MainActor in
                await device.activity.forEach { location in
                    self.use(id)
                    self.select(location)
                }
            }
            group.addTask { await device.failures.forEach { error in await self.edit(id) { reading in reading.record(error, from: .delivery) } } }
            group.addTask { await device.updates.forEach { _ in await self.publish(device, after: interval) } }
        }
    }

    private func publish(_ device: PointingDevice, after interval: Duration) async {
        let id = Device.ID(rawValue: device.id)
        use(id)
        let outcome = await Result {
            try await Task.sleep(for: interval)
            return try device.measured(at: .inputTime)
        }
        edit(id) { reading in reading.receive(outcome) }
    }

    // --- [REQUESTS]

    private func settings(for id: Device.ID, in session: Session) -> PointerSettings? {
        isSuspended ? nil : PointerSettings(in: session.store.profiles, for: id, application: session.input.context.application)
    }

    private func trackpadSettings(for id: Device.ID, in session: Session) -> TrackpadSettings? {
        settings(for: id, in: session).map { settings in
            var trackpad = settings.trackpad
            trackpad.usesMomentumScroll = settings.padScroll.path == .custom ? nil : trackpad.usesMomentumScroll
            return trackpad
        }
    }

    private func requests(
        for subject: PointerFilter.Subject, of id: Device.ID, in session: Session
    ) -> some AsyncSequence<@Sendable (PointerFilter.Snapshot) throws(PointerError) -> PointerFilter.Change?, Never> & Sendable {
        Observations { [self] in
            switch (settings(for: id, in: session), readings[id]?.response) {
            case (let settings?, let response?):
                Request(
                    settings: settings.response(for: subject, isTrackpad: response.isTrackpad), application: session.input.context.application, resolution: response.hardware.observed.dpi,
                    density: response.pointsPerMillimeter, scale: response.backingScale)
            default: nil
            }
        }.compacted().removeDuplicates().compactMap { [weak self] request in await self?.readings[id]?.response.request(for: subject, request.settings) }
    }

    private func isThumbBound(_ id: Device.ID, in session: Session) -> Bool {
        var context = session.input.context
        (context.device, context.profile) = (id.rawValue, session.store.profiles.profile(for: id)?.rawValue)
        return session.input.recording != nil
            || session.store.snapshot.activeBindings(in: context).lazy.map(\.binding).filter { binding in binding.trigger.leaves.contains(.wheel(.depth)) }.contains { binding in
                binding.disposition == .consume || binding.disposition == .run && binding.outputs.contains { output in output.condition.matches(context) }
            }
    }

    private func configuration(for id: Device.ID, in session: Session) -> PointingDevice.Configuration? {
        switch (settings(for: id, in: session), readings[id]?.response) {
        case (let settings?, let response?) where response.isTrackpad:
            PointingDevice.Configuration(
                delivery: .init(
                    axes: settings.axes, conversion: settings.conversion, horizontal: settings.padScroll.direction, vertical: settings.padScroll.direction, depth: settings.padScroll.direction,
                    transform: settings.wheelTransform ?? .init(), momentum: settings.padScroll.path == .custom ? settings.padScroll.duration ?? response.measured.timeConstant : nil),
                tapDuration: session.store.input.timing.tapAlone)
        case (let settings?, let response?): configuration(settings, response, isThumbBound: isThumbBound(id, in: session))
        default: isSuspended ? PointingDevice.Configuration() : nil
        }
    }

    private func configuration(_ settings: PointerSettings, _ response: PointerResponse, isThumbBound: Bool) -> PointingDevice.Configuration {
        let hardware = response.hardware
        let usesThumb = hardware.thumbwheel == nil ? settings.thumb.requiresPosting : settings.thumb.path == .custom || isThumbBound
        let channels: [WheelEvent.Axis: ResponseSettings?] = [
            .vertical: settings.wheel.requiresPosting ? settings.wheel : nil, .horizontal: usesThumb ? settings.thumb.merging(.init(speed: settings.wheel.speed)) : nil
        ]
        return PointingDevice.Configuration(
            response,
            delivery: .init(
                axes: settings.axes, conversion: settings.conversion, horizontal: settings.thumb.direction, vertical: settings.wheel.direction, transform: settings.wheelTransform ?? .init()),
            channels: channels.compactMapValues(\.self), diverting: .init(horizontal: hardware.thumbwheel != nil, vertical: hardware.wheel != nil))
    }

    private func divert(_ diversion: PointingDevice.Diversion, _ device: PointingDevice, of attachment: Attachment, timeout: Duration, in session: Session) async {
        let id = attachment.id
        let events = session.devices.events.stream().filter { @Sendable event in event.id == id }.map { @Sendable event in event.event }
        diverting.insert(id)
        defer { diverting.remove(id) }
        do throws(DeviceError) {
            try await attachment.mouse?.withDivertedWheels(
                diversion.axes, usesFineSteps: diversion.usesFineSteps, reading: DeviceError.require(readings[id]?.response.hardware, or: .staleTarget), from: events, timeout: timeout,
                onChange: device.setDiverted, onTurn: { [input] turn in device.receive(turn, from: .current, trigger: turn.axis == .horizontal ? .depth : nil) { event in input.accepts(event) } })
        } catch { edit(id) { reading in reading.record(error, from: .delivery) } }
    }
}
