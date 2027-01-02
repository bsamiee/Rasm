public import Encoding
public import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension BluetoothPeripheral.Battery {
    public enum Position: UInt16, Sendable {
        case front = 0x0100
        case back
        case top
        case bottom
        case upper
        case lower
        case main
        case backup
        case auxiliary
        case supplementary
        case flash
        case inside
        case outside
        case left
        case right
        case internalBattery
        case externalBattery
    }

    public struct Status: Hashable, Sendable {
        public enum Charge: UInt16, Sendable {
            case charging = 1
            case dischargingActive
            case dischargingInactive
        }

        public enum Level: UInt16, Codable, Hashable, Sendable {
            case good = 1
            case low
            case critical
        }

        public enum ChargingType: UInt16, Sendable {
            case constantCurrent = 1
            case constantVoltage
            case trickle
            case float
        }

        @MemberwiseInit(.public) public struct ChargingFaults: OptionSet, Hashable, Sendable {
            public static let battery = Self(rawValue: 1 << 0)
            public static let externalPower = Self(rawValue: 1 << 1)
            public static let other = Self(rawValue: 1 << 2)

            public let rawValue: UInt16
        }

        public let observedAt: Date
        public let position: OpenEnum<Position>?
        public let percentage: UInt8?
        private let power: UInt16
        private let additional: UInt8?

        init(_ data: Data, observedAt: Date, query: HostQuery) throws(HostError) {
            let bytes = data.bytes
            let header = MemoryLayout<UInt8>.size + MemoryLayout<UInt16>.size
            try HostError.require(data.count >= header, .size(query, expected: header, read: data.count))
            let flags = bytes[0]
            let levelOffset = header + Int(flags & 1) * MemoryLayout<UInt16>.size
            let additionalOffset = levelOffset + Int(flags >> 1 & 1)
            let knownSize = additionalOffset + Int(flags >> 2 & 1)
            try HostError.require(data.count == knownSize || flags & 0xF8 != 0 && data.count > knownSize, .size(query, expected: knownSize, read: data.count))
            self.observedAt = observedAt
            let power = bytes.load(fromByteOffset: 1, as: UInt16.self, .littleEndian)
            self.power = power
            position = flags & 1 != 0 ? OpenEnum(rawValue: bytes.load(fromByteOffset: header, as: UInt16.self, .littleEndian)) : nil
            percentage = flags & 2 != 0 && power & 1 != 0 ? try BluetoothPeripheral.Battery.percentage(bytes[levelOffset], query: query) : nil
            additional = flags & 4 != 0 ? bytes[additionalOffset] : nil
        }

        public var battery: BatteryLevel? {
            BatteryLevel.Part(position, isOnly: true).flatMap { part in
                percentage.flatMap { BatteryLevel(part: part, level: Double($0), isCharging: isCharging, observedAt: observedAt, status: .init(reportedLevel: level)) }
            }
        }

        public var isPresent: Bool { power & 1 != 0 }
        public var hasWiredPower: Bool? { Self.flag(power >> 1) }
        public var hasWirelessPower: Bool? { Self.flag(power >> 3) }
        public var charge: Charge? { isPresent ? Charge(rawValue: power >> 5 & 3) : nil }
        public var isCharging: Bool? { charge.map { $0 == .charging } }
        public var level: Level? { isPresent ? Level(rawValue: power >> 7 & 3) : nil }
        public var chargingType: ChargingType? { isPresent ? ChargingType(rawValue: power >> 9 & 7) : nil }
        public var chargingFaults: ChargingFaults { ChargingFaults(rawValue: power >> 12 & 7) }
        public var requiresService: Bool? { additional.flatMap { Self.flag(UInt16($0)) } }
        public var reportsBatteryFault: Bool? { additional.map { $0 & 4 != 0 } }

        private static func flag(_ bits: UInt16) -> Bool? {
            switch bits & 3 {
            case 0: false
            case 1: true
            default: nil
            }
        }
    }

    static func percentage(_ value: UInt8, query: HostQuery) throws(HostError) -> UInt8 {
        try HostError.require(BatteryLevel.percentage.contains(Double(value)), .outOfRange(query, Double(value)))
        return value
    }
}
