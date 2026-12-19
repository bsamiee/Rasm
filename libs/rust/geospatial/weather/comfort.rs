use core::range::RangeInclusive;

use basin::{BrentRoot, RootError};
use either::Either;
use rasm_site::solar::Sun;
use solar_positioning::SolarPosition;
use thermalcomfort::clothing::{CloDynamicAshraeOptions, CloDynamicIsoOptions, clo_dynamic_ashrae, clo_dynamic_iso};
use thermalcomfort::environment::{OperativeTemperatureInputs, OperativeTemperatureOptions, operative_temperature};
use thermalcomfort::models::adaptive::{AdaptiveAshraeResult, AdaptiveInputs, AdaptiveOptions, adaptive_ashrae, adaptive_en};
use thermalcomfort::models::pmv::{PmvPpdAshraeOptions, PmvPpdInputs, PmvPpdIsoOptions, pmv_ppd_ashrae};
use thermalcomfort::models::solar_gain::{SolarGainInputs, SolarGainOptions, SolarGainPosture, solar_gain};
use thermalcomfort::models::utci::{self, StressCategory, UtciInputs, UtciOptions, UtciResult};
use thermalcomfort::models::{
    AtOptions, HeatIndexRothfuszOptions, HumidexOptions, PetInputs, PetOptions, SetInputs, SetOptions, WindChillTemperatureOptions, at, heat_index_rothfusz, humidex, pet_steady, set_tmp,
    wind_chill_temperature,
};
use thermalcomfort::psychrometrics::p_sat;
use thermalcomfort::{ClothingInsulation, Humidity, MetabolicRate, PmvPpdResult, Speed, Temperature, pmv_ppd_iso, v_relative};
use uom::ConstZero as _;
use uom::si::angle::{degree, radian};
use uom::si::available_energy::joule_per_kilogram;
use uom::si::f64::{Angle, AvailableEnergy, MolarHeatCapacity, MolarMass, Pressure, Ratio, SpecificVolume, ThermodynamicTemperature, Velocity};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::molar_heat_capacity::molar_gas_constant;
use uom::si::pressure::pascal;
use uom::si::ratio::ratio;
use uom::si::temperature_interval;
use uom::si::thermodynamic_temperature::{degree_celsius, kelvin};
use uom::si::velocity::meter_per_second;
use uom::typenum::P4;

use crate::completion::{cos_zenith, position, stefan_boltzmann};
use crate::errors::refused;
use crate::series::{measure, positive};
use crate::{Hour, Hours, Refusal, WeatherError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Standard {
    Ashrae,
    En,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOWEST: f64 = -100.0;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Conditions {
    pub dry_bulb: ThermodynamicTemperature,
    pub mean_radiant: ThermodynamicTemperature,
    pub air_speed: Velocity,
    pub relative_humidity: Ratio,
    pub pressure: Option<Pressure>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Exposure {
    pub facing: Angle,
    pub transmittance: Ratio,
    pub sky_view: Ratio,
    pub sunlit: Ratio,
    pub surfaces: Option<ThermodynamicTemperature>,
    pub air_speed: Velocity,
    pub options: SolarGainOptions,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Psychrometrics {
    pub saturation_pressure: Pressure,
    pub vapour_pressure: Pressure,
    pub humidity_ratio: Ratio,
    pub wet_bulb: ThermodynamicTemperature,
    pub dew_point: Option<ThermodynamicTemperature>,
    pub enthalpy: AvailableEnergy,
    pub specific_volume: SpecificVolume,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Limit {
    pub operative: RangeInclusive<ThermodynamicTemperature>,
    pub acceptable: Option<bool>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Limits {
    Ashrae { acceptability_80: Limit, acceptability_90: Limit },
    En { category_i: Limit, category_ii: Limit, category_iii: Limit },
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Adaptive {
    pub comfort: ThermodynamicTemperature,
    pub operative: ThermodynamicTemperature,
    pub limits: Limits,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Index {
    Set { met: MetabolicRate, clo: ClothingInsulation, options: SetOptions },
    Pet { met: MetabolicRate, clo: ClothingInsulation, options: PetOptions },
    Heat(HeatIndexRothfuszOptions),
    Humidex(HumidexOptions),
    Apparent(AtOptions),
    WindChill(WindChillTemperatureOptions),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PSYCHROMETRICS]

pub fn psychrometrics(dry_bulb: ThermodynamicTemperature, relative_humidity: Ratio, pressure: Pressure) -> Result<Option<Psychrometrics>, WeatherError> {
    const DRY_AIR_HEAT: f64 = 1.006;
    const VAPOUR_HEAT: f64 = 1.86;
    const LATENT_HEAT: f64 = 2501.0;
    const DRY_AIR_MOLAR_MASS: MolarMass = measure(28.965_46e-3);
    let tdb = temperature(dry_bulb);
    let air = tdb.as_celsius();
    let share = relative_humidity.get::<ratio>();
    let saturated = |temperature| p_sat(temperature).as_pascals();
    let humidity_ratio = |vapour: f64| 0.62198 * vapour / (pressure.get::<pascal>() - vapour);
    let saturation_pressure = saturated(tdb);
    let vapour = (humidity(relative_humidity).as_percent() / 100.0) * saturation_pressure;
    let hr = humidity_ratio(vapour);
    let inside = air > LOWEST && positive(pressure) && (0.0..=1.0).contains(&share) && (0.0..f64::INFINITY).contains(&hr);
    refused((!inside).then_some(Refusal::Psychrometric { dry_bulb, relative_humidity, pressure }))?;
    let balance = |wet_bulb: f64| {
        let (latent, recovered, condensate): (f64, f64, f64) = match wet_bulb {
            0.0.. => (LATENT_HEAT, 2.326, 4.186),
            _ => (2830.0, 0.24, 2.1),
        };
        let saturated = humidity_ratio(saturated(Temperature::from_celsius(wet_bulb)));
        DRY_AIR_HEAT.mul_add(wet_bulb - air, recovered.mul_add(-wet_bulb, latent) * saturated) / condensate.mul_add(-wet_bulb, VAPOUR_HEAT.mul_add(air, latent)) - hr
    };
    let dew_point = dew_point_at(air, share * saturation_pressure)?;
    let vapour_pressure = Pressure::new::<pascal>(vapour);
    Ok(root(balance, dew_point.map_or(LOWEST, |dew| dew.get::<degree_celsius>()), air)?.map(|wet_bulb| Psychrometrics {
        saturation_pressure: Pressure::new::<pascal>(saturation_pressure),
        vapour_pressure,
        humidity_ratio: Ratio::new::<ratio>(hr),
        wet_bulb: ThermodynamicTemperature::new::<degree_celsius>(wet_bulb),
        dew_point,
        enthalpy: AvailableEnergy::new::<joule_per_kilogram>(1000.0 * DRY_AIR_HEAT.mul_add(air, hr * VAPOUR_HEAT.mul_add(air, LATENT_HEAT))),
        specific_volume: MolarHeatCapacity::new::<molar_gas_constant>(1.0) / DRY_AIR_MOLAR_MASS * dry_bulb / (pressure - vapour_pressure),
    }))
}

#[must_use]
pub fn relative_humidity(dry_bulb: ThermodynamicTemperature, dew_point: ThermodynamicTemperature) -> Ratio {
    Ratio::new::<ratio>((p_sat(temperature(dew_point)).as_pascals() / p_sat(temperature(dry_bulb)).as_pascals()).min(1.0))
}

pub fn dew_point(dry_bulb: ThermodynamicTemperature, relative_humidity: Ratio) -> Result<Option<ThermodynamicTemperature>, WeatherError> {
    let vapour = relative_humidity.get::<ratio>() * p_sat(temperature(dry_bulb)).as_pascals();
    dew_point_at(dry_bulb.get::<degree_celsius>(), vapour)
}

fn dew_point_at(dry_bulb: f64, vapour: f64) -> Result<Option<ThermodynamicTemperature>, WeatherError> {
    Ok(root(|dew_point| p_sat(Temperature::from_celsius(dew_point)).as_pascals() - vapour, LOWEST, dry_bulb)?.map(ThermodynamicTemperature::new::<degree_celsius>))
}

fn root<F>(equation: F, start: f64, last: f64) -> Result<Option<f64>, WeatherError>
where F: Fn(f64) -> f64 {
    match BrentRoot::new(start, last).solve(|at| Ok::<_, !>(equation(at))) {
        Ok(found) => Ok(Some(found.root())),
        Err(RootError::NotBracketed { .. }) => Ok(None),
        Err(RootError::InvalidInterval { lower, upper }) => Ok(lower.total_cmp(&upper).is_eq().then_some(lower)),
        Err(source) => Err(WeatherError::Root(source)),
    }
}

// --- [OUTDOOR]

pub fn outdoor(hours: &Hours<Sun>, mut exposure: impl FnMut(&Hour, SolarPosition) -> Exposure) -> impl Iterator<Item = Result<(&Hour, Option<Conditions>), WeatherError>> {
    let conditions = |hour: &Hour, sun: SolarPosition, Exposure { facing, transmittance, sky_view, sunlit, surfaces, air_speed, options }: Exposure| -> Option<Conditions> {
        let dry_bulb = hour.dry_bulb?;
        let (surfaces, transmittance, half_sky) = (surfaces.unwrap_or(dry_bulb), transmittance.get::<ratio>(), 0.5 * sky_view.get::<ratio>());
        let longwave = (hour.infrared? * half_sky / stefan_boltzmann() + surfaces.powi(P4::new()) * (1.0 - half_sky)).sqrt().sqrt().get::<temperature_interval::kelvin>();
        let solar = match sun.is_sun_up().then_some(sun) {
            None => 0.0,
            Some(sun) => {
                let (direct, diffuse) = (hour.direct_irradiance?, hour.diffuse_irradiance?);
                let (sine, cosine) = (Angle::new::<degree>(sun.azimuth()) - facing).sin_cos();
                let gain = |altitude: Angle, sharp: Angle, radiation: f64, f_svv: f64, f_bes: f64, occupant: SolarGainOptions| {
                    solar_gain(
                        SolarGainInputs {
                            sol_altitude: thermalcomfort::Angle::from_radians(altitude.get::<radian>()),
                            sharp: thermalcomfort::Angle::from_radians(sharp.get::<radian>()),
                            sol_radiation_dir: thermalcomfort::HeatFluxDensity::from_watts_per_square_meter(radiation),
                            sol_transmittance: transmittance,
                            f_svv,
                            f_bes,
                        },
                        SolarGainOptions { round_output: false, ..occupant },
                    )
                    .delta_mrt
                    .as_celsius()
                };
                let scattered = (direct * cos_zenith(&sun) + diffuse).get::<watt_per_square_meter>().mul_add(options.floor_reflectance, diffuse.get::<watt_per_square_meter>());
                let reflected = SolarGainOptions { posture: SolarGainPosture::Standing, floor_reflectance: 1.0, ..options };
                gain(Angle::new::<degree>(sun.elevation_angle()), sine.abs().atan2(cosine), direct.get::<watt_per_square_meter>(), 0.0, sunlit.get::<ratio>(), options)
                    + gain(Angle::HALF_TURN / 2.0, Angle::ZERO, scattered, sky_view.get::<ratio>(), 0.0, reflected)
                    - gain(Angle::ZERO, Angle::ZERO, scattered, sky_view.get::<ratio>(), 0.0, reflected)
            }
        };
        Some(Conditions {
            dry_bulb,
            mean_radiant: Some(longwave + solar).filter(|radiant: &f64| radiant.is_finite()).map(ThermodynamicTemperature::new::<kelvin>)?,
            air_speed,
            relative_humidity: hour.relative_humidity?,
            pressure: hour.pressure,
        })
    };
    hours.records.iter().map(move |hour| position(&hours.site, hour.interval).map(|(_, sun)| (hour, conditions(hour, sun, exposure(hour, sun)))))
}

// --- [INDICES]

#[must_use]
pub fn utci(conditions: Conditions, wind: Velocity) -> Option<(ThermodynamicTemperature, StressCategory)> {
    let (tdb, tr, _, rh) = environment(conditions);
    let UtciResult { utci, stress_category } =
        utci::utci(UtciInputs { tdb, tr, v: Speed::from_meters_per_second(wind.get::<meter_per_second>()), rh }, UtciOptions { round_output: false, ..UtciOptions::default() });
    stress_category.map(|category| (quantity(utci), category))
}

#[must_use]
pub fn pmv(conditions: Conditions, met: MetabolicRate, clo: ClothingInsulation, options: Either<PmvPpdIsoOptions, PmvPpdAshraeOptions>) -> Option<PmvPpdResult> {
    let (tdb, tr, speed, rh) = environment(conditions);
    let inputs = |dynamic: ClothingInsulation| PmvPpdInputs { tdb, tr, vr: v_relative(speed, met), rh, met, clo: dynamic };
    Some(options.either(
        |options| pmv_ppd_iso(inputs(clo_dynamic_iso(clo, met, speed, CloDynamicIsoOptions::default())), options),
        |options| pmv_ppd_ashrae(inputs(clo_dynamic_ashrae(clo, met, CloDynamicAshraeOptions::default())), options),
    ))
    .filter(|result| result.pmv.is_finite())
}

#[must_use]
pub fn equivalent(conditions: Conditions, index: Index) -> Option<ThermodynamicTemperature> {
    let (tdb, tr, speed, rh) = environment(conditions);
    let p_atm = |stated: thermalcomfort::Pressure| conditions.pressure.map_or(stated, |value| thermalcomfort::Pressure::from_pascals(value.get::<pascal>()));
    let equivalent = match index {
        Index::Set { met, clo, options } => set_tmp(SetInputs { tdb, tr, v: speed, rh, met, clo }, SetOptions { p_atm: p_atm(options.p_atm), ..options }),
        Index::Pet { met, clo, options } => pet_steady(PetInputs { tdb, tr, v: speed, rh, met, clo }, PetOptions { p_atm: p_atm(options.p_atm), ..options }).pet,
        Index::Heat(options) => heat_index_rothfusz(tdb, rh, options).hi,
        Index::Humidex(options) => Temperature::from_celsius(humidex(tdb, rh, options).humidex),
        Index::Apparent(options) => at(tdb, rh, speed, options),
        Index::WindChill(options) => wind_chill_temperature(tdb, speed, options),
    };
    equivalent.as_kelvin().is_finite().then(|| quantity(equivalent))
}

#[must_use]
pub fn adaptive(conditions: Conditions, running_mean: ThermodynamicTemperature, standard: Standard, options: AdaptiveOptions) -> Option<Adaptive> {
    let (tdb, tr, speed, _) = environment(conditions);
    let inputs = AdaptiveInputs { tdb, tr, t_running_mean: temperature(running_mean), v: speed };
    let limit = |low: Temperature, up: Temperature, acceptable: Option<bool>| Limit { operative: RangeInclusive { start: quantity(low), last: quantity(up) }, acceptable };
    let (comfort, limits) = match standard {
        Standard::Ashrae => {
            let AdaptiveAshraeResult { tmp_cmf, tmp_cmf_80_low, tmp_cmf_80_up, tmp_cmf_90_low, tmp_cmf_90_up, acceptability_80, acceptability_90 } = adaptive_ashrae(inputs, options);
            (tmp_cmf, Limits::Ashrae { acceptability_80: limit(tmp_cmf_80_low, tmp_cmf_80_up, acceptability_80), acceptability_90: limit(tmp_cmf_90_low, tmp_cmf_90_up, acceptability_90) })
        }
        Standard::En => {
            let result = adaptive_en(inputs, options);
            (result.tmp_cmf, Limits::En {
                category_i: limit(result.tmp_cmf_cat_i_low, result.tmp_cmf_cat_i_up, result.acceptability_cat_i),
                category_ii: limit(result.tmp_cmf_cat_ii_low, result.tmp_cmf_cat_ii_up, result.acceptability_cat_ii),
                category_iii: limit(result.tmp_cmf_cat_iii_low, result.tmp_cmf_cat_iii_up, result.acceptability_cat_iii),
            })
        }
    };
    comfort.as_kelvin().is_finite().then(|| Adaptive {
        comfort: quantity(comfort),
        operative: quantity(operative_temperature(OperativeTemperatureInputs { tdb, tr, v: speed }, OperativeTemperatureOptions { use_ashrae: standard == Standard::Ashrae })),
        limits,
    })
}

fn environment(conditions: Conditions) -> (Temperature, Temperature, Speed, Humidity) {
    let Conditions { dry_bulb, mean_radiant, air_speed, relative_humidity, .. } = conditions;
    (temperature(dry_bulb), temperature(mean_radiant), Speed::from_meters_per_second(air_speed.get::<meter_per_second>()), humidity(relative_humidity))
}

fn temperature(value: ThermodynamicTemperature) -> Temperature { Temperature::from_kelvin(value.get::<kelvin>()) }

pub(crate) fn quantity(value: Temperature) -> ThermodynamicTemperature { ThermodynamicTemperature::new::<kelvin>(value.as_kelvin()) }

fn humidity(value: Ratio) -> Humidity { Humidity::from_ratio(value.get::<ratio>()) }
