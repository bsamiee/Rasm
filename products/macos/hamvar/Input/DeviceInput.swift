private import AsyncAlgorithms
private import CasePathsCore
private import Concurrency
private import CoreGraphics
private import CoreHID
private import Encoding
private import Files
private import Foundation
private import HIDDevices
private import IdentifiedCollections
private import InputMapping
private import Observation
private import Pointer
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

private nonisolated struct ControlRequest: Equatable, Sendable {
    let target: HIDConnection.Target
    let controls: Set<HIDPP.Control.ID>?
    let motion: Set<HIDPP.Control.ID>

    init?(_ device: Device, preferences: Preferences, context: RuleContext, isRecording: Bool) {
        var current = context
        current.device = device.id.rawValue
        current.profile = preferences.profiles.profile(for: device.id)?.rawValue
        let rows = preferences.snapshot.activeBindings(in: current).map(\.binding).filter { row in
            row.disposition == .consume || row.disposition == .run && row.outputs.contains { $0.condition.matches(current) }
        }
        let moving = rows.filter { row in row.outputs.contains { $0.phase.directsMotion || $0.action == .radialMenu } }
        func controls(of rows: [TriggerBinding<ActionValue>]) -> Set<HIDPP.Control.ID> { Set(rows.lazy.flatMap(\.trigger.controls).map(HIDPP.Control.ID.init(rawValue:)).filter { !$0.isNative }) }
        let requested = controls(of: rows)
        switch device.hidpp?.target {
        case let target? where isRecording || !requested.isEmpty: (self.target, self.controls, motion) = (target, isRecording ? nil : requested, controls(of: moving))
        default: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputSession {

    // --- [DEVICES]

    func observeDevices(in session: Session) async {
        let devices = session.devices
        let connected = devices.all.filter(\.isConnected)
        update { context in
            context.present = Set(connected.map(\.id.rawValue))
            context.devices = Dictionary(uniqueKeysWithValues: connected.map { ($0.id.rawValue, $0.facts) })
        }
        await devices.changes.stream().forEach { previous, current in
            let id = current.id.rawValue
            let currentContext = self.router.setPresence(of: id, isConnected: current.isConnected)
            self.update { context in
                context.present = currentContext.present
                context.devices[id] = current.isConnected ? current.facts : nil
            }
            let changes: [DeviceEvent] =
                switch (previous, current.connection) {
                case (let before?, _): before.events(to: current, settings: session.store.devices)
                case (nil, .connected): [.connected]
                case (nil, .nearby): [.nearby]
                case (nil, .away): []
                }
            let time = Duration.inputTime
            changes.forEach { change in self.router.route(PhysicalEvent(trigger: .device(change), edge: .pulse, timestamp: time, device: id)) }
        }
    }

    // --- [AXES]

    func observeAxes(in session: Session) async {
        let devices = session.devices
        await withDiscardingTaskGroup { group in
            group.addTask { [router] in await devices.axes.stream().forEach { device, instance, sample in sample.events(from: device, instance: instance).forEach { event in router.route(event) } } }
            group.addTask { @MainActor in
                await devices.failures.stream().forEach { connection, error in
                    let isInterrupted = error.is(\.accessChanged) || error == .inputLost && session.store.input.unstick
                    let affected = devices.all.filter { row in isInterrupted && row.interfaces.values.contains { $0.connectionID == connection } }
                    affected.forEach { row in self.router.cancel(device: row.id.rawValue) }
                }
            }
        }
    }

    // --- [CONTROLS]

    func observeControls(in session: Session) async {
        let devices = session.devices
        let requests = Observations { () -> [Device.ID: ControlRequest] in
            let (preferences, context, isRecording) = (session.store.value, self.context, self.recording != nil)
            return Dictionary(
                uniqueKeysWithValues: devices.all.lazy.filter(\.isConnected).compactMap { device in
                    ControlRequest(device, preferences: preferences, context: context, isRecording: isRecording).map { (device.id, $0) }
                })
        }
        await requests.removeDuplicates().forEachKeyed { @MainActor [self] id, request in
            let current = Task { await follow(request, from: id, in: session) }
            controls[id] = current
            await withTaskCancellationHandler {
                await current.value
            } onCancel: {
                current.cancel()
            }
            controls[id] = nil
            do { try await Task.waitForCancellation() } catch { return }
        }
    }

    func release(_ id: Device.ID) async {
        let current = controls[id]
        current?.cancel()
        await withTaskCancellationShield { await current?.value }
    }

    private func follow(_ request: ControlRequest, from id: Device.ID, in session: Session) async {
        let devices = session.devices
        do throws(DeviceError) {
            let device = try DeviceError.require(devices.all[id: id]?.hidpp.flatMap { device in device.target == request.target ? device : nil }, or: .staleTarget)
            let inputs = device.diverted(request.controls, tracking: request.motion, timeout: devices.timing.request)
            try await route(inputs, from: id, intercept: session.actions.intercept, report: { error in session.report(error) })
        } catch .cancelled, .staleTarget, .closed, .missingFeature, .unsupportedRoute { return } catch { session.report(error) }
    }

    @concurrent private nonisolated func route(
        _ inputs: some AsyncSequence<HIDPP.Input, DeviceError> & Sendable, from device: Device.ID, intercept: @Sendable (PhysicalEvent) -> Bool, report: @MainActor (any Error) -> Void
    ) async throws(DeviceError) {
        let instance = UInt64.random(in: 0...(.max))
        try await inputs.forEach { input async throws(DeviceError) in
            switch (input.action, input.event(from: device, instance: instance)) {
            case (.refused(_, let error), _): await report(error)
            case (.moved, let event?): _ = intercept(event) ? .consume : router.route(event)
            case (_, let event?): _ = router.route(event)
            case (_, nil): return
            }
        }
    }
}

nonisolated extension MotionDecoder.Sample {
    fileprivate func events(from device: Device.ID, instance: UInt64) -> [PhysicalEvent] {
        let modifiers = CGEventSource.flagsState(.combinedSessionState)
        return deltas.compactMap { usage, delta in
            let isVertical = usage == .genericDesktop(.y) || usage == .genericDesktop(.ry)
            return usage.usage.map { code in
                PhysicalEvent(
                    trigger: .axis(code), edge: .change, timestamp: timestamp, device: device.rawValue, modifiers: modifiers, delta: isVertical ? SIMD2(0, Double(delta)) : SIMD2(Double(delta), 0),
                    instance: instance, integerValue: Int(clamping: delta))
            }
        }
    }
}

nonisolated extension HIDPP.Input {
    fileprivate func event(from device: Device.ID, instance: UInt64) -> PhysicalEvent? {
        let input: (trigger: Trigger, edge: PhysicalEvent.Edge, delta: SIMD2<Double>)? =
            switch action {
            case .pressed(let control): (.control(control.rawValue), .down, .zero)
            case .released(let control): (.control(control.rawValue), .up, .zero)
            case .cancelled(let control): (.control(control.rawValue), .cancel, .zero)
            case .moved(let distance): (.movement, .change, SIMD2(Double(distance.x), Double(distance.y)))
            case .refused: nil
            }
        return input.map { trigger, edge, delta in
            PhysicalEvent(
                trigger: trigger, edge: edge, timestamp: timestamp, device: device.rawValue, modifiers: CGEventSource.flagsState(.combinedSessionState), delta: delta,
                location: edge == .change ? nil : CGEvent(source: nil)?.location, instance: instance)
        }
    }
}

extension Device {
    fileprivate var facts: RuleContext.Device { .init(interfaces: identities, isBuiltInKeyboard: entry.isBuiltIn && entry.kind == .keyboard) }

    fileprivate func events(to current: Self, settings: DeviceSettings) -> [DeviceEvent] {
        let presence: [DeviceEvent] =
            switch (entry.connection, current.connection) {
            case (.away, .connected), (.nearby, .connected): [.connected]
            case (.away, .nearby): [.nearby]
            case (.connected, .nearby): [.disconnected, .nearby]
            case (.connected, .away): [.disconnected]
            default: []
            }
        let worn: DeviceEvent? = entry.isWorn == current.isWorn ? nil : current.isWorn.map { $0 ? .worn : .removed }
        let host: DeviceEvent? = hosts != nil && current.hosts != nil && hosts?.current != current.hosts?.current ? .hostChanged : nil
        let mode: DeviceEvent? = onboard != nil && current.onboard != nil && onboard?.mode != current.onboard?.mode ? .modeChanged : nil
        let low = current.batteries.contains { sample in settings.alerts(for: id, battery: sample).crossing(from: reading(for: sample.part), to: sample) == .low }
        return presence + [worn, host, mode, low ? .lowBattery : nil].compactMap(\.self)
    }
}
