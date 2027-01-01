internal import IOKit.pwr_mgt
private import MemberwiseInit
internal import libkern.OSThermalNotification

// --- [TYPES] ---------------------------------------------------------------------------

public enum ThermalPressure: CaseIterable, DarwinNotification.State {
    case nominal
    case moderate
    case heavy
    case trapping
    case sleeping

    public var rawValue: UInt64 {
        let level =
            switch self {
            case .nominal: kOSThermalPressureLevelNominal
            case .moderate: kOSThermalPressureLevelModerate
            case .heavy: kOSThermalPressureLevelHeavy
            case .trapping: kOSThermalPressureLevelTrapping
            case .sleeping: kOSThermalPressureLevelSleeping
            }
        return UInt64(level.rawValue)
    }

    @MemberwiseInit(.public) public struct Warning: RawRepresentable, Hashable, Sendable {
        public static let normal = Self(rawValue: UInt32(kIOPMThermalLevelNormal))
        public static let danger = Self(rawValue: UInt32(kIOPMThermalLevelDanger))
        public static let critical = Self(rawValue: UInt32(kIOPMThermalLevelCritical))
        public static let warning = Self(rawValue: UInt32(kIOPMThermalLevelWarning))
        public static let trap = Self(rawValue: UInt32(kIOPMThermalLevelTrap))
        public static let unknown = Self(rawValue: UInt32(kIOPMThermalLevelUnknown))

        public let rawValue: UInt32

        public static var current: Self {
            get throws(HostError) {
                var level: UInt32 = 0
                try HostQuery.powerManagement.check(unsafe IOPMGetThermalWarningLevel(&level))
                return Self(rawValue: level)
            }
        }

        public static func changes() throws(HostError) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
            try DarwinNotification.readings(after: [kIOPMThermalWarningNotificationKey]) { Result { () throws(HostError) in try current } }
        }
    }

    public static let notification = DarwinNotification(name: unsafe String(cString: kOSThermalNotificationPressureLevelName))
}
