public import Foundation
internal import IOKit.ps
internal import IOKit.pwr_mgt
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

extension PowerSources {
    public struct Adapter: Equatable, Sendable {
        public enum Manufacturer: Hashable, Sendable {
            case name(String)
            case identifier(Int)
        }

        @MemberwiseInit(.public) public struct ErrorFlags: OptionSet, Hashable, Sendable {
            public let rawValue: UInt32

            public static let insufficientAvailablePower = Self(rawValue: UInt32(kIOPSAdapterErrorFlagInsufficientAvailablePower))
            public static let foreignObjectDetected = Self(rawValue: UInt32(kIOPSAdapterErrorFlagForeignObjectDetected))
            public static let needsRepositioning = Self(rawValue: UInt32(kIOPSAdapterErrorFlagDeviceNeedsToBeRepositioned))
        }

        public let adapterID: Int?
        public let name: String?
        public let manufacturer: Manufacturer?
        public let hardwareVersion: String?
        public let firmwareVersion: String?
        public let revision: Int?
        public let serialNumber: Int?
        public let serialString: String?
        public let familyCode: Int?
        public let sourceID: Int?
        public let power: Measurement<UnitPower>?
        public let voltage: Measurement<UnitElectricPotentialDifference>?
        public let amperage: Measurement<UnitElectricCurrent>?
        public let errorFlags: ErrorFlags?
        public let issues: [HostError]
    }
}

extension PowerSources.Adapter {
    init(_ details: [String: Any], query: @escaping (String) -> HostQuery) {
        var fields = HostQuery.Fields(values: details, query: query)
        adapterID = fields.read(kIOPSPowerAdapterIDKey)
        name = fields.read(kIOPSNameKey)
        manufacturer = fields.read(kIOPMPSManufacturerKey, name: Manufacturer.name, code: Manufacturer.identifier)
        hardwareVersion = fields.read("HwVersion")
        firmwareVersion = fields.read("FwVersion")
        revision = fields.read(kIOPSPowerAdapterRevisionKey)
        serialNumber = fields.read(kIOPSPowerAdapterSerialNumberKey)
        serialString = fields.read("SerialString")
        familyCode = fields.read(kIOPSPowerAdapterFamilyKey)
        sourceID = fields.read(kIOPSPowerAdapterSourceKey)
        power = fields.count(kIOPSPowerAdapterWattsKey).map { Measurement(value: Double($0), unit: .watts) }
        voltage = fields.measurement(kIOPMPSAdapterDetailsVoltage, unit: .millivolts) ?? fields.measurement(kIOPSVoltageKey, unit: .millivolts)
        amperage = fields.measurement(kIOPSPowerAdapterCurrentKey, unit: .milliamperes)
        errorFlags = fields.read(kIOPMPSAdapterDetailsErrorFlagsKey, as: ErrorFlags.init(rawValue:))
        issues = fields.issues
    }

    public static var current: Self? {
        get throws(HostError) {
            let details = unsafe IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue()
            return try details.map { value throws(HostError) in try Self(HostQuery.powerSources.decode(value), query: HostQuery.powerSource) }
        }
    }
}
