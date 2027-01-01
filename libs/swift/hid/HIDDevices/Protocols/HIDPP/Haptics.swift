public import Encoding
private import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension HIDPP {
    public struct Haptics: FeatureReading {
        public enum Waveform: UInt8, Sendable {
            case sharpStateChange
            case dampStateChange
            case sharpCollision
            case dampCollision
            case subtleCollision
            case happyAlert
            case angryAlert
            case completed
            case square
            case wave
            case firework
            case mad
            case knock
            case jingle
            case ringing
            case whisperCollision = 0x1B
        }

        public struct Status: Sendable {
            public let report: HIDReport

            public var rawValue: UInt8 { report[Frame.headerLength] }
            public var isReady: Bool { rawValue == 0 }
        }

        @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
            public let enabled: Bool?
            public let powerSave: Bool?
            public let intensity: UInt8?
        }

        static let featureID: UInt16 = 0x19B0
        fileprivate static let intensityRange = UInt8.min...100
        private static let enabledBit: UInt8 = 1 << 0
        private static let powerSaveBit: UInt8 = 1 << 1

        public let reading: Reading
        public let capabilities: Reading

        public var flags: UInt8 { reading[0] }
        public var enabled: Bool { flags & Self.enabledBit != 0 }
        public var powerSave: Bool { flags & Self.powerSaveBit != 0 }
        public var intensity: UInt8 { reading[1] }
        public var levels: UInt8 { reading[2] }
        public var levelStep: UInt8 { levels >> 4 }
        public var levelCount: UInt8 { levels & 0x0F }

        public var waveformMask: UInt32 { capabilities.report.wireBytes.bytes.loadUnaligned(fromByteOffset: Frame.headerLength + 4, as: UInt32.self, .bigEndian) ?? 0 }

        public var waveforms: [OpenEnum<Waveform>] {
            let mask = waveformMask
            return (0..<UInt32.bitWidth).compactMap { index in mask & (1 << index) == 0 ? nil : OpenEnum(rawValue: UInt8(index)) }
        }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.haptics(capabilities) }

        fileprivate static func requireConfiguration(_ report: HIDReport) throws(DeviceError) {
            let offset = Frame.headerLength + 1
            try DeviceError.require(intensityRange.contains(report[offset]), .malformed(report.wireBytes, offset: offset))
        }

        fileprivate func writes(_ change: Change, expecting prior: Self) throws(DeviceError) -> [HIDConnection.Step] {
            let enabled = try difference(change.enabled, expecting: prior) { $0.enabled }
            let powerSave = try difference(change.powerSave, expecting: prior) { $0.powerSave }
            let intensity = try difference(change.intensity, expecting: prior) { $0.intensity }
            let fields = FieldChange.requested([.hapticEnabled: enabled, .hapticPowerSave: powerSave]).map(\.field) + (intensity == nil ? [] : [.hapticIntensity])
            let toggled = (enabled == nil ? 0 : Self.enabledBit) | (powerSave == nil ? 0 : Self.powerSaveBit)
            let arguments = [flags ^ toggled, intensity ?? self.intensity]
            return fields.isEmpty ? [] : [reading.feature.write(2, arguments, fields: fields, confirming: Self.requireConfiguration)]
        }
    }

    public struct ForceButton: FeatureReading {
        public let index: UInt8
        public let capabilities: Reading
        public let reading: Reading
        public let range: ClosedRange<UInt16>

        public var flags: UInt16 { capabilities.word(0) }
        public var isChangeable: Bool { flags & 1 != 0 }
        public var defaultThreshold: UInt16 { capabilities.word(2) }
        public var threshold: UInt16 { reading.word(0) }

        func reread(on turn: HIDConnection.Turn) async throws(DeviceError) -> Self { try await turn.forceButton(at: index, using: capabilities) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP.Device {
    public func haptics(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Haptics {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.haptics(turn.capabilities(HIDPP.Haptics.featureID, caching: .long)) }
    }

    public func setHaptics(
        _ change: HIDPP.Haptics.Change, expecting haptics: HIDPP.Haptics, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.Haptics, HIDPP.Haptics.Change> {
        try DeviceError.require(change.intensity.map(HIDPP.Haptics.intensityRange.contains) != false, .unsupportedReport)
        return try await connection.edit(change, of: target, expecting: haptics, until: deadline) { live, _ throws(DeviceError) in try live.writes(change, expecting: haptics) }
    }

    public func hapticStatus(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDPP.Haptics.Status {
        try await turn(until: deadline) { turn async throws(DeviceError) in try await turn.hapticStatus() }
    }

    public func play(_ waveform: OpenEnum<HIDPP.Haptics.Waveform>, using haptics: HIDPP.Haptics, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Event {
        try DeviceError.require(haptics.target == target, .staleTarget)
        try DeviceError.require(haptics.waveformMask & (1 << waveform.rawValue) != 0, .unsupportedReport)
        return try await turn(until: deadline) { turn async throws(DeviceError) in
            try await turn.verifyOccupant(target)
            let status = try await turn.hapticStatus()
            try DeviceError.require(status.isReady, .refused(status.report))
            let command = HIDPP.Command(feature: haptics.reading.feature, function: 4, arguments: [waveform.rawValue])
            return try DeviceError.require(try await turn.issue(command, for: .init(operation: .exchange)).event, or: .unanswered)
        }
    }

    public func forceButtons(until deadline: ContinuousClock.Instant) async throws(DeviceError) -> [Result<HIDPP.ForceButton, DeviceError>] {
        try await turn(until: deadline) { turn async throws(DeviceError) in
            let count = try await turn.query(0x19C0)
            return await turn.rows(count: count[0]) { index async throws(DeviceError) in try await turn.forceButton(at: index, using: turn.query(count.feature, 1, [index], minimum: .long)) }
        }
    }

    public func setForceThreshold(
        _ threshold: UInt16, expecting button: HIDPP.ForceButton, until deadline: ContinuousClock.Instant
    ) async throws(DeviceError) -> HIDConnection.Edit<HIDPP.ForceButton, UInt16> {
        try DeviceError.require(button.isChangeable && button.range.contains(threshold), .unsupportedReport)
        return try await connection.edit(threshold, of: target, expecting: button, until: deadline) { live, _ throws(DeviceError) in
            try live.difference(threshold, expecting: button) { $0.threshold }.map { [live.reading.feature.write(3, [live.index] + $0.bytesBE, fields: [.forceThreshold(live.index)])] } ?? []
        }
    }
}

extension HIDConnection.Turn {
    fileprivate func haptics(_ capabilities: HIDPP.Reading) async throws(DeviceError) -> HIDPP.Haptics {
        let reading = try await query(capabilities.feature, 1)
        try HIDPP.Haptics.requireConfiguration(reading.report)
        return HIDPP.Haptics(reading: reading, capabilities: capabilities)
    }

    fileprivate func hapticStatus() async throws(DeviceError) -> HIDPP.Haptics.Status { .init(report: try await query(HIDPP.Haptics.featureID, 3).report) }

    fileprivate func forceButton(at index: UInt8, using info: HIDPP.Reading) async throws(DeviceError) -> HIDPP.ForceButton {
        let (minimum, maximum) = (info.word(6), info.word(4))
        try DeviceError.require(minimum <= maximum, .malformed(info.report.wireBytes, offset: HIDPP.Frame.headerLength + 6))
        let range = minimum...maximum
        try DeviceError.require(range.contains(info.word(2)), .malformed(info.report.wireBytes, offset: HIDPP.Frame.headerLength + 2))
        let reading = try await query(info.feature, 2, [index])
        return HIDPP.ForceButton(index: index, capabilities: info, reading: reading, range: range)
    }
}
