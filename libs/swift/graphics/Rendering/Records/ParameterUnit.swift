public import Foundation
public import ParametersLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension parameter_unit {
    public var dimension: Dimension? {
        switch self {
        case parameter_unit_meter: UnitLength.meters
        case parameter_unit_micrometer: UnitLength.micrometers
        case parameter_unit_radian: UnitAngle.radians
        case parameter_unit_second: UnitDuration.seconds
        case parameter_unit_year: UnitDuration(symbol: "a", converter: UnitConverterLinear(coefficient: 31_557_600))
        case parameter_unit_hertz: UnitFrequency.hertz
        case parameter_unit_meter_per_second: UnitSpeed.metersPerSecond
        case parameter_unit_millimeter_per_hour: UnitSpeed(symbol: "mm/h", converter: UnitConverterLinear(coefficient: 1 / 3_600_000))
        case parameter_unit_meter_per_second_squared: UnitAcceleration.metersPerSecondSquared
        case parameter_unit_kilogram_per_cubic_meter: UnitConcentrationMass.gramsPerLiter
        case parameter_unit_pascal: UnitPressure.newtonsPerMetersSquared
        case parameter_unit_kelvin: UnitTemperature.kelvin
        case parameter_unit_joule: UnitEnergy.joules
        case parameter_unit_lux: UnitIlluminance.lux
        default: nil
        }
    }
}
