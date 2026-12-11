use core::assert_matches;
use core::range::Range;

use approx::assert_abs_diff_eq;
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp};
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_site::{Elevation, ElevationError, Place, Position, SiteError};
use rasm_solar_geometry::{SolarError, position};
use rasm_weather::{Defect, Hour, Hours, Refusal, WeatherError, completed, elevated, resampled};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::{Angle, HeatFluxDensity, Length, Pressure, Ratio, ThermodynamicTemperature};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::length::{meter, millimeter};
use uom::si::pressure::pascal;
use uom::si::ratio::ratio;
use uom::si::thermodynamic_temperature::{degree_celsius, kelvin};
use uom::si::time::second;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    DewPoint,
    DiffuseIrradiance,
    DirectIrradiance,
    DryBulb,
    EarthSunDistance,
    ExtraterrestrialHorizontal,
    ExtraterrestrialNormal,
    Infrared,
    Precipitation,
    Pressure,
    WindDirection,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Site(#[from] SiteError),
    #[error(transparent)]
    Elevation(#[from] ElevationError),
    #[error(transparent)]
    Solar(#[from] SolarError),
    #[error(transparent)]
    Weather(#[from] WeatherError),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error("missing {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

fn place(elevation: f64) -> Result<Place, Failure> {
    Ok(Place { position: Position::try_new(Angle::new::<degree>(0.0), Angle::new::<degree>(0.0))?, elevation: Elevation::try_new(Length::new::<meter>(elevation))?, zone: TimeZone::UTC })
}

fn hour(start: Timestamp, offset: i64, seconds: i64) -> Result<Hour, jiff::Error> {
    Ok(Hour { interval: Range { start: start.checked_add(SignedDuration::from_secs(offset))?, end: start.checked_add(SignedDuration::from_secs(offset + seconds))? }, .. })
}

fn start() -> Result<Timestamp, jiff::Error> { "2024-03-20T11:30:00Z".parse() }

// --- [TIMELINE]

#[test]
fn timeline_reports_all_invalid_record_fields() -> Result<(), Failure> {
    let start = start()?;
    let outcome = Hours::try_new(
        (),
        vec![
            hour(start, 0, 3600)?,
            Hour { dry_bulb: Some(ThermodynamicTemperature::new::<kelvin>(f64::NAN)), present_weather: Some([0, 1, 2, 3, 4, 5, 6, 7, 10]), ..hour(start, 1800, 3600)? },
            hour(start, 7200, 0)?,
        ],
    );
    assert_matches!(outcome, Err(WeatherError::Refused { refusals }) if refusals.iter().copied().collect::<Vec<_>>() == [
        Refusal::Hour { index: 1, defect: Defect::Interval },
        Refusal::Hour { index: 1, defect: Defect::NonFinite },
        Refusal::Hour { index: 1, defect: Defect::Weather },
        Refusal::Hour { index: 2, defect: Defect::Interval },
    ]);
    Ok(())
}

#[rstest]
#[case::zero(0)]
#[case::negative(-1800)]
#[case::remainder(2500)]
fn resampling_refuses_impossible_resolution(#[case] seconds: i64) -> Result<(), Failure> {
    let start = start()?;
    let hours = Hours::try_new((), vec![hour(start, 0, 3600)?])?;
    let step = SignedDuration::from_secs(seconds);
    assert_matches!(resampled(&hours, step, SignedDuration::ZERO), Err(WeatherError::Refused { refusals }) if refusals.iter().copied().collect::<Vec<_>>() == [Refusal::Resolution { start, step }]);
    Ok(())
}

#[test]
fn half_hour_upsampling_interpolates_state_and_flux_at_their_distinct_times() -> Result<(), Failure> {
    let start = start()?;
    let hours = Hours::try_new(
        (),
        vec![
            Hour {
                dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(10.0)),
                global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(100.0)),
                wind_direction: Some(Angle::new::<degree>(350.0)),
                ..hour(start, 0, 3600)?
            },
            Hour {
                dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(30.0)),
                global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(300.0)),
                wind_direction: Some(Angle::new::<degree>(10.0)),
                ..hour(start, 3600, 3600)?
            },
        ],
    )?;
    let sampled = resampled(&hours, SignedDuration::from_secs(1800), SignedDuration::ZERO)?;
    let records: &[Hour] = sampled.as_ref();
    assert_eq!(records.iter().map(|hour| hour.interval.end.duration_since(start).as_secs()).collect::<Vec<_>>(), [1800, 3600, 5400, 7200]);
    let temperatures = records.iter().map(|hour| hour.dry_bulb.map(|value| value.get::<degree_celsius>())).collect::<Vec<_>>();
    assert_eq!(temperatures, [Some(10.0), Some(10.0), Some(20.0), Some(30.0)]);
    let fluxes = records.iter().map(|hour| hour.global_irradiance.map(|value| value.get::<watt_per_square_meter>())).collect::<Vec<_>>();
    assert_eq!(fluxes, [Some(100.0), Some(150.0), Some(250.0), Some(300.0)]);
    let direction = records[2].wind_direction.ok_or(Failure::Missing(Missing::WindDirection))?.get::<degree>();
    assert_abs_diff_eq!((direction + 180.0).rem_euclid(360.0) - 180.0, 0.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn coarsening_preserves_endpoint_state_and_duration_weighted_flux() -> Result<(), Failure> {
    let start = start()?;
    let hours = Hours::try_new(
        (),
        vec![
            Hour { dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(5.0)), global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(80.0)), ..hour(start, 0, 1800)? },
            Hour { dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(23.0)), global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(240.0)), ..hour(start, 1800, 5400)? },
        ],
    )?;
    let sampled = resampled(&hours, SignedDuration::from_secs(7200), SignedDuration::ZERO)?;
    let records: &[Hour] = sampled.as_ref();
    assert_eq!(
        records,
        [Hour { dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(23.0)), global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(200.0)), ..hour(start, 0, 7200)? }]
    );
    Ok(())
}

#[rstest]
#[case::too_short(7199, None)]
#[case::exact_limit(7200, Some(20.0))]
fn an_observation_gap_is_interpolated_only_when_bounded(#[case] gap: i64, #[case] expected: Option<f64>) -> Result<(), Failure> {
    let start = start()?;
    let hours = Hours::try_new(
        (),
        vec![
            Hour { dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(10.0)), ..hour(start, 0, 3600)? },
            hour(start, 3600, 3600)?,
            Hour { dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(30.0)), ..hour(start, 7200, 3600)? },
        ],
    )?;
    let sampled = resampled(&hours, SignedDuration::from_secs(3600), SignedDuration::from_secs(gap))?;
    let records: &[Hour] = sampled.as_ref();
    assert_eq!(records.iter().map(|hour| hour.dry_bulb.map(|value| value.get::<degree_celsius>())).collect::<Vec<_>>(), [Some(10.0), expected, Some(30.0)]);
    Ok(())
}

#[test]
fn disjoint_intervals_are_not_fabricated_even_when_gap_allows_interpolation() -> Result<(), Failure> {
    let start = start()?;
    let hours = Hours::try_new(
        (),
        vec![
            Hour { dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(8.0)), ..hour(start, 0, 3600)? },
            Hour { dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(24.0)), ..hour(start, 10_800, 3600)? },
        ],
    )?;
    let sampled = resampled(&hours, SignedDuration::from_secs(1800), SignedDuration::from_secs(14_400))?;
    let records: &[Hour] = sampled.as_ref();
    assert_eq!(
        records.iter().map(|hour| (hour.interval.start.duration_since(start).as_secs(), hour.dry_bulb.map(|value| value.get::<degree_celsius>()))).collect::<Vec<_>>(),
        [(0, Some(8.0)), (1800, Some(8.0)), (10_800, Some(24.0)), (12_600, Some(24.0))]
    );
    Ok(())
}

#[property_test]
fn precipitation_depth_is_conserved_at_finer_and_coarser_steps(
    #[strategy = proptest::array::uniform4(0.0_f64..100.0)] depths: [f64; 4],
    #[strategy = proptest::sample::select(vec![900_i64, 1800, 3600, 7200, 14_400])] step: i64,
) -> Result<(), TestCaseError> {
    let start = start()?;
    let source = (0_i64..)
        .zip(&depths)
        .map(|(index, depth)| Ok::<_, jiff::Error>(Hour { precipitation: Some(Length::new::<millimeter>(*depth)), ..hour(start, index * 3600, 3600)? }))
        .collect::<Result<Vec<_>, _>>()?;
    let sampled = resampled(&Hours::try_new((), source)?, SignedDuration::from_secs(step), SignedDuration::ZERO)?;
    let records: &[Hour] = sampled.as_ref();
    let found = records.iter().map(|hour| hour.precipitation.map(|value| value.get::<millimeter>()).ok_or(Failure::Missing(Missing::Precipitation))).collect::<Result<Vec<_>, _>>()?;
    let sum = found.iter().sum::<f64>();
    let expected = depths.iter().sum::<f64>();
    prop_assert!((sum - expected).abs() < 1.0e-9, "expected {expected} mm, found {sum} mm for step {step}s");
    prop_assert_eq!(
        records.iter().map(|hour| hour.precipitation_period.map(|value| value.get::<second>())).collect::<Vec<_>>(),
        vec![Some(SignedDuration::from_secs(step).as_secs_f64()); usize::try_from(14_400 / step)?]
    );
    Ok(())
}

#[property_test]
fn wind_interpolation_crosses_north_along_the_shorter_arc(#[strategy = 1.0_f64..80.0] angle: f64) -> Result<(), TestCaseError> {
    let start = start()?;
    let source =
        vec![Hour { wind_direction: Some(Angle::new::<degree>(360.0 - angle)), ..hour(start, 0, 3600)? }, Hour { wind_direction: Some(Angle::new::<degree>(angle)), ..hour(start, 3600, 3600)? }];
    let sampled = resampled(&Hours::try_new((), source)?, SignedDuration::from_secs(1800), SignedDuration::ZERO)?;
    let records: &[Hour] = sampled.as_ref();
    let direction = records[2].wind_direction.ok_or(Failure::Missing(Missing::WindDirection))?.get::<degree>();
    prop_assert!(((direction + 180.0).rem_euclid(360.0) - 180.0).abs() < 1.0e-10, "wind midpoint of 360°±{angle}° was {direction}°");
    Ok(())
}

// --- [COMPLETION]

#[rstest]
#[case::overcast(0.1, 0.991, 1.0e-9)]
#[case::low_boundary_before(0.219_999, 0.980_200_09, 1.0e-9)]
#[case::low_boundary_after(0.220_001, 0.979_927_476_054, 1.0e-9)]
#[case::partly_cloudy(0.5, 0.65915, 1.0e-9)]
#[case::high_boundary_before(0.799_999, 0.165_269_420_444, 1.0e-9)]
#[case::high_boundary_after(0.800_001, 0.165, 1.0e-9)]
fn erbs_1982_partitions_global_into_beam_and_diffuse(#[case] clearness: f64, #[case] diffuse_fraction: f64, #[case] tolerance: f64) -> Result<(), Failure> {
    let start = start()?;
    let site = place(0.0)?;
    let midpoint = start.checked_add(SignedDuration::from_secs(1800))?;
    let sun = rasm_solar_geometry::Sun::new(site.clone(), None, None)?;
    let (prepared, solar) = position(&sun, midpoint)?;
    let cosine = solar.zenith_angle().to_radians().cos();
    let distance = prepared.earth_radius_vector().ok_or(Failure::Missing(Missing::EarthSunDistance))?;
    assert!(cosine > 0.95, "equinox midday cosine = {cosine}");
    let global = clearness * 1367.0 * cosine / distance.powi(2);
    let hours = Hours::try_new(site, vec![Hour { global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(global)), ..hour(start, 0, 3600)? }])?.lit(None, None)?;
    let filled = completed(&hours)?;
    let records: &[Hour] = filled.as_ref();
    let direct = records[0].direct_irradiance.ok_or(Failure::Missing(Missing::DirectIrradiance))?.get::<watt_per_square_meter>();
    let diffuse = records[0].diffuse_irradiance.ok_or(Failure::Missing(Missing::DiffuseIrradiance))?.get::<watt_per_square_meter>();
    assert_abs_diff_eq!(diffuse / global, diffuse_fraction, epsilon = tolerance);
    assert_abs_diff_eq!(direct.mul_add(cosine, diffuse), global, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::given_beam(Some(500.0), None)]
#[case::given_diffuse(None, Some(200.0))]
fn completion_recovers_the_missing_solar_component(#[case] direct: Option<f64>, #[case] diffuse: Option<f64>) -> Result<(), Failure> {
    let start = start()?;
    let site = place(0.0)?;
    let interval = hour(start, 0, 3600)?;
    let midpoint = start.checked_add(SignedDuration::from_secs(1800))?;
    let (_, solar) = position(&rasm_solar_geometry::Sun::new(site.clone(), None, None)?, midpoint)?;
    let cosine = solar.zenith_angle().to_radians().cos();
    let global = 500.0_f64.mul_add(cosine, 200.0);
    let filled = completed(
        &Hours::try_new(
            site,
            vec![Hour {
                global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(global)),
                direct_irradiance: direct.map(HeatFluxDensity::new::<watt_per_square_meter>),
                diffuse_irradiance: diffuse.map(HeatFluxDensity::new::<watt_per_square_meter>),
                ..interval
            }],
        )?
        .lit(None, None)?,
    )?;
    let records: &[Hour] = filled.as_ref();
    assert_abs_diff_eq!(records[0].direct_irradiance.ok_or(Failure::Missing(Missing::DirectIrradiance))?.get::<watt_per_square_meter>(), 500.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(records[0].diffuse_irradiance.ok_or(Failure::Missing(Missing::DiffuseIrradiance))?.get::<watt_per_square_meter>(), 200.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn completed_extraterrestrial_irradiance_is_zero_at_night_and_near_solar_constant_at_noon() -> Result<(), Failure> {
    let start = start()?;
    let filled = completed(&Hours::try_new(place(0.0)?, vec![hour(start, 0, 3600)?, hour(start, 43_200, 3600)?])?.lit(None, None)?)?;
    let records: &[Hour] = filled.as_ref();
    let horizontal = records[0].extraterrestrial_horizontal.ok_or(Failure::Missing(Missing::ExtraterrestrialHorizontal))?.get::<watt_per_square_meter>();
    let normal = records[0].extraterrestrial_normal.ok_or(Failure::Missing(Missing::ExtraterrestrialNormal))?.get::<watt_per_square_meter>();
    assert!((1350.0..1395.0).contains(&horizontal), "equatorial equinox horizontal solar flux {horizontal}");
    assert!((1360.0..1395.0).contains(&normal), "March extraterrestrial normal solar flux {normal}");
    assert!(horizontal < normal, "hour-integrated horizontal projection {horizontal} must be less than normal {normal}");
    assert_eq!(
        (records[1].extraterrestrial_horizontal, records[1].extraterrestrial_normal),
        (Some(HeatFluxDensity::new::<watt_per_square_meter>(0.0)), Some(HeatFluxDensity::new::<watt_per_square_meter>(0.0)))
    );
    Ok(())
}

#[rstest]
#[case::clear(0.0, 341.248_084)]
#[case::overcast(1.0, 393.800_289)]
fn clark_allen_infrared_follows_the_energyplus_reference(#[case] cover: f64, #[case] infrared: f64) -> Result<(), Failure> {
    let start = start()?;
    let filled = completed(
        &Hours::try_new(
            place(0.0)?,
            vec![Hour {
                dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(20.0)),
                dew_point: Some(ThermodynamicTemperature::new::<degree_celsius>(10.0)),
                opaque_sky_cover: Some(Ratio::new::<ratio>(cover)),
                ..hour(start, 0, 3600)?
            }],
        )?
        .lit(None, None)?,
    )?;
    let records: &[Hour] = filled.as_ref();
    assert_abs_diff_eq!(records[0].infrared.ok_or(Failure::Missing(Missing::Infrared))?.get::<watt_per_square_meter>(), infrared, epsilon = 0.02);
    Ok(())
}

#[test]
fn completion_derives_saturation_dewpoint_but_retains_explicit_irradiance() -> Result<(), Failure> {
    let start = start()?;
    let measured = HeatFluxDensity::new::<watt_per_square_meter>(325.0);
    let filled = completed(
        &Hours::try_new(
            place(0.0)?,
            vec![Hour { dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(23.0)), relative_humidity: Some(Ratio::new::<ratio>(1.0)), infrared: Some(measured), ..hour(start, 0, 3600)? }],
        )?
        .lit(None, None)?,
    )?;
    let records: &[Hour] = filled.as_ref();
    let dewpoint = records[0].dew_point.ok_or(Failure::Missing(Missing::DewPoint))?.get::<degree_celsius>();
    assert_abs_diff_eq!(dewpoint, 23.0, epsilon = 1.0e-5);
    assert_eq!(records[0].infrared, Some(measured));
    assert_eq!((records[0].global_irradiance, records[0].direct_irradiance, records[0].diffuse_irradiance), (None, None, None));
    Ok(())
}

#[test]
fn empty_timeline_stays_empty_across_resampling() -> Result<(), Failure> {
    let empty = Hours::try_new((), Vec::new())?;
    assert_eq!(resampled(&empty, SignedDuration::from_secs(1800), SignedDuration::ZERO)?, empty);
    Ok(())
}

// --- [ELEVATION]

#[rstest]
#[case::at_sea_level(0.0, 288.15, 101_325.0)]
#[case::one_kilometre(1000.0, 281.65, 89_874.0)]
#[case::two_and_half_kilometres(2500.0, 271.90, 74_682.0)]
#[case::four_and_half_kilometres(4500.0, 258.90, 57_728.0)]
fn elevation_correction_matches_international_standard_atmosphere(#[case] altitude: f64, #[case] kelvins: f64, #[case] pascals: f64) -> Result<(), Failure> {
    let hours = Hours::try_new(
        place(altitude)?,
        vec![Hour { dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(15.0)), pressure: Some(Pressure::new::<pascal>(101_325.0)), ..hour(start()?, 0, 3600)? }],
    )?;
    let found = elevated(&hours, Length::new::<meter>(0.0))?;
    let records: &[Hour] = found.as_ref();
    assert_abs_diff_eq!(records[0].dry_bulb.ok_or(Failure::Missing(Missing::DryBulb))?.get::<kelvin>(), kelvins, epsilon = 1.0e-9);
    assert_abs_diff_eq!(records[0].pressure.ok_or(Failure::Missing(Missing::Pressure))?.get::<pascal>(), pascals, epsilon = 1.0);
    Ok(())
}
