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
            public let isEnabled: Bool?
            public let savesPower: Bool?
            public let intensity: UInt8?
        }

        fileprivate static let intensityRange = UInt8.min...100
        private static let enabledBit: UInt8 = 1 << 0
        private static let powerSaveBit: UInt8 = 1 << 1

        public let reading: Reading
        public let capabilities: Reading

        public var flags: UInt8 { reading[0] }
        public var isEnabled: Bool { flags & Self.enabledBit != 0 }
        public var savesPower: Bool { flags & Self.powerSaveBit != 0 }
        public var intensity: UInt8 { reading[1] }
        public var levels: UInt8 { reading[2] }
        public var levelStep: UInt8 { levels >> 4 }
        public var levelCount: UInt8 { levels & 0x0F }

        public var waveformMask: UInt32 { capabilities.report.wireBytes.bytes.loadUnaligned(fromByteOffset: Frame.headerLength + 4, as: UInt32.self, .bigEndian) ?? 0 }

        public var waveforms: [OpenEnum<Waveform>] {
            let mask = waveformMask
            return (0..<UInt32.bitWidth).compactMap { index in mask & (1 << index) == 0 ? nil : OpenEnum(rawValue: UInt8(index)) }
        }

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.haptics(capabilities) }

        fileprivate static func requireConfiguration(_ report: HIDReport) throws(DeviceError) {
            let offset = Frame.headerLength + 1
            try DeviceError.require(intensityRange.contains(report[offset]), .malformed(report.wireBytes, offset: offset))
        }

        fileprivate func writes(_ change: Change, expecting prior: Self) throws(DeviceError) -> [HIDConnection.Step] {
            let isEnabled = try difference(change.isEnabled, expecting: prior) { $0.isEnabled }
            let savesPower = try difference(change.savesPower, expecting: prior) { $0.savesPower }
            let intensity = try difference(change.intensity, expecting: prior) { $0.intensity }
            let fields = FieldChange.requested([.hapticEnabled: isEnabled, .hapticPowerSave: savesPower]).map(\.field) + (intensity == nil ? [] : [.hapticIntensity])
            let toggled = (isEnabled == nil ? 0 : Self.enabledBit) | (savesPower == nil ? 0 : Self.powerSaveBit)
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

        func reread(on transaction: HIDConnection.Transaction) async throws(DeviceError) -> Self { try await transaction.forceButton(at: index, using: capabilities) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension HIDPP {
    public static let haptics = Query<Haptics> { transaction async throws(DeviceError) in try await transaction.haptics(transaction.capabilities(.haptic, caching: .long)) }

    public static let hapticSettings = Setting<Haptics, Haptics.Change> { haptics, change throws(DeviceError) in
        try DeviceError.require(change.intensity.map(Haptics.intensityRange.contains) != false, .unsupportedReport)
        return { live, _ throws(DeviceError) in try live.writes(change, expecting: haptics) }
    }

    public static let hapticStatus = Query<Haptics.Status> { transaction async throws(DeviceError) in try await transaction.hapticStatus() }

    public static let forceButtons = Query<[Result<ForceButton, DeviceError>]> { transaction async throws(DeviceError) in
        let count = try await transaction.query(.forceSensingButton)
        return await transaction.rows(count: count[0]) { index async throws(DeviceError) in
            try await transaction.forceButton(at: index, using: transaction.query(count.feature, 1, [index], minimum: .long))
        }
    }

    public static let forceThreshold = Setting<ForceButton, UInt16>(
        3, value: \.threshold, accepts: { button, threshold in button.isChangeable && button.range.contains(threshold) }, index: { [$0.index] }, field: { .forceThreshold($0.index) })
}

extension HIDPP.Device {
    public func play(_ waveform: OpenEnum<HIDPP.Haptics.Waveform>, using haptics: HIDPP.Haptics, until deadline: ContinuousClock.Instant) async throws(DeviceError) -> HIDConnection.Event {
        try DeviceError.require(haptics.target == target, .staleTarget)
        try DeviceError.require(haptics.waveformMask & (1 << waveform.rawValue) != 0, .unsupportedReport)
        return try await transaction(until: deadline) { transaction async throws(DeviceError) in
            try await transaction.verifyOccupant(target)
            let status = try await transaction.hapticStatus()
            try DeviceError.require(status.isReady, .refused(status.report))
            let command = HIDPP.Command(feature: haptics.reading.feature, function: 4, arguments: [waveform.rawValue])
            return try DeviceError.require(try await transaction.issue(command, for: .init(operation: .exchange)).event, or: .unanswered)
        }
    }
}

extension HIDConnection.Transaction {
    fileprivate func haptics(_ capabilities: HIDPP.Reading) async throws(DeviceError) -> HIDPP.Haptics {
        let reading = try await query(capabilities.feature, 1)
        try HIDPP.Haptics.requireConfiguration(reading.report)
        return HIDPP.Haptics(reading: reading, capabilities: capabilities)
    }

    fileprivate func hapticStatus() async throws(DeviceError) -> HIDPP.Haptics.Status { .init(report: try await query(.haptic, 3).report) }

    fileprivate func forceButton(at index: UInt8, using info: HIDPP.Reading) async throws(DeviceError) -> HIDPP.ForceButton {
        let (minimum, maximum) = (info.word(6), info.word(4))
        try DeviceError.require(minimum <= maximum, .malformed(info.report.wireBytes, offset: HIDPP.Frame.headerLength + 6))
        let range = minimum...maximum
        try DeviceError.require(range.contains(info.word(2)), .malformed(info.report.wireBytes, offset: HIDPP.Frame.headerLength + 2))
        let reading = try await query(info.feature, 2, [index])
        try DeviceError.require(range.contains(reading.word(0)), .malformed(reading.report.wireBytes, offset: HIDPP.Frame.headerLength))
        return HIDPP.ForceButton(index: index, capabilities: info, reading: reading, range: range)
    }
}
