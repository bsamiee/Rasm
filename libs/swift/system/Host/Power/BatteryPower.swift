public import Foundation
internal import IOKit.pwr_mgt
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct BatteryPower: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Location: RawRepresentable, Hashable, Sendable {
        public static let unspecified = Self(rawValue: 0)
        public static let left = Self(rawValue: Int(kIOPMPSLocationLeft))
        public static let right = Self(rawValue: Int(kIOPMPSLocationRight))

        public let rawValue: Int
    }

    @MemberwiseInit(.public) public struct ChargeStatus: RawRepresentable, Hashable, Sendable {
        public static let tooHot = Self(rawValue: kIOPMBatteryChargeStatusTooHot)
        public static let tooCold = Self(rawValue: kIOPMBatteryChargeStatusTooCold)
        public static let tooHotOrCold = Self(rawValue: kIOPMBatteryChargeStatusTooHotOrCold)
        public static let temperatureGradient = Self(rawValue: kIOPMBatteryChargeStatusGradient)

        public let rawValue: String
    }

    private static let service = "AppleSmartBattery"

    public let manufacturer: String?
    public let manufacturerSerialNumber: String?
    public let model: String?
    public let location: Location?
    public let isInstalled: Bool?
    public let isCharging: Bool?
    public let isFullyCharged: Bool?
    public let isExternalPowerConnected: Bool?
    public let isExternalPowerChargeCapable: Bool?
    public let isAtWarningLevel: Bool?
    public let isAtCriticalLevel: Bool?
    public let isCapacityEstimated: Bool?
    public let chargeStatus: ChargeStatus?
    public let health: PowerSources.Health?
    public let errorCondition: String?
    public let cycleCount: Int?
    public let maximumErrorPercentage: Int?
    public let currentCapacity: Int?
    public let maximumCapacity: Int?
    public let designCharge: Measurement<UnitElectricCharge>?
    public let nominalCharge: Measurement<UnitElectricCharge>?
    public let fullCharge: Measurement<UnitElectricCharge>?
    public let remainingCharge: Measurement<UnitElectricCharge>?
    public let voltage: Measurement<UnitElectricPotentialDifference>?
    public let amperage: Measurement<UnitElectricCurrent>?
    public let systemInput: Measurement<UnitPower>?
    public let systemLoad: Measurement<UnitPower>?
    public let systemInputVoltage: Measurement<UnitElectricPotentialDifference>?
    public let systemInputCurrent: Measurement<UnitElectricCurrent>?
    public let adapterEfficiencyLoss: Measurement<UnitPower>?
    public let adapter: PowerSources.Adapter?
    public let issues: [HostError]

    public var instantaneousPower: Measurement<UnitPower>? {
        voltage.flatMap { voltage in amperage.map { current in Measurement(value: voltage.value * current.value, unit: .microwatts).converted(to: .watts) } }
    }
}

extension BatteryPower {
    init(_ properties: [String: Any]) {
        func power(_ milliwatts: Double) -> Measurement<UnitPower> { Measurement(value: milliwatts, unit: .milliwatts).converted(to: .watts) }
        var fields = HostQuery.Fields(values: properties, query: HostQuery.registry)
        manufacturer = fields.read(kIOPMPSManufacturerKey)
        manufacturerSerialNumber = fields.read(kIOPMPSSerialKey)
        model = fields.read(kIOPMPSModelKey)
        location = fields.read(kIOPMPSLocationKey, as: Location.init(rawValue:))
        isInstalled = fields.read(kIOPMPSBatteryInstalledKey)
        isCharging = fields.read(kIOPMPSIsChargingKey)
        isFullyCharged = fields.read(kIOPMFullyChargedKey)
        isExternalPowerConnected = fields.read(kIOPMPSExternalConnectedKey)
        isExternalPowerChargeCapable = fields.read(kIOPMPSExternalChargeCapableKey)
        isAtWarningLevel = fields.read(kIOPMPSAtWarnLevelKey)
        isAtCriticalLevel = fields.read(kIOPMPSAtCriticalLevelKey)
        isCapacityEstimated = fields.read(kIOPMPSCapacityEstimatedKey)
        chargeStatus = fields.read(kIOPMPSBatteryChargeStatusKey, as: ChargeStatus.init(rawValue:))
        health = fields.read(kIOPMPSBatteryHealthKey, name: PowerSources.Health.init(_:), code: PowerSources.Health.init(code:))
        errorCondition = fields.read(kIOPMPSErrorConditionKey)
        cycleCount = fields.count(kIOPMPSCycleCountKey)
        maximumErrorPercentage = fields.count(kIOPMPSMaxErrKey)
        currentCapacity = fields.count(kIOPMPSCurrentCapacityKey)
        maximumCapacity = fields.count(kIOPMPSMaxCapacityKey)
        voltage = fields.read(kIOPMPSVoltageKey) { (millivolts: UInt32) in Measurement(value: Double(millivolts), unit: .millivolts) }
        amperage = fields.read(kIOPMPSAmperageKey) { (raw: Int) in
            let signed = Int32(exactly: raw) ?? UInt32(exactly: raw).map(Int32.init(bitPattern:))
            return signed.map { Measurement(value: Double($0), unit: UnitElectricCurrent.milliamperes) }
        }
        adapter = fields.read(kIOPMPSAdapterDetailsKey) { (details: [String: Any]) in PowerSources.Adapter(details, query: HostQuery.registry) }
        var battery = HostQuery.Fields(values: fields.read("BatteryData") ?? [:], query: HostQuery.registry)
        func charge(_ key: String) -> Measurement<UnitElectricCharge>? {
            let amount: UInt32? = fields.read(key) ?? battery.read(key)
            return amount.map { Measurement(value: Double($0), unit: .milliampereHours) }
        }
        designCharge = charge(kIOPMPSDesignCapacityKey)
        nominalCharge = charge("NominalChargeCapacity")
        fullCharge = charge("FullChargeCapacity") ?? charge("AppleRawMaxCapacity")
        remainingCharge = charge("AppleRawCurrentCapacity")
        var telemetry = HostQuery.Fields(values: fields.read("PowerTelemetryData") ?? [:], query: HostQuery.registry)
        systemInput = telemetry.read("SystemPowerIn", as: power)
        systemLoad = telemetry.read("SystemLoad", as: power)
        systemInputVoltage = telemetry.measurement("SystemVoltageIn", unit: .millivolts)
        systemInputCurrent = telemetry.measurement("SystemCurrentIn", unit: .milliamperes)
        adapterEfficiencyLoss = telemetry.read("AdapterEfficiencyLoss", as: power)
        issues = fields.issues + battery.issues + telemetry.issues
    }

    public static var current: Self? { get throws(HostError) { try read(RegistryEntry(matching: service)) } }

    public static func changes() -> some AsyncSequence<Result<Self?, HostError>, Never> & Sendable { RegistryEntry.changes(matching: service, read) }

    private static func read(_ entry: RegistryEntry?) throws(HostError) -> Self? { try (entry?.properties(for: .batteryPower)).map(Self.init) }
}
