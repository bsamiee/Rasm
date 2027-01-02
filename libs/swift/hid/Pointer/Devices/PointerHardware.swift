internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import HIDDevices
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerHardware: Sendable {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Settings: Codable, Equatable, Sendable {
        public var dpi: Double?
        public var reportInterval: UInt8?
        public var ratchet: HIDPP.SmartShift.Mode?
        public var release: HIDPP.SmartShift.Threshold?
        public var torque: UInt8?

        public func merging(_ base: Self) -> Self {
            Self(dpi: dpi ?? base.dpi, reportInterval: reportInterval ?? base.reportInterval, ratchet: ratchet ?? base.ratchet, release: release ?? base.release, torque: torque ?? base.torque)
        }
    }

    struct Claim<Value: Equatable & Sendable>: Equatable, Sendable {
        let original: Value
        let installed: Value
        var pending: Value?

        func owns(_ live: Value) -> Bool { live == installed || live == pending }

        static func settling(_ live: Value, requesting requested: Value? = nil, prior: Self?, observed: Value?) -> Self? {
            let held = prior.flatMap { claim in claim.owns(live) && claim.original != live ? claim : nil }
            let original = held?.original ?? live
            return switch (requested, observed) {
            case (let value?, nil) where value != live: Self(original: original, installed: live, pending: value)
            case (let value?, let applied?) where value == applied && value != live: value == original ? nil : Self(original: original, installed: value)
            default: observed == nil || observed == live ? held : nil
            }
        }
    }

    public static let releaseThresholds = (UInt8.min...UInt8.max).compactMap(HIDPP.SmartShift.Threshold.init(rawValue:))

    public private(set) var sensors: [HIDPP.Sensor] = []
    public private(set) var wheel: HIDPP.Wheel?
    public private(set) var thumbwheel: HIDPP.Thumbwheel?
    public private(set) var shift: HIDPP.SmartShift?
    public private(set) var interval: HIDPP.ReportInterval?
    public private(set) var wasReplaced = false

    public init() {}

    public var observed: Settings {
        Settings(dpi: sensors.first.map { sensor in Double(sensor.current) }, reportInterval: interval?.active, ratchet: shift?.mode, release: shift?.active, torque: shift?.torque)
    }

    public var releaseRates: [Double] { shift?.active == nil ? [] : Self.releaseThresholds.compactMap(stepRate(of:)) }

    public func stepRate(of threshold: HIDPP.SmartShift.Threshold) -> Double? { threshold.turnsPerSecond.flatMap { turns in stepsPerTurn(along: .vertical).map { steps in turns * steps } } }

    public func stepsPerTurn(along axis: WheelEvent.Axis) -> Double? {
        let steps =
            switch axis {
            case .vertical: wheel?.ratchetsPerTurn.map(Double.init)
            case .horizontal: thumbwheel.map { wheel in Double(wheel.nativeCountsPerTurn) }
            case .depth: Double?.none
            }
        return steps.flatMap { steps in steps > 0 ? steps : nil }
    }

    // --- [HOLDING]

    private struct Outcome<State, Value: Equatable & Sendable> {
        let state: State
        let claim: Claim<Value>?
        var wasReplaced = false
        var failure: DeviceError?
    }

    private enum Part: CaseIterable {
        case resolution
        case ratchet
        case interval
    }

    fileprivate struct Hold {
        let mouse: HIDPP.Device
        let timeout: Duration
        private(set) var hardware = PointerHardware()
        private(set) var settings = Settings()
        private var resolutions: [UInt8: Claim<UInt16>] = [:]
        private var interval: Claim<UInt8>?
        private var ratchet: Claim<HIDPP.SmartShift.Mode>?
        private var release: Claim<HIDPP.SmartShift.Threshold>?
        private var stored: Claim<HIDPP.SmartShift.Threshold>?
        private var torque: Claim<UInt8>?

        init(_ mouse: HIDPP.Device, timeout: Duration) { (self.mouse, self.timeout) = (mouse, timeout) }

        private var deadline: ContinuousClock.Instant { .now.advanced(by: timeout) }

        mutating func open() async throws(DeviceError) {
            let (count, wheel, thumbwheel, shift, interval) = try await mouse.read(
                HIDPP.sensorCount, HIDPP.highResolutionWheel(), HIDPP.thumbwheel, HIDPP.smartShift, HIDPP.reportInterval, timeout: timeout)
            let indices: Range<UInt8> = 0..<(count.success ?? 0)
            let sensors: [Result<HIDPP.Sensor, DeviceError>] = await Array(
                indices.async.map { [mouse, deadline] index in await Result { () async throws(DeviceError) in try await mouse.read(HIDPP.sensor(at: index), until: deadline) } })
            (hardware.wheel, hardware.thumbwheel, hardware.shift, hardware.interval) = (wheel.success, thumbwheel.success, shift.success, interval.success)
            hardware.sensors = sensors.compactMap(\.success)
            let devices: [DeviceError?] = [count.failure, wheel.failure, thumbwheel.failure, shift.failure, interval.failure]
            let failures = devices + sensors.map(\.failure)
            try DeviceError(failures.map { failure in failure?.isMissingFeature == true ? nil : failure })?.raise()
        }

        mutating func receive(_ next: Settings) async throws(DeviceError) {
            settings = next
            hardware.wasReplaced = false
            var failures: [DeviceError?] = []
            await Part.allCases.filter(isHeld).async.forEach { part in failures.append(await DeviceError.failure { () async throws(DeviceError) in try await hold(part) }) }
            try DeviceError(failures)?.raise()
        }

        // --- [FIELDS]

        private func isHeld(_ part: Part) -> Bool {
            switch part {
            case .resolution: !hardware.sensors.isEmpty && (settings.dpi != nil || !resolutions.isEmpty)
            case .ratchet: hardware.shift != nil && (settings.ratchet != nil || settings.release != nil || settings.torque != nil || ratchet != nil || release != nil || stored != nil || torque != nil)
            case .interval: hardware.interval != nil && (settings.reportInterval != nil || interval != nil)
            }
        }

        private mutating func hold(_ part: Part) async throws(DeviceError) {
            switch part {
            case .resolution:
                var failures: [DeviceError?] = []
                await hardware.sensors.indices.async.forEach { position in failures.append(await DeviceError.failure { () async throws(DeviceError) in try await holdSensor(at: position) }) }
                try DeviceError(failures)?.raise()
            case .ratchet: try await holdShift()
            case .interval: try await holdInterval()
            }
        }

        private mutating func holdSensor(at position: Int) async throws(DeviceError) {
            let sensor = hardware.sensors[position]
            let live = try await mouse.read(HIDPP.sensor(at: sensor.index, layout: sensor.layout), until: deadline)
            let wanted = try DeviceError.catching(try Self.resolution(nearest: settings.dpi, of: live), as: { (_: PointerError) in .unsupportedReport })
            let outcome = await hold(wanted, reading: { $0.current }, claim: resolutions[sensor.index], in: live, through: HIDPP.dpi, writing: { $0 })
            (hardware.sensors[position], resolutions[sensor.index]) = (outcome.state, outcome.claim)
            try record(outcome.wasReplaced, [outcome.failure])
        }

        private static func resolution(nearest dpi: Double?, of sensor: HIDPP.Sensor) throws(PointerError) -> UInt16? {
            try dpi.map { dpi throws(PointerError) in try PointerCalibration.Resolutions(sensor.resolutions.map(Int.init)).nearest(to: dpi) }.flatMap(UInt16.init(exactly:))
        }

        private mutating func holdShift() async throws(DeviceError) {
            let live = try await mouse.read(HIDPP.smartShift, until: deadline)
            let setting = HIDPP.smartShiftSettings
            let savedRelease = live.capabilities == nil ? settings.release : nil
            let mode = await hold(settings.ratchet, reading: { $0.mode }, claim: ratchet, in: live, through: setting, writing: { .init(mode: $0) })
            let active = await hold(settings.release, reading: { $0.active }, claim: release, in: mode.state, through: setting, writing: { .init(active: $0) })
            let saved = await hold(savedRelease, reading: { $0.capabilities == nil ? $0.stored : nil }, claim: stored, in: active.state, through: setting, writing: { .init(stored: $0) })
            let force = await hold(settings.torque, reading: { $0.torque }, claim: torque, in: saved.state, through: setting, writing: { .init(torque: $0) })
            (hardware.shift, ratchet, release, stored, torque) = (force.state, mode.claim, active.claim, saved.claim, force.claim)
            try record(mode.wasReplaced || active.wasReplaced || saved.wasReplaced || force.wasReplaced, [mode.failure, active.failure, saved.failure, force.failure])
        }

        private mutating func holdInterval() async throws(DeviceError) {
            let live = try await mouse.read(HIDPP.reportInterval, until: deadline)
            let outcome = await hold(settings.reportInterval, reading: { $0.active }, claim: interval, in: live, through: HIDPP.reportRate, writing: { $0 })
            (hardware.interval, interval) = (outcome.state, outcome.claim)
            try record(outcome.wasReplaced, [outcome.failure])
        }

        private mutating func record(_ wasReplaced: Bool, _ failures: [DeviceError?]) throws(DeviceError) {
            hardware.wasReplaced = hardware.wasReplaced || wasReplaced
            try DeviceError(failures)?.raise()
        }

        // --- [WRITING]

        private func hold<State: Sendable, Change: Sendable, Value: Equatable & Sendable>(
            _ wanted: Value?, reading value: (State) -> Value?, claim: Claim<Value>?, in live: State, through setting: HIDPP.Setting<State, Change>, writing change: (Value) -> Change
        ) async -> Outcome<State, Value> {
            let current = value(live)
            let request = current.flatMap { current in wanted ?? claim.flatMap { claim in claim.owns(current) ? claim.original : nil } }
            switch (current, request) {
            case (nil, _): return Outcome(state: live, claim: nil, failure: wanted == nil ? nil : .unsupportedReport)
            case (let current?, let request?) where request != current:
                let wasReplaced = claim.map { claim in !claim.owns(current) } == true
                do throws(DeviceError) {
                    switch try await mouse.write(setting, change(request), expecting: live, until: deadline) {
                    case .unchanged(let state):
                        let observed = value(state)
                        let settled = observed.flatMap { observed in Claim.settling(observed, prior: claim, observed: observed) }
                        return Outcome(state: state, claim: settled, wasReplaced: wasReplaced, failure: observed == request ? nil : .conflict)
                    case .attempted(let prior, _, let writes, let stopped, let readback):
                        let observed = readback.success.flatMap(value)
                        let submitted = writes.contains { write in write.submission.success != nil } ? request : nil
                        let settled = Claim.settling(value(prior) ?? current, requesting: submitted, prior: claim, observed: observed)
                        let mismatch: DeviceError? = readback.success == nil || observed == request ? nil : .conflict
                        return Outcome(state: readback.success ?? live, claim: settled, wasReplaced: wasReplaced, failure: DeviceError([readback.failure, stopped, mismatch]))
                    }
                } catch { return Outcome(state: live, claim: claim, failure: error) }
            case (let current?, _):
                let isLost = wanted == nil && claim.map { claim in !claim.owns(current) && claim.original != current } == true
                return Outcome(state: live, claim: .settling(current, prior: claim, observed: current), failure: isLost ? .conflict : nil)
            }
        }
    }
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct WheelTurn: Equatable, Sendable {
    public let axis: WheelEvent.Axis
    public let count: Int64
    public let timestamp: Duration
    public let elapsed: Duration?
    public let countsPerStep: Int?

    public var isLast: Bool { count == 0 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Device {
    @concurrent public func withDivertedWheels(
        _ axes: WheelEvent.Axes, usesFineSteps: Bool = false, reading hardware: PointerHardware, from events: some AsyncSequence<HIDConnection.Event, Never> & Sendable, timeout: Duration,
        onChange changed: @escaping @Sendable (_ diverted: WheelEvent.Axes) -> Void, onTurn turned: @escaping @Sendable (WheelTurn) -> Void
    ) async throws(DeviceError) {
        let (wheel, thumbwheel) = (axes.contains(.vertical) ? hardware.wheel : nil, axes.contains(.horizontal) ? hardware.thumbwheel : nil)
        try DeviceError.require(wheel?.diverted != true && thumbwheel?.diverted != true, .busy)
        let changes: [HIDPP.Diversion?] = [
            wheel.map { wheel in .wheel(.init(diverted: true, highResolution: usesFineSteps), expecting: wheel) }, thumbwheel.map { wheel in .thumbwheel(.init(diverted: true), expecting: wheel) }
        ]
        let countsPerStep = usesFineSteps ? wheel.map { wheel in Int(wheel.multiplier) } : nil
        try await withReporting(changes.compactMap(\.self), until: .now.advanced(by: timeout), restorationTimeout: timeout) { ordinal async throws(DeviceError) in
            changed(axes)
            defer { changed([]) }
            try await events.filter { event in event.ordinal > ordinal }.forEach { event async throws(DeviceError) in try event.turn(countsPerStep: countsPerStep, along: axes, deliver: turned) }
        }
    }

    @concurrent public func hold(
        _ settings: some AsyncSequence<PointerHardware.Settings, Never> & Sendable, rechecking events: some AsyncSequence<HIDConnection.Event, Never> & Sendable, timeout: Duration,
        onReading report: @Sendable (PointerHardware, DeviceError?) async -> Void
    ) async {
        var hold = PointerHardware.Hold(self, timeout: timeout)
        let opening = await DeviceError.failure { () async throws(DeviceError) in try await hold.open() }
        await report(hold.hardware, opening)
        let resets = events.filter { event in event.notification?.kind.resetsSettings == true }.map { _ in () }
        await settings.removeDuplicates().held(
            rechecking: resets, releasing: .init(),
            applying: { settings in
                let failure = await DeviceError.failure { () async throws(DeviceError) in try await hold.receive(settings) }
                await report(hold.hardware, failure)
            })
    }
}

extension HIDPP.Event.Kind {
    fileprivate var resetsSettings: Bool {
        switch self {
        case .link(_, .online, _), .wireless, .wheelSwitch: true
        case .link, .battery, .hapticStatus, .hostRequest, .wheel, .thumbwheel, .pressed, .xy, .analytics, .rawWheel: false
        }
    }
}

extension HIDConnection.Event {
    fileprivate var accessChange: DeviceError? {
        switch input {
        case .seized, .unseized: .accessChanged(self)
        case .report, .elements: nil
        }
    }

    fileprivate func turn(countsPerStep: Int?, along axes: WheelEvent.Axes, deliver: (WheelTurn) -> Void) throws(DeviceError) {
        try accessChange?.raise()
        let signal: (HIDPP.Event.Kind?, Duration?) = (notification?.kind, uptime)
        switch signal {
        case (.wheel(let movement)?, let time?) where axes.contains(.vertical) && movement.vertical != 0 && movement.highResolution == (countsPerStep != nil):
            deliver(WheelTurn(axis: .vertical, count: Int64(movement.vertical), timestamp: time, countsPerStep: countsPerStep))
        case (.thumbwheel(let movement)?, let time?) where axes.contains(.horizontal) && (movement.rotation != 0 || movement.phase == .known(.stop)):
            deliver(WheelTurn(axis: .horizontal, count: Int64(movement.rotation), timestamp: time, elapsed: movement.elapsed))
        default: return
        }
    }
}
