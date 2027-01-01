private import Encoding
internal import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Wheel: ModeSwitchable {
        static let featureID: UInt16 = 0x2121

        public enum Layout: Sendable {
            case vertical
            case twoAxis
        }

        public struct Movement: Sendable {
            public enum Periods: Equatable, Sendable {
                case exact(UInt8)
                case atLeast(UInt8)
            }

            let report: HIDReport
            let layout: Layout

            public var vertical: Int16 { Int16(bitPattern: report.word(at: Frame.headerLength + 1)) }
            public var horizontal: Int16? { layout == .twoAxis && report.wireBytes.count == Frame.long.length ? Int16(bitPattern: report.word(at: Frame.headerLength + 3)) : nil }
            public var highResolution: Bool { report[Frame.headerLength] & 0x10 != 0 }
            public var periods: Periods {
                let count = report[Frame.headerLength] & 0x0F
                return count == 0x0F ? .atLeast(count) : .exact(count)
            }
        }

        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
            public let diverted: Bool?
            public let highResolution: Bool?
            public let inverted: Bool?

            var fields: [FieldChange] { FieldChange.requested([.wheelDiversion: diverted, .highResolution: highResolution, .wheelInversion: inverted]) }
        }

        static let switches: [(field: Field, offset: Int, bit: UInt8)] = [(.wheelDiversion, 0, 1), (.highResolution, 0, 2), (.wheelInversion, 0, 4)]

        public let reading: Reading
        public let capabilities: Reading
        public let layout: Layout
        public let ratchetSwitch: Result<UInt8, DeviceError>?

        public var multiplier: UInt8 { capabilities[0] }
        public var flags: UInt8 { capabilities[1] }
        public var ratchetsPerTurn: UInt8? { flags & 16 == 0 ? nil : capabilities[2] }
        public var diameterMillimeters: UInt8? { flags & 16 == 0 ? nil : capabilities[ifPresent: 3] }
        public var hasSwitch: Bool { flags & 4 != 0 }
        public var supportsInversion: Bool { flags & 8 != 0 }
        public var diverted: Bool { enabled(.wheelDiversion) }
        public var highResolution: Bool { enabled(.highResolution) }
        public var inverted: Bool { enabled(.wheelInversion) }

        var eventFrames: [Frame] { layout == .twoAxis ? [.long] : Frame.allCases }

        func supports(_ field: Field) -> Bool { field == .wheelInversion ? supportsInversion : field != .highResolution || multiplier != 0 }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.wheel(layout) }
    }

    public struct Thumbwheel: ModeSwitchable {
        static let featureID: UInt16 = 0x2150

        public struct Movement: Sendable {
            public enum Phase: Equatable, Sendable {
                case inactive
                case start
                case active
                case stop
                case unknown(UInt8)
            }

            let report: HIDReport
            let flags: UInt8
            let microsecondsPerTick: UInt16

            public var rotation: Int16 { Int16(bitPattern: report.word(at: Frame.headerLength)) }
            public var ticks: UInt16 { report.word(at: Frame.headerLength + 2) }
            public var elapsed: Duration? { flags & 1 != 0 && microsecondsPerTick > 0 ? .microseconds(Int64(ticks) * Int64(microsecondsPerTick)) : nil }
            public var phase: Phase {
                switch report[Frame.headerLength + 4] {
                case 0: .inactive
                case 1: .start
                case 2: .active
                case 3: .stop
                case let value: .unknown(value)
                }
            }
            public var touch: Bool? { reported(2) }
            public var proximity: Bool? { reported(4) }
            public var tap: Bool? { reported(8) }

            private func reported(_ bit: UInt8) -> Bool? { flags & bit == 0 ? nil : report[Frame.headerLength + 5] & bit != 0 }
        }

        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
            public let diverted: Bool?
            public let inverted: Bool?

            var fields: [FieldChange] { FieldChange.requested([.thumbwheelDiversion: diverted, .thumbwheelInversion: inverted]) }
        }

        static let switches: [(field: Field, offset: Int, bit: UInt8)] = [(.thumbwheelDiversion, 0, 1), (.thumbwheelInversion, 1, 1)]

        public let reading: Reading
        public let capabilities: Reading

        public var nativeCountsPerTurn: UInt16 { capabilities.word(0) }
        public var divertedCountsPerTurn: UInt16 { capabilities.word(2) }
        public var defaultDirection: UInt8 { capabilities[4] & 1 }
        public var flags: UInt8 { capabilities[5] }
        public var microsecondsPerTick: UInt16 { capabilities.word(6) }
        public var diverted: Bool { enabled(.thumbwheelDiversion) }
        public var inverted: Bool { enabled(.thumbwheelInversion) }
        public var touch: Bool? { flags & 2 == 0 ? nil : reading[1] & 2 != 0 }
        public var proximity: Bool? { flags & 4 == 0 ? nil : reading[1] & 4 != 0 }

        var mode: [UInt8] { [reading[0], reading[1] & 1, 0] }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.thumbwheel() }
    }

    public struct SmartShift: FeatureReading {
        public enum Mode: UInt8, Sendable {
            case freeSpin = 1
            case ratchet = 2
        }

        public enum Threshold: Equatable, Sendable {
            case quarterTurnsPerSecond(UInt8)
            case never

            init?(_ value: UInt8) {
                switch value {
                case 0: return nil
                case .max: self = .never
                default: self = .quarterTurnsPerSecond(value)
                }
            }

            public var turnsPerSecond: Double? { encoded.flatMap { $0 == .max ? nil : Double($0) / 4 } }

            var encoded: UInt8? {
                switch self {
                case .never: .max
                case .quarterTurnsPerSecond(let value): (1..<UInt8.max).contains(value) ? value : nil
                }
            }
        }

        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
            public let mode: Mode?
            public let active: Threshold?
            public let stored: Threshold?
            public let torque: UInt8?
        }

        public let reading: Reading
        public let capabilities: Reading?

        public var mode: Mode? { Mode(rawValue: reading[0]) }
        public var active: Threshold? { Threshold(reading[1]) }
        public var stored: Threshold? { Threshold(capabilities?[1] ?? reading[2]) }
        public var flags: UInt8? { capabilities?[0] }
        public var torque: UInt8? { capabilities.map { _ in reading[2] } }
        public var defaultTorque: UInt8? { capabilities?[2] }
        public var maximumGramForce: UInt8? { capabilities?[3] }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.smartShift() }

        fileprivate func accepts(_ change: Change) -> Bool {
            let thresholds = [change.active, change.stored].compactMap(\.self)
            let hasTorque = (flags ?? 0) & 1 != 0
            return (change.stored == nil || capabilities == nil) && thresholds.allSatisfy { $0.encoded != nil } && (change.torque.map { hasTorque && (1...100).contains($0) } ?? true)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Device {
    public func wheel(layout: HIDPP.Wheel.Layout = .vertical, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Wheel {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.wheel(layout) }
    }

    public func setWheel(
        _ change: HIDPP.Wheel.Change, expecting wheel: HIDPP.Wheel, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Wheel, HIDPP.Wheel.Change> { try await set(change, change.fields, expecting: wheel, until: deadline) }

    public func thumbwheel(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Thumbwheel {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.thumbwheel() }
    }

    public func setThumbwheel(
        _ change: HIDPP.Thumbwheel.Change, expecting wheel: HIDPP.Thumbwheel, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Thumbwheel, HIDPP.Thumbwheel.Change> { try await set(change, change.fields, expecting: wheel, until: deadline) }

    public func smartShift(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.SmartShift {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.smartShift() }
    }

    public func setSmartShift(
        _ change: HIDPP.SmartShift.Change, expecting shift: HIDPP.SmartShift, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.SmartShift, HIDPP.SmartShift.Change> {
        try await connection.edit(change, of: target, expecting: shift, until: deadline) { live, _ throws(DeviceError) in
            let (mode, active) = (try live.difference(change.mode, expecting: shift) { $0.mode }, try live.difference(change.active, expecting: shift) { $0.active })
            let (stored, torque) = (try live.difference(change.stored, expecting: shift) { $0.stored }, try live.difference(change.torque, expecting: shift) { $0.torque })
            try DeviceError.require(live.accepts(change), .unsupportedReport)
            let bytes = [mode?.rawValue, active?.encoded, live.capabilities == nil ? stored?.encoded : torque]
            let affected: [HIDPP.Field?] = [mode.map { _ in .mode }, (active ?? stored).map { _ in .threshold }, stored.map { _ in .storedThreshold }, torque.map { _ in .torque }]
            let fields = affected.compactMap(\.self)
            return fields.isEmpty ? [] : [live.reading.feature.write(live.capabilities == nil ? 1 : 2, bytes.map { $0 ?? 0 }, fields: fields)]
        }
    }
}

extension HIDConnection.Turn {
    fileprivate func wheel(_ layout: HIDPP.Wheel.Layout) async throws(DeviceError) -> HIDPP.Wheel {
        let (capabilities, reading) = try await settings(require(HIDPP.Wheel.featureID))
        try directory(target) { $0.wheel = layout }
        let ratchet = await outcome(when: capabilities[1] & 4 != 0) { () async throws(DeviceError) in try await query(capabilities.feature, 3)[0] & 1 }
        return HIDPP.Wheel(reading: reading, capabilities: capabilities, layout: layout, ratchetSwitch: ratchet)
    }

    fileprivate func thumbwheel() async throws(DeviceError) -> HIDPP.Thumbwheel {
        let (capabilities, reading) = try await settings(require(HIDPP.Thumbwheel.featureID), minimum: .long)
        let wheel = HIDPP.Thumbwheel(reading: reading, capabilities: capabilities)
        try DeviceError.require(reading[0] <= 1, .malformed(reading.report.wireBytes, offset: HIDPP.Frame.headerLength))
        try directory(target) { $0.thumbwheel = wheel }
        return wheel
    }

    fileprivate func smartShift() async throws(DeviceError) -> HIDPP.SmartShift {
        switch try await feature(0x2111) {
        case let enhanced?:
            let (capabilities, reading) = try await settings(enhanced, minimum: .long)
            return HIDPP.SmartShift(reading: reading, capabilities: capabilities)
        case nil: return HIDPP.SmartShift(reading: try await query(0x2110), capabilities: nil)
        }
    }
}
