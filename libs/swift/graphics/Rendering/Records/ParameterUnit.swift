public import Foundation
public import ParametersLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension parameter_unit {
    public var dimension: Dimension? {
        switch self {
        case .meter: UnitLength.meters
        case .micrometer: UnitLength.micrometers
        case .radian: UnitAngle.radians
        case .second: UnitDuration.seconds
        case .year: UnitDuration(symbol: "a", converter: UnitConverterLinear(coefficient: 31_557_600))
        case .hertz: UnitFrequency.hertz
        case .meter_per_second: UnitSpeed.metersPerSecond
        case .millimeter_per_hour: UnitSpeed(symbol: "mm/h", converter: UnitConverterLinear(coefficient: 1 / 3_600_000))
        case .meter_per_second_squared: UnitAcceleration.metersPerSecondSquared
        case .kilogram_per_cubic_meter: UnitConcentrationMass.gramsPerLiter
        case .pascal: UnitPressure.newtonsPerMetersSquared
        case .kelvin: UnitTemperature.kelvin
        case .joule: UnitEnergy.joules
        case .lux: UnitIlluminance.lux
        default: nil
        }
    }
}
