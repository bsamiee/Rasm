use core::assert_matches;
use core::range::Range;

use approx::assert_abs_diff_eq;
use itertools::Either;
use jiff::Timestamp;
use jiff::tz::TimeZone;
use proptest::property_test;
use proptest::test_runner::TestCaseError;
use rasm_site::{Elevation, ElevationError, Place, Position, SiteError};
use rasm_solar_geometry::SolarError;
use rasm_weather::{Conditions, Exposure, Hour, Hours, Index, Limit, Limits, Refusal, Standard, WeatherError, adaptive, dew_point, equivalent, outdoor, pmv, psychrometrics, relative_humidity, utci};
use rstest::rstest;
use thermalcomfort::models::adaptive::AdaptiveOptions;
use thermalcomfort::models::pmv::{PmvPpdAshraeOptions, PmvPpdIsoOptions, ThermalSensation};
use thermalcomfort::models::solar_gain::SolarGainOptions;
use thermalcomfort::models::utci::StressCategory;
use thermalcomfort::models::{AtOptions, HeatIndexRothfuszOptions, HumidexOptions, PetOptions, SetOptions, WindChillTemperatureOptions};
use thermalcomfort::{ClothingInsulation, MetabolicRate};
use uom::si::angle::degree;
use uom::si::available_energy::joule_per_kilogram;
use uom::si::f64::{Angle, HeatFluxDensity, Length, Pressure, Ratio, ThermodynamicTemperature, Velocity};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::length::meter;
use uom::si::pressure::pascal;
use uom::si::ratio::ratio;
use uom::si::specific_volume::cubic_meter_per_kilogram;
use uom::si::thermodynamic_temperature::{degree_celsius, kelvin};
use uom::si::velocity::meter_per_second;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    AdaptiveComfort,
    AshraeLimits,
    DewPoint,
    EnLimits,
    EquivalentTemperature,
    OutdoorConditions,
    OutdoorObservation,
    PredictedMeanVote,
    PsychrometricState,
    Utci,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Weather(#[from] WeatherError),
    #[error(transparent)]
    Solar(#[from] SolarError),
    #[error(transparent)]
    Site(#[from] SiteError),
    #[error(transparent)]
    Elevation(#[from] ElevationError),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error("missing {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn conditions([air, radiant, wind, rh]: [f64; 4]) -> Conditions {
    Conditions {
        dry_bulb: ThermodynamicTemperature::new::<degree_celsius>(air),
        mean_radiant: ThermodynamicTemperature::new::<degree_celsius>(radiant),
        air_speed: Velocity::new::<meter_per_second>(wind),
        relative_humidity: Ratio::new::<ratio>(rh),
        pressure: None,
    }
}

// --- [PSYCHROMETRICS]

#[rstest]
#[case::ice([-10.0, 0.5, 101_325.0], [259.9029, 129.9514, 0.000_798_68, -11.6376, -17.5814, -8077.3523, 0.746_431])]
#[case::hot_humid([35.0, 0.8, 101_325.0], [5627.8194, 4502.2556, 0.028_920_43, 31.8142, 31.0246, 109_422.713_6, 0.913_546])]
#[case::altitude([20.0, 0.5, 85_000.0], [2338.8037, 1169.4019, 0.008_675_87, 13.3578, 9.2724, 42_141.101_2, 1.003_767])]
#[case::saturation([20.0, 1.0, 101_325.0], [2338.8037, 2338.8037, 0.014_695_05, 20.0, 20.0, 57_418.980_1, 0.850_082])]
fn psychrolib_ashrae_2017_moist_air_properties(#[case] input: [f64; 3], #[case] expected: [f64; 7]) -> Result<(), Failure> {
    let [air, rh, pascals] = input;
    let [saturation, vapour, humidity, wet, dew, enthalpy, volume] = expected;
    let got = psychrometrics(ThermodynamicTemperature::new::<degree_celsius>(air), Ratio::new::<ratio>(rh), Pressure::new::<pascal>(pascals))?.ok_or(Failure::Missing(Missing::PsychrometricState))?;
    assert_abs_diff_eq!(got.saturation_pressure.get::<pascal>(), saturation, epsilon = 0.01);
    assert_abs_diff_eq!(got.vapour_pressure.get::<pascal>(), vapour, epsilon = 0.01);
    assert_abs_diff_eq!(got.humidity_ratio.get::<ratio>(), humidity, epsilon = 2.0e-6);
    assert_abs_diff_eq!(got.wet_bulb.get::<degree_celsius>(), wet, epsilon = 0.002);
    assert_abs_diff_eq!(got.dew_point.ok_or(Failure::Missing(Missing::DewPoint))?.get::<degree_celsius>(), dew, epsilon = 0.002);
    assert_abs_diff_eq!(got.enthalpy.get::<joule_per_kilogram>(), enthalpy, epsilon = 5.0);
    assert_abs_diff_eq!(got.specific_volume.get::<cubic_meter_per_kilogram>(), volume, epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn perfectly_dry_air_has_wet_bulb_but_no_dew_point() -> Result<(), Failure> {
    let got =
        psychrometrics(ThermodynamicTemperature::new::<degree_celsius>(20.0), Ratio::new::<ratio>(0.0), Pressure::new::<pascal>(101_325.0))?.ok_or(Failure::Missing(Missing::PsychrometricState))?;
    assert_eq!(got.dew_point, None);
    assert_abs_diff_eq!(got.vapour_pressure.get::<pascal>(), 0.0);
    assert_abs_diff_eq!(got.humidity_ratio.get::<ratio>(), 0.0);
    assert_abs_diff_eq!(got.wet_bulb.get::<degree_celsius>(), 5.8365, epsilon = 0.002);
    assert_abs_diff_eq!(got.enthalpy.get::<joule_per_kilogram>(), 20_120.0, epsilon = 1.0);
    Ok(())
}

#[rstest]
#[case::negative_humidity([20.0, -0.01, 101_325.0])]
#[case::supersaturated([20.0, 1.01, 101_325.0])]
#[case::too_cold([-100.0, 0.5, 101_325.0])]
#[case::zero_pressure([20.0, 0.5, 0.0])]
#[case::vapour_pressure_exceeds_total([35.0, 0.8, 4000.0])]
fn psychrometrics_refuses_nonphysical_state(#[case] input: [f64; 3]) {
    let [air, rh, pascals] = input;
    let (dry_bulb, relative_humidity, pressure) = (ThermodynamicTemperature::new::<degree_celsius>(air), Ratio::new::<ratio>(rh), Pressure::new::<pascal>(pascals));
    let expected = Refusal::Psychrometric { dry_bulb, relative_humidity, pressure };
    assert_matches!(psychrometrics(dry_bulb, relative_humidity, pressure), Err(WeatherError::Refused { refusals }) if refusals.iter().copied().eq([expected]));
}

#[property_test]
fn dew_point_and_relative_humidity_are_inverses(#[strategy = -50.0_f64..50.0] air: f64, #[strategy = 0.01_f64..=1.0] rh: f64) -> Result<(), TestCaseError> {
    let dew = dew_point(ThermodynamicTemperature::new::<degree_celsius>(air), Ratio::new::<ratio>(rh))?.ok_or_else(|| TestCaseError::fail("a finite dew point"))?;
    let found = relative_humidity(ThermodynamicTemperature::new::<degree_celsius>(air), dew).get::<ratio>();
    proptest::prop_assert!((found - rh).abs() < 1.0e-4, "humidity {found} should equal {rh} at {air} °C");
    proptest::prop_assert!(dew <= ThermodynamicTemperature::new::<degree_celsius>(air));
    Ok(())
}

#[test]
fn psychrolib_dew_point_at_freezing_transition() -> Result<(), Failure> {
    let air = ThermodynamicTemperature::new::<degree_celsius>(20.0);
    let rh = Ratio::new::<ratio>(0.261_32);
    let dew = dew_point(air, rh)?.ok_or(Failure::Missing(Missing::DewPoint))?;
    assert_abs_diff_eq!(dew.get::<degree_celsius>(), 0.000_449_299, epsilon = 0.001);
    assert_abs_diff_eq!(relative_humidity(air, dew).get::<ratio>(), rh.get::<ratio>(), epsilon = 1.0e-4);
    Ok(())
}

#[test]
fn dew_point_above_dry_bulb_is_capped_at_saturation() {
    assert_abs_diff_eq!(relative_humidity(ThermodynamicTemperature::new::<degree_celsius>(20.0), ThermodynamicTemperature::new::<degree_celsius>(25.0)).get::<ratio>(), 1.0);
}

// --- [ADAPTIVE]

#[track_caller]
fn assert_limit(limit: Limit, [low, high]: [f64; 2], acceptable: bool) {
    assert_abs_diff_eq!(limit.operative.start.get::<degree_celsius>(), low, epsilon = 1.0e-10);
    assert_abs_diff_eq!(limit.operative.last.get::<degree_celsius>(), high, epsilon = 1.0e-10);
    assert_eq!(limit.acceptable, Some(acceptable));
}

#[rstest]
#[case::neutral(24.0, 0.1, 0.0, [true, true])]
#[case::outside_both(28.0, 0.1, 0.0, [false, false])]
#[case::cooling_06(28.0, 0.6, 1.2, [true, false])]
fn ashrae_55_adaptive_acceptability(#[case] air: f64, #[case] wind: f64, #[case] cooling: f64, #[case] acceptance: [bool; 2]) -> Result<(), Failure> {
    let [ok_80, ok_90] = acceptance;
    let got = adaptive(conditions([air, air, wind, 0.5]), ThermodynamicTemperature::new::<degree_celsius>(20.0), Standard::Ashrae, AdaptiveOptions::default())
        .ok_or(Failure::Missing(Missing::AdaptiveComfort))?;
    assert_abs_diff_eq!(got.comfort.get::<degree_celsius>(), 24.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(got.operative.get::<degree_celsius>(), air, epsilon = 1.0e-10);
    let (acceptability_80, acceptability_90) = match got.limits {
        Limits::Ashrae { acceptability_80, acceptability_90 } => Ok((acceptability_80, acceptability_90)),
        Limits::En { .. } => Err(Failure::Missing(Missing::AshraeLimits)),
    }?;
    assert_limit(acceptability_80, [20.5, 27.5 + cooling], ok_80);
    assert_limit(acceptability_90, [21.5, 26.5 + cooling], ok_90);
    Ok(())
}

#[rstest]
#[case::category_i(25.0, [true, true, true])]
#[case::category_ii_cold(21.8, [false, true, true])]
#[case::category_iii_cold(20.8, [false, false, true])]
#[case::outside_all(30.0, [false, false, false])]
fn en_16798_asymmetric_acceptability(#[case] air: f64, #[case] acceptance: [bool; 3]) -> Result<(), Failure> {
    let [ok_i, ok_ii, ok_iii] = acceptance;
    let got = adaptive(conditions([air, air, 0.1, 0.5]), ThermodynamicTemperature::new::<degree_celsius>(20.0), Standard::En, AdaptiveOptions::default())
        .ok_or(Failure::Missing(Missing::AdaptiveComfort))?;
    assert_abs_diff_eq!(got.comfort.get::<degree_celsius>(), 25.4, epsilon = 1.0e-10);
    assert_abs_diff_eq!(got.operative.get::<degree_celsius>(), air, epsilon = 1.0e-10);
    let (category_i, category_ii, category_iii) = match got.limits {
        Limits::En { category_i, category_ii, category_iii } => Ok((category_i, category_ii, category_iii)),
        Limits::Ashrae { .. } => Err(Failure::Missing(Missing::EnLimits)),
    }?;
    assert_limit(category_i, [22.4, 27.4], ok_i);
    assert_limit(category_ii, [21.4, 28.4], ok_ii);
    assert_limit(category_iii, [20.4, 29.4], ok_iii);
    Ok(())
}

#[rstest]
#[case::ashrae(Standard::Ashrae, 24.6)]
#[case::en(Standard::En, 24.333_333_333)]
fn adaptive_operative_temperature_weights_radiation_by_standard(#[case] standard: Standard, #[case] want: f64) -> Result<(), Failure> {
    let got =
        adaptive(conditions([23.0, 27.0, 0.4, 0.5]), ThermodynamicTemperature::new::<degree_celsius>(20.0), standard, AdaptiveOptions::default()).ok_or(Failure::Missing(Missing::AdaptiveComfort))?;
    assert_abs_diff_eq!(got.operative.get::<degree_celsius>(), want, epsilon = 1.0e-8);
    Ok(())
}

#[rstest]
#[case::ashrae_above(Standard::Ashrae, 33.6)]
#[case::en_below(Standard::En, 9.9)]
fn adaptive_is_unavailable_outside_running_mean_bounds(#[case] standard: Standard, #[case] running_mean: f64) {
    assert_eq!(adaptive(conditions([24.0, 24.0, 0.1, 0.5]), ThermodynamicTemperature::new::<degree_celsius>(running_mean), standard, AdaptiveOptions::default()), None);
}

// --- [OUTDOOR]

fn outdoors(instant: &str) -> Result<Hour, Failure> {
    let start: Timestamp = instant.parse()?;
    Ok(Hour {
        interval: Range { start, end: start.checked_add(jiff::SignedDuration::from_secs(3600))? },
        dry_bulb: Some(ThermodynamicTemperature::new::<kelvin>(300.0)),
        relative_humidity: Some(Ratio::new::<ratio>(0.5)),
        pressure: Some(Pressure::new::<pascal>(99_000.0)),
        infrared: Some(HeatFluxDensity::new::<watt_per_square_meter>(5.670_374_419e-8 * 250.0_f64.powi(4))),
        ..
    })
}

fn observed(hour: &Hour, exposure: Exposure) -> Result<Option<Conditions>, Failure> {
    let place = Place { position: Position::try_new(Angle::new::<degree>(0.0), Angle::new::<degree>(0.0))?, elevation: Elevation::try_new(Length::new::<meter>(0.0))?, zone: TimeZone::UTC };
    let hours = Hours::try_new(place, vec![hour.clone()])?.lit(None, None)?;
    let (source, found) = outdoor(&hours, |_, _| exposure).next().ok_or(Failure::Missing(Missing::OutdoorObservation))??;
    assert_eq!(source, hour);
    Ok(found)
}

fn exposure(sky_view: f64, surfaces: Option<ThermodynamicTemperature>) -> Exposure {
    Exposure {
        facing: Angle::new::<degree>(0.0),
        transmittance: Ratio::new::<ratio>(1.0),
        sky_view: Ratio::new::<ratio>(sky_view),
        sunlit: Ratio::new::<ratio>(1.0),
        surfaces,
        air_speed: Velocity::new::<meter_per_second>(0.8),
        options: SolarGainOptions::default(),
    }
}

#[rstest]
#[case::enclosed(0.0, Some(310.0), 310.0)]
#[case::open(1.0, Some(310.0), 284.710_448_486)]
#[case::partial_view(0.5, Some(310.0), 298.158_766_697)]
#[case::air_temperature_surfaces(1.0, None, 278.352_000_328)]
fn outdoor_night_blackbody_view_factors(#[case] sky_view: f64, #[case] surfaces: Option<f64>, #[case] want_kelvins: f64) -> Result<(), Failure> {
    let got = observed(&outdoors("2024-03-20T00:00:00Z")?, exposure(sky_view, surfaces.map(ThermodynamicTemperature::new::<kelvin>)))?.ok_or(Failure::Missing(Missing::OutdoorConditions))?;
    assert_abs_diff_eq!(got.mean_radiant.get::<kelvin>(), want_kelvins, epsilon = 1.0e-6);
    assert_eq!(
        (got.dry_bulb, got.relative_humidity, got.air_speed, got.pressure),
        (ThermodynamicTemperature::new::<kelvin>(300.0), Ratio::new::<ratio>(0.5), Velocity::new::<meter_per_second>(0.8), Some(Pressure::new::<pascal>(99_000.0)))
    );
    Ok(())
}

#[rstest]
#[case::missing_dry_bulb(|hour| Hour { dry_bulb: None, ..hour })]
#[case::missing_humidity(|hour| Hour { relative_humidity: None, ..hour })]
#[case::missing_infrared(|hour| Hour { infrared: None, ..hour })]
fn outdoor_is_unavailable_without_required_night_observations(#[case] omit: fn(Hour) -> Hour) -> Result<(), Failure> {
    assert_eq!(observed(&omit(outdoors("2024-03-20T00:00:00Z")?), exposure(1.0, None))?, None);
    Ok(())
}

#[test]
fn outdoor_daytime_requires_solar_measurements() -> Result<(), Failure> {
    assert_eq!(observed(&outdoors("2024-03-20T12:00:00Z")?, exposure(1.0, None))?, None);
    Ok(())
}

#[test]
fn outdoor_opaque_cover_eliminates_solar_gain() -> Result<(), Failure> {
    let hour = Hour {
        direct_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(800.0)),
        diffuse_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(100.0)),
        ..outdoors("2024-03-20T12:00:00Z")?
    };
    let exposed = exposure(1.0, None);
    let opaque = observed(&hour, Exposure { transmittance: Ratio::new::<ratio>(0.0), ..exposed })?.ok_or(Failure::Missing(Missing::OutdoorConditions))?;
    let open = observed(&hour, exposed)?.ok_or(Failure::Missing(Missing::OutdoorConditions))?;
    assert_abs_diff_eq!(opaque.mean_radiant.get::<kelvin>(), 278.352_000_328, epsilon = 1.0e-6);
    assert!(open.mean_radiant > opaque.mean_radiant, "sun exposure adds radiant heat");
    Ok(())
}

// --- [PREDICTED_MEAN_VOTE]

#[rstest]
#[case::annex_d_10([23.0, 21.0, 0.24, 0.4], [1.2, 1.054_444_347], [-0.16, 6.0])]
#[case::annex_d_13([27.0, 27.0, 0.12, 0.6], [1.6, 0.571_635_065], [0.95, 24.0])]
fn iso_7730_annex_d_after_iso_9920_clothing_and_velocity_corrections(#[case] environment: [f64; 4], #[case] person: [f64; 2], #[case] expected: [f64; 2]) -> Result<(), Failure> {
    let [met, clo] = person;
    let [vote, dissatisfied] = expected;
    let result = pmv(conditions(environment), MetabolicRate::from_met(met), ClothingInsulation::from_clo(clo), Either::Left(PmvPpdIsoOptions { round_output: false, ..PmvPpdIsoOptions::default() }))
        .ok_or(Failure::Missing(Missing::PredictedMeanVote))?;
    assert_abs_diff_eq!(result.pmv, vote, epsilon = 0.012);
    assert_abs_diff_eq!(result.ppd, dissatisfied, epsilon = 0.6);
    assert_eq!(result.compliance, None);
    Ok(())
}

#[test]
fn pythermalcomfort_ashrae_pmv_after_relative_speed_and_dynamic_clothing() -> Result<(), Failure> {
    let result = pmv(
        conditions([25.0, 29.0, 0.5, 0.45]),
        MetabolicRate::from_met(1.4),
        ClothingInsulation::from_clo(0.6),
        Either::Right(PmvPpdAshraeOptions { round_output: false, ..PmvPpdAshraeOptions::default() }),
    )
    .ok_or(Failure::Missing(Missing::PredictedMeanVote))?;
    assert_abs_diff_eq!(result.pmv, -0.216_087, epsilon = 0.015);
    assert_abs_diff_eq!(result.ppd, 5.968_552, epsilon = 0.15);
    assert_eq!((result.compliance, result.tsv), (Some(true), Some(ThermalSensation::Neutral)));
    Ok(())
}

#[rstest]
#[case::iso(Either::Left(PmvPpdIsoOptions::default()))]
#[case::ashrae(Either::Right(PmvPpdAshraeOptions::default()))]
fn pmv_is_unavailable_outside_standard_ranges(#[case] options: Either<PmvPpdIsoOptions, PmvPpdAshraeOptions>) {
    assert_matches!(pmv(conditions([60.0, 60.0, 0.1, 0.5]), MetabolicRate::from_met(1.2), ClothingInsulation::from_clo(0.5), options), None);
}

// --- [UNIVERSAL_THERMAL_CLIMATE_INDEX]

#[test]
fn pythermalcomfort_utci_reference_temperature_and_stress_band() -> Result<(), Failure> {
    let (got, stress) = utci(conditions([35.0, 45.0, 0.1, 0.5]), Velocity::new::<meter_per_second>(1.0)).ok_or(Failure::Missing(Missing::Utci))?;
    assert_abs_diff_eq!(got.get::<degree_celsius>(), 38.887_683, epsilon = 0.01);
    assert_eq!(stress, StressCategory::VeryStrongHeatStress);
    Ok(())
}

#[test]
fn broede_2021_zenodo_5503968_sunny_cold_reference_vector() -> Result<(), Failure> {
    let (got, stress) = utci(conditions([-30.5, 19.9, 0.1, 0.84]), Velocity::new::<meter_per_second>(2.0)).ok_or(Failure::Missing(Missing::Utci))?;
    assert_abs_diff_eq!(got.get::<degree_celsius>(), -21.4, epsilon = 0.6);
    assert_eq!(stress, StressCategory::StrongColdStress);
    Ok(())
}

#[test]
fn utci_is_unavailable_outside_the_polynomial_domain() {
    assert_eq!(utci(conditions([20.0, 20.0, 0.1, 0.5]), Velocity::new::<meter_per_second>(0.49)), None);
}

// --- [EQUIVALENT_TEMPERATURES]

#[rstest]
#[case::set(Index::Set { met: MetabolicRate::from_met(1.2), clo: ClothingInsulation::from_clo(0.5), options: SetOptions::default() }, [30.0, 35.0, 0.2, 0.6], 32.4, 0.2)]
#[case::pet(Index::Pet { met: MetabolicRate::from_met(1.2), clo: ClothingInsulation::from_clo(0.5), options: PetOptions::default() }, [30.0, 35.0, 0.2, 0.6], 33.26, 0.1)]
#[case::heat(Index::Heat(HeatIndexRothfuszOptions::default()), [32.0, 34.0, 0.3, 0.7], 40.4, 0.1)]
#[case::humidex(Index::Humidex(HumidexOptions::default()), [32.0, 34.0, 0.3, 0.7], 44.9, 0.1)]
#[case::apparent(Index::Apparent(AtOptions::default()), [32.0, 34.0, 0.3, 0.7], 38.8, 0.1)]
#[case::wind_chill(Index::WindChill(WindChillTemperatureOptions::default()), [-10.0, -10.0, 5.0, 0.5], -17.4, 0.1)]
fn pythermalcomfort_equivalent_temperature_vectors(#[case] index: Index, #[case] environment: [f64; 4], #[case] want: f64, #[case] tolerance: f64) -> Result<(), Failure> {
    let got = equivalent(conditions(environment), index).ok_or(Failure::Missing(Missing::EquivalentTemperature))?;
    assert_abs_diff_eq!(got.get::<degree_celsius>(), want, epsilon = tolerance);
    Ok(())
}

#[test]
fn measured_atmospheric_pressure_overrides_pet_options() -> Result<(), Failure> {
    let environment = Conditions { pressure: Some(Pressure::new::<pascal>(85_000.0)), ..conditions([30.0, 35.0, 0.2, 0.6]) };
    let index = Index::Pet { met: MetabolicRate::from_met(1.2), clo: ClothingInsulation::from_clo(0.5), options: PetOptions::default() };
    let got = equivalent(environment, index).ok_or(Failure::Missing(Missing::EquivalentTemperature))?;
    assert_abs_diff_eq!(got.get::<degree_celsius>(), 33.47, epsilon = 0.1);
    Ok(())
}

#[test]
fn heat_index_is_unavailable_outside_model_applicability() {
    assert_eq!(equivalent(conditions([-10.0, -10.0, 5.0, 0.5]), Index::Heat(HeatIndexRothfuszOptions::default())), None);
}
