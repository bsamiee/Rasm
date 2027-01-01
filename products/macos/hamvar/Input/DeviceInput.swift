private import AsyncAlgorithms
private import Concurrency
private import CoreGraphics
private import CoreHID
private import Encoding
private import Foundation
private import HIDDevices
private import IdentifiedCollections
private import InputMapping
private import Observation
private import OrderedCollections
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

private nonisolated struct ControlRequest: Equatable, Sendable {
    private static let native: Set<UInt16> = [0x0050, 0x0051, 0x0052, 0x0053, 0x0056, 0x00C4]

    let target: HIDConnection.Target
    let controls: Set<UInt16>?
    let motion: Set<UInt16>

    init?(device: Device, preferences: Preferences, context: InputContext, recording: Bool) {
        switch device.hidpp {
        case let endpoint?: target = endpoint.target
        case nil: return nil
        }
        var current = context
        current.device = device.id.rawValue
        current.profile = preferences.profiles.profile(for: device.id)?.rawValue
        let groups = preferences.bindings.rules.lazy.filter { $0.enabled && $0.condition.matches(current) }
        let rows = groups.flatMap(\.rows).filter { row in
            row.enabled && row.condition.matches(current) && (row.disposition == .consume || row.disposition == .run && row.outputs.contains { $0.condition.matches(current) })
        }
        let requested = Set(rows.flatMap(\.trigger.controls)).subtracting(Self.native)
        controls = recording ? nil : requested
        motion = Set(
            rows.lazy.filter { row in
                row.outputs.contains { output in
                    switch output.phase {
                    case .left, .right, .up, .down, .changed: true
                    default: output.action == .ring
                    }
                }
            }.flatMap(\.trigger.controls)
        ).intersection(requested)
        switch controls {
        case let ids? where ids.isEmpty: return nil
        default: break
        }
    }

    @MainActor func install(on device: HIDPP.Device, for id: Device.ID, in session: Session) async throws(DeviceError) {
        let devices = session.devices
        let timeout = devices.timing.request
        let deadline = ContinuousClock.now + timeout
        let entries = try await device.controls(until: deadline)
        let eligible = entries.compactMap { devices.reading($0) }.filter { control in control.supports(.diverted) && !Self.native.contains(control.id) && controls?.contains(control.id) != false }
        let results = await Array(
            eligible.async.map { control -> Result<HIDPP.Reporting, DeviceError> in
                do throws(DeviceError) {
                    try DeviceError.checkCancellation()
                    let state = try await device.reporting(for: control, until: deadline)
                    try DeviceError.require(!state.diverted && !state.persistent && !Self.native.contains(state.remappedTo ?? control.id), .busy)
                    return .success(state)
                } catch { return .failure(error) }
            })
        let readings = results.compactMap { devices.reading($0) }
        try DeviceError.checkCancellation()
        let available = Set(readings.map(\.control.id))
        let changes = readings.map { state in
            let raw: Bool? = motion.contains(state.control.id) && state.control.supports(.rawXY) ? true : nil
            return HIDPP.Diversion.control(.init(diverted: true, rawXY: raw), expecting: state)
        }
        switch changes.first {
        case nil: return
        case .some:
            let reports = devices.reports()
            let router = session.input.router
            let actions = session.actions
            try await device.withReporting(changes, until: deadline, restorationTimeout: timeout) { ordinal async throws(DeviceError) in
                try await follow(reports, after: ordinal, for: id, available: available, router: router, actions: actions)
            }
        }
    }

    @concurrent private func follow(
        _ reports: AsyncStream<(id: Device.ID, event: HIDConnection.Event)>, after ordinal: UInt64, for id: Device.ID, available: Set<UInt16>, router: InputRouter, actions: Actions
    ) async throws(DeviceError) {
        var pressed: OrderedSet<UInt16> = []
        var existing: Set<UInt16> = []
        defer {
            let now = Duration.inputTime
            pressed.reversed().forEach { router.send(NormalizedInput(trigger: .control($0), edge: .cancel, timestamp: now, device: id.rawValue, instance: ordinal)) }
        }
        let stream = reports.compactMap { unit, event -> (HIDPP.Event.Kind, UInt64, Duration?)? in
            switch event.input {
            case .report(_, let stamp, let decoded?) where unit == id && decoded.target == target: (decoded.kind, event.ordinal, stamp.uptime(timebase: event.timebase))
            default: nil
            }
        }
        try await stream.forEach { kind, position, time async throws(DeviceError) in
            try DeviceError.checkCancellation()
            switch kind {
            case .pressed(let values) where position <= ordinal: existing = available.intersection(values)
            case .pressed(let values):
                existing.formIntersection(values)
                let current = OrderedSet(values.filter { available.contains($0) && !existing.contains($0) })
                let changed = pressed.symmetricDifference(current)
                switch changed.first {
                case nil: return
                case .some:
                    let timestamp = try DeviceError.require(time, or: .inputLost)
                    let flags = CGEventSource.flagsState(.combinedSessionState)
                    let location = CGEvent(source: nil)?.location
                    changed.forEach { code in
                        router.send(
                            NormalizedInput(
                                trigger: .control(code), edge: current.contains(code) ? .down : .up, timestamp: timestamp, device: id.rawValue, modifiers: flags, location: location, instance: ordinal)
                        )
                    }
                    pressed = current
                }
            case .xy(let x, let y) where position > ordinal && !pressed.isDisjoint(with: motion):
                let timestamp = try DeviceError.require(time, or: .inputLost)
                let movement = NormalizedInput(
                    trigger: .movement, edge: .change, timestamp: timestamp, device: id.rawValue, modifiers: CGEventSource.flagsState(.combinedSessionState), delta: SIMD2(Double(x), Double(y)),
                    instance: ordinal)
                _ = router.route(movement, intercept: actions.intercept)
            default: break
            }
        }
    }
}

private nonisolated struct ControllerAxes: Equatable, Sendable {
    let device: Device.ID
    let instance: UInt64
    let usages: [HIDConnection.Element.ID: HIDUsage]
    let relative: Set<HIDUsage>

    init(device: Device.ID, interface: Device.Interface) {
        self.device = device
        instance = interface.registryID
        usages = interface.usages
        let fields = interface.descriptor.fields.lazy.filter { $0.type == .input && $0.isRelative && !$0.isConstant }
        relative = Set(fields.flatMap { field in (0..<min(field.count, field.usageCount)).compactMap(field.usage(at:)) })
    }

    @concurrent func follow(_ reports: AsyncStream<(id: Device.ID, event: HIDConnection.Event)>, from connection: HIDConnection.ID, through router: InputRouter) async {
        var levels: [HIDConnection.Element.ID: Double] = [:]
        let input = reports.filter { $0.id == device && $0.event.connectionID == connection }.map(\.event)
        await input.prefix { _ in !Task.isCancelled }.forEach { event in
            switch event.input {
            case .elements(let values):
                let changes = values.compactMap { value -> NormalizedInput? in
                    switch (usages[value.id], value.logicalValue ?? value.integerValue, value.timestamp.uptime(timebase: event.timebase)) {
                    case (let usage?, let raw?, let time?):
                        let level = Double(raw)
                        let previous = levels.updateValue(level, forKey: value.id)
                        let delta = relative.contains(usage) ? level : level - (previous ?? level)
                        let vertical = usage == .genericDesktop(.y) || usage == .genericDesktop(.ry)
                        return delta == 0
                            ? nil
                            : usage.usage.map { code in
                                NormalizedInput(
                                    trigger: .axis(code), edge: .change, timestamp: time, device: device.rawValue, modifiers: CGEventSource.flagsState(.combinedSessionState),
                                    delta: vertical ? SIMD2(0, delta) : SIMD2(delta, 0), instance: instance)
                            }
                    default: return nil
                    }
                }
                changes.forEach { router.send($0) }
            case .seized, .unseized:
                levels.removeAll(keepingCapacity: true)
                router.cancel(device: device.rawValue)
            case .report: break
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputSession {
    func observeDevices(in session: Session) async {
        let devices = session.devices
        update { $0.present = Set(devices.all.lazy.filter { $0.connection == .connected }.map(\.id.rawValue)) }
        let transitions = devices.transitions().dropFirst(devices.all.count)
        await transitions.forEach { previous, current in
            let id = current.id.rawValue
            switch current.connection {
            case .connected where !self.context.present.contains(id): self.update { $0.present.insert(id) }
            case .nearby where self.context.present.contains(id), .away where self.context.present.contains(id):
                self.router.cancel(device: id)
                self.update { $0.present.remove(id) }
            default: break
            }
            let changes: [DeviceEvent] =
                switch (previous, current.connection) {
                case (let before?, _): before.events(to: current, settings: session.store.preferences.devices)
                case (nil, .connected): [.connected]
                case (nil, .nearby): [.nearby]
                case (nil, .away): []
                }
            let time = Duration.inputTime
            changes.forEach { self.router.send(NormalizedInput(trigger: .device($0), edge: .pulse, timestamp: time, device: id)) }
        }
    }

    func observeAxes(in session: Session) async {
        let devices = session.devices
        let controllers = Observations {
            let interfaces = devices.all.lazy.filter { $0.kind == .controller }.flatMap { device in
                device.interfaces.values.lazy.filter { !$0.usages.isEmpty }.map { ($0.connectionID, ControllerAxes(device: device.id, interface: $0)) }
            }
            return Dictionary(uniqueKeysWithValues: interfaces)
        }
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in await devices.observe(controllers) { connection, controller in await controller.follow(devices.reports(), from: connection, through: self.router) } }
            group.addTask { @MainActor in
                await devices.reportFailures().forEach { connection, error in
                    switch error {
                    case .inputLost where session.store.preferences.input.unstick:
                        let affected = devices.all.filter { $0.interfaces.values.contains { $0.connectionID == connection } }
                        affected.forEach { self.router.cancel(device: $0.id.rawValue) }
                    default: break
                    }
                }
            }
        }
    }

    func observeControls(in session: Session) async {
        let devices = session.devices
        let requests = Observations { () -> [Device.ID: ControlRequest] in
            let preferences = session.store.preferences
            let context = self.context
            let recording = self.recording != nil
            return Dictionary(
                uniqueKeysWithValues: devices.all.lazy.filter(\.isConnected).compactMap { device in
                    ControlRequest(device: device, preferences: preferences, context: context, recording: recording).map { (device.id, $0) }
                })
        }
        defer { await withTaskCancellationShield { await Array(self.controls.keys).async.forEach { await self.release($0) } } }
        let empty: [Device.ID: ControlRequest] = [:]
        await chain(CollectionOfOne(empty).async, requests.removeDuplicates()).adjacentPairs().forEach { previous, next in
            let changed = Set(previous.keys).union(next.keys).filter { previous[$0] != next[$0] }
            await changed.async.forEach { id in
                await self.release(id)
                switch (next[id], devices.all[id: id]?.hidpp) {
                case (let request?, let device?) where request.target == device.target && !Task.isCancelled:
                    self.controls[id] = Task {
                        do throws(DeviceError) { try await request.install(on: device, for: id, in: session) } catch .cancelled, .staleTarget, .closed, .missingFeature, .unsupportedRoute {} catch {
                            devices.report(error)
                        }
                    }
                default: break
                }
            }
        }
    }

    func release(_ id: Device.ID) async {
        switch controls[id] {
        case let current?:
            current.cancel()
            await withTaskCancellationShield { await current.value }
            switch controls[id] {
            case let live? where live == current: controls[id] = nil
            default: break
            }
        case nil: break
        }
    }
}

extension Device {
    fileprivate func events(to current: Self, settings: DeviceSettings) -> [DeviceEvent] {
        let presence: [DeviceEvent] =
            switch (connection, current.connection) {
            case (.away, .connected), (.nearby, .connected): [.connected]
            case (.away, .nearby): [.nearby]
            case (.connected, .nearby): [.disconnected, .nearby]
            case (.connected, .away): [.disconnected]
            default: []
            }
        let worn: DeviceEvent? = isWorn == current.isWorn ? nil : current.isWorn.map { $0 ? .worn : .removed }
        let host: DeviceEvent? = hosts != nil && current.hosts != nil && hosts?.current != current.hosts?.current ? .hostChanged : nil
        let mode: DeviceEvent? = onboard != nil && current.onboard != nil && onboard?.mode != current.onboard?.mode ? .modeChanged : nil
        let low = current.batteries.contains { sample in
            let limit = settings.alerts(for: id, battery: sample).low ?? sample.lowWarningLevel
            return switch (limit, reading(for: sample.part)) {
            case (let mark?, let previous?) where !sample.isStale && !previous.isStale: previous.level > mark && sample.level <= mark
            default: false
            }
        }
        return presence + [worn, host, mode, low ? .lowBattery : nil].compactMap(\.self)
    }
}
