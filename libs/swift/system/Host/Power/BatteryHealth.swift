internal import IOKit.ps
internal import IOKit.pwr_mgt

// --- [TYPES] ---------------------------------------------------------------------------

extension PowerSources {
    public enum Health: Hashable, Sendable {
        case undefined
        case good
        case fair
        case poor
        case other(String)
        case otherCode(Int)

        init(_ value: String) {
            self =
                switch value {
                case kIOPSGoodValue: .good
                case kIOPSFairValue: .fair
                case kIOPSPoorValue: .poor
                default: .other(value)
                }
        }

        init(code: Int) {
            self =
                switch code {
                case Int(kIOPMUndefinedValue): .undefined
                case Int(kIOPMGoodValue): .good
                case Int(kIOPMFairValue): .fair
                case Int(kIOPMPoorValue): .poor
                default: .otherCode(code)
                }
        }
    }

    public enum HealthCondition: Hashable, Sendable {
        case checkBattery
        case permanentFailure
        case other(String)

        init(_ value: String) {
            self =
                switch value {
                case kIOPSCheckBatteryValue: .checkBattery
                case kIOPSPermanentFailureValue: .permanentFailure
                default: .other(value)
                }
        }
    }

    public enum FailureMode: Hashable, Sendable {
        case externalInput
        case safetyOverVoltage
        case safetyUnderVoltage
        case chargeOverTemperature
        case dischargeOverTemperature
        case cellImbalance
        case chargeFET
        case dischargeFET
        case dataFlushFault
        case permanentAFECommunications
        case periodicAFECommunications
        case chargeOverCurrent
        case dischargeOverCurrent
        case openThermistor
        case fuseBlown
        case secondLevelProtection
        case afeReadWriteFailure
        case afeComparisonFailure
        case activeVoltageImbalance
        case restingVoltageImbalance
        case other(String)

        init(_ value: String) {
            self =
                switch value {
                case kIOPSFailureExternalInput: .externalInput
                case kIOPSFailureSafetyOverVoltage: .safetyOverVoltage
                case kIOPSFailureSafetyUnderVoltage: .safetyUnderVoltage
                case kIOPSFailureChargeOverTemp: .chargeOverTemperature
                case kIOPSFailureDischargeOverTemp: .dischargeOverTemperature
                case kIOPSFailureCellImbalance: .cellImbalance
                case kIOPSFailureChargeFET: .chargeFET
                case kIOPSFailureDischargeFET: .dischargeFET
                case kIOPSFailureDataFlushFault: .dataFlushFault
                case kIOPSFailurePermanentAFEComms: .permanentAFECommunications
                case kIOPSFailurePeriodicAFEComms: .periodicAFECommunications
                case kIOPSFailureChargeOverCurrent: .chargeOverCurrent
                case kIOPSFailureDischargeOverCurrent: .dischargeOverCurrent
                case kIOPSFailureOpenThermistor: .openThermistor
                case kIOPSFailureFuseBlown: .fuseBlown
                case kIOPSFailureSecondLevelProtection: .secondLevelProtection
                case kIOPSFailureAFEReadWriteFail: .afeReadWriteFailure
                case kIOPSFailureAFEComparisonFail: .afeComparisonFailure
                case kIOPSFailureVoltageImbalanceActive: .activeVoltageImbalance
                case kIOPSFailureVoltageImbalanceRest: .restingVoltageImbalance
                default: .other(value)
                }
        }
    }
}
