use core::assert_matches;
use core::f64::consts::PI;
use core::range::Range;
use std::collections::HashMap;

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU8;
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp};
use nalgebra::{Point3, UnitQuaternion, UnitVector3, Vector3};
use ndarray::Array2;
use nonempty_collections::{NEVec, nev};
use parry3d_f64::partitioning::BvhBuildStrategy;
use rasm_proximity::{Assembly, ProximityError};
use rasm_site::{Elevation, ElevationError, Place, Position, SiteError};
use rasm_solar_geometry::{Sensor, SolarError, Sun, at, patches, position};
use rasm_weather::{Defect, Hour, Hours, Light, Matrix, Model, Refusal, Sky, Spectrum, WeatherError, irradiance, matrix};
use rstest::rstest;
use strict_num::NormalizedF64;
use typed_floats::InvalidNumber;
use typed_floats::tf64::PositiveFinite;
use uom::si::angle::degree;
use uom::si::f64::{Angle, HeatFluxDensity, Illuminance, Length, Ratio, Time};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::illuminance::lux;
use uom::si::length::{centimeter, meter};
use uom::si::ratio::ratio;
use uom::si::solid_angle::steradian;
use uom::si::time::second;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPA_UNREFRACTED_ZENITH: f64 = 50.127_954;
const DIFFUSE: f64 = 100.0;
const RADIANCE_PEREZ_NREL_RATIOS: [[f64; 3]; 8] = [
    [0.613_943_477, 0.671_376_159, 0.938_937_720],
    [1.465_822_601, 3.921_915_149, 4.812_266_165],
    [1.739_957_878, 4.122_440_717, 6.281_521_916],
    [1.600_109_056, 4.292_284_046, 6.414_681_451],
    [1.500_990_821, 4.032_856_227, 6.287_152_204],
    [3.303_354_464, 7.738_217_710, 7.246_728_534],
    [3.032_374_347, 6.252_710_123, 6.739_397_949],
    [3.842_497_224, 6.053_031_291, 6.884_284_433],
];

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
    #[error("invalid assembly: {0:?}")]
    Assembly(NEVec<ProximityError>),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error("missing {0}")]
    Missing(&'static str),
    #[error("invalid test sky {0}")]
    Kind(u8),
    #[error("expected {0:?} sensor spectrum")]
    Spectrum(Spectrum),
}

impl From<NEVec<ProximityError>> for Failure {
    fn from(value: NEVec<ProximityError>) -> Self { Self::Assembly(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn golden() -> Result<Sun, Failure> {
    let place =
        Place { position: Position::try_new(Angle::new::<degree>(39.742_476), Angle::new::<degree>(-105.1786))?, elevation: Elevation::try_new(Length::new::<meter>(1830.14))?, zone: TimeZone::UTC };
    Ok(Sun::new(place, None, Some(SignedDuration::from_secs(67)))?)
}

fn interval() -> Result<Range<Timestamp>, Failure> { Ok(Range { start: "2003-10-17T19:00:30Z".parse()?, end: "2003-10-17T20:00:30Z".parse()? }) }

fn clearness_to_dni(clearness: f64, diffuse: f64) -> f64 { (clearness - 1.0) * 1.041_f64.mul_add(SPA_UNREFRACTED_ZENITH.to_radians().powi(3), 1.0) * diffuse }

fn stated(sun: &Sun, interval: Range<Timestamp>, diffuse: f64, normal: f64) -> Result<Hour, Failure> {
    let (_, at_midpoint) = position(sun, at(interval, 0.5)?)?;
    Ok(Hour {
        interval,
        diffuse_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(diffuse)),
        direct_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(normal)),
        global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(normal.mul_add(at_midpoint.elevation_angle().to_radians().sin().max(0.0), diffuse))),
        precipitable_water: Some(Length::new::<centimeter>(1.5)),
        albedo: Some(Ratio::new::<ratio>(0.25)),
        ..
    })
}

fn cie(kind: u8) -> Result<Model, Failure> { Ok(Model::Cie(BoundedU8::<1, 15>::new(kind).ok_or(Failure::Kind(kind))?)) }

fn diffuse_horizontal(sky: &Matrix, column: usize) -> f64 {
    let configuration: &Sky = sky.as_ref();
    let radiance: &Array2<f64> = sky.as_ref();
    radiance
        .column(column)
        .iter()
        .zip(patches(configuration.subdivision, UnitQuaternion::identity()))
        .skip(1)
        .map(|(&radiance, patch)| radiance * patch.direction.z * patch.solid_angle.get::<steradian>())
        .sum()
}

fn horizontal_received(sky: &Matrix) -> Result<Vec<f64>, Failure> {
    let configuration: &Sky = sky.as_ref();
    let scene = Assembly::new(BvhBuildStrategy::default(), [])?;
    let sensor = Sensor { point: Point3::origin(), normal: Vector3::z_axis() };
    let received = irradiance(sky, UnitQuaternion::identity(), &scene, &HashMap::<usize, NormalizedF64>::new(), PositiveFinite::new(1.0e-6)?, &[sensor])?;
    match configuration.spectrum {
        Spectrum::Solar => received.left().map(|found| found.row(0).iter().map(HeatFluxDensity::get::<watt_per_square_meter>).collect()).ok_or(Failure::Spectrum(Spectrum::Solar)),
        Spectrum::Visible => received.right().map(|found| found.row(0).iter().map(Illuminance::get::<lux>).collect()).ok_or(Failure::Spectrum(Spectrum::Visible)),
    }
}

#[track_caller]
fn assert_distribution(sky: &Matrix, expected: [f64; 3]) {
    let radiance: &Array2<f64> = sky.as_ref();
    assert_eq!(radiance.dim(), (146, 1));
    let zenith = radiance[(145, 0)];
    [1, 16, 97].into_iter().zip(expected).for_each(|(patch, expected_ratio)| assert_abs_diff_eq!(radiance[(patch, 0)] / zenith, expected_ratio, epsilon = 3.0e-6));
}

#[rstest]
#[case::edge_1_below(1.0649, 0)]
#[case::edge_1_above(1.0651, 1)]
#[case::edge_2_below(1.2299, 1)]
#[case::edge_2_above(1.2301, 2)]
#[case::edge_3_below(1.4999, 2)]
#[case::edge_3_above(1.5001, 3)]
#[case::edge_4_below(1.9499, 3)]
#[case::edge_4_above(1.9501, 4)]
#[case::edge_5_below(2.7999, 4)]
#[case::edge_5_above(2.8001, 5)]
#[case::edge_6_below(4.4999, 5)]
#[case::edge_6_above(4.5001, 6)]
#[case::edge_7_below(6.1999, 6)]
#[case::edge_7_above(6.2001, 7)]
fn perez_1993_distribution_and_horizontal_energy(#[case] clearness: f64, #[case] bin: usize) -> Result<(), Failure> {
    let sun = golden()?;
    let hour = stated(&sun, interval()?, DIFFUSE, clearness_to_dni(clearness, DIFFUSE))?;
    let global = hour.global_irradiance.ok_or(Failure::Missing("fixture GHI"))?.get::<watt_per_square_meter>();
    let hours = Hours::try_new(sun, vec![hour])?;
    let (groups, sky) = matrix(&hours, Sky { .. }, |_, _| Some(0))?;
    assert_eq!(groups, [(0, Time::new::<second>(3600.0))]);
    assert_distribution(&sky, RADIANCE_PEREZ_NREL_RATIOS[bin]);
    assert_abs_diff_eq!(diffuse_horizontal(&sky, 0), DIFFUSE, epsilon = 1.0e-9);
    assert_abs_diff_eq!(horizontal_received(&sky)?[0], global, epsilon = 1.0e-9);
    let radiance: &Array2<f64> = sky.as_ref();
    assert_abs_diff_eq!(radiance[(0, 0)], 0.25 * global / PI, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::bin_1(1.03, 12_366.292_680, 308.543_642)]
#[case::bin_2(1.15, 11_793.256_026, 2_392.312_105)]
#[case::bin_3(1.36, 12_497.973_677, 6_094.508_105)]
#[case::bin_4(1.7, 13_212.810_878, 11_766.906_409)]
#[case::bin_5(2.3, 14_677.867_593, 21_607.318_709)]
#[case::bin_6(3.6, 15_182.731_008, 44_462.041_808)]
#[case::bin_7(5.3, 14_117.860_658, 74_242.272_537)]
#[case::bin_8(8.0, 14_112.654_062, 120_579.631_574)]
fn perez_1990_efficacy_uses_measured_brightness(#[case] clearness: f64, #[case] diffuse: f64, #[case] normal: f64) -> Result<(), Failure> {
    let sun = golden()?;
    let hour = stated(&sun, interval()?, DIFFUSE, clearness_to_dni(clearness, DIFFUSE))?;
    let hours = Hours::try_new(sun, vec![hour])?;
    let (_, sky) = matrix(&hours, Sky { spectrum: Spectrum::Visible, .. }, |_, _| Some(0))?;
    let beams: &[(usize, UnitVector3<f64>, f64)] = sky.as_ref();
    assert_eq!(beams.len(), 1);
    assert_eq!(beams[0].0, 0);
    assert_abs_diff_eq!(diffuse_horizontal(&sky, 0), diffuse, epsilon = 1.0e-3);
    assert_abs_diff_eq!(beams[0].2, normal, epsilon = 1.0e-3);
    assert_abs_diff_eq!(horizontal_received(&sky)?[0], normal.mul_add(SPA_UNREFRACTED_ZENITH.to_radians().cos(), diffuse), epsilon = 2.0e-3);
    Ok(())
}

#[rstest]
#[case::sky_1(1, [0.336_512_022, 0.336_512_022, 0.805_391_386])]
#[case::sky_2(2, [0.224_500_573, 0.401_381_901, 1.400_965_400])]
#[case::sky_3(3, [0.669_575_988, 0.669_575_988, 0.891_932_601])]
#[case::sky_4(4, [0.446_700_810, 0.798_651_059, 1.551_502_456])]
#[case::sky_5(5, [1.0, 1.0, 1.0])]
#[case::sky_6(6, [0.667_139_828, 1.192_771_355, 1.739_483_963])]
#[case::sky_7(7, [0.663_809_515, 1.339_922_124, 2.699_394_626])]
#[case::sky_8(8, [0.617_400_109, 1.484_793_547, 3.823_447_736])]
#[case::sky_9(9, [1.568_796_853, 2.804_833_214, 2.304_364_651])]
#[case::sky_10(10, [1.560_965_533, 3.150_862_117, 3.575_997_071])]
#[case::sky_11(11, [1.451_832_596, 3.491_531_079, 5.065_075_618])]
#[case::sky_12(12, [2.148_946_944, 5.168_030_435, 5.307_180_048])]
#[case::sky_13(13, [1.639_732_069, 5.613_867_998, 6.572_232_494])]
#[case::sky_14(14, [2.576_789_942, 8.822_025_784, 6.826_359_048])]
#[case::sky_15(15, [1.561_229_278, 9.415_214_781, 7.544_398_856])]
fn iso_15469_cie_distribution_and_horizontal_energy(#[case] kind: u8, #[case] ratios: [f64; 3]) -> Result<(), Failure> {
    let sun = golden()?;
    let hour = stated(&sun, interval()?, DIFFUSE, 400.0)?;
    let global = hour.global_irradiance.ok_or(Failure::Missing("fixture GHI"))?.get::<watt_per_square_meter>();
    let hours = Hours::try_new(sun, vec![hour])?;
    let (_, sky) = matrix(&hours, Sky { model: cie(kind)?, .. }, |_, _| Some(0))?;
    assert_distribution(&sky, ratios);
    assert_abs_diff_eq!(diffuse_horizontal(&sky, 0), DIFFUSE, epsilon = 1.0e-9);
    assert_abs_diff_eq!(horizontal_received(&sky)?[0], global, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::zero(0.0, 0.0)]
#[case::sub_threshold(0.000_04, 0.000_05)]
#[case::only_beam(0.0, 400.0)]
#[case::only_diffuse(100.0, 0.0)]
fn horizontal_energy_is_conserved_even_at_zero_and_sub_threshold(#[case] diffuse: f64, #[case] normal: f64) -> Result<(), Failure> {
    let sun = golden()?;
    let hour = stated(&sun, interval()?, diffuse, normal)?;
    let global = hour.global_irradiance.ok_or(Failure::Missing("fixture GHI"))?.get::<watt_per_square_meter>();
    let (_, sky) = matrix(&Hours::try_new(sun, vec![hour])?, Sky { .. }, |_, _| Some(0))?;
    assert_abs_diff_eq!(diffuse_horizontal(&sky, 0), diffuse, epsilon = 1.0e-9);
    assert_abs_diff_eq!(horizontal_received(&sky)?[0], global, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn clipped_perez_distribution_falls_back_to_uniform_conservative_sky() -> Result<(), Failure> {
    let sun = golden()?;
    let diffuse = 1800.0;
    let hour = stated(&sun, interval()?, diffuse, clearness_to_dni(1.03, diffuse))?;
    let (_, sky) = matrix(&Hours::try_new(sun, vec![hour])?, Sky { .. }, |_, _| Some(0))?;
    assert_distribution(&sky, [1.0; 3]);
    assert_abs_diff_eq!(diffuse_horizontal(&sky, 0), diffuse, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::diffuse(Light::Diffuse, 10_000.0)]
#[case::direct(Light::Direct, 20_000.0 * SPA_UNREFRACTED_ZENITH.to_radians().cos())]
#[case::global(Light::Global, 20_000.0_f64.mul_add(SPA_UNREFRACTED_ZENITH.to_radians().cos(), 10_000.0))]
fn visible_measured_illuminance_takes_precedence_and_respects_light_kind(#[case] light: Light, #[case] expected: f64) -> Result<(), Failure> {
    let sun = golden()?;
    let hour = Hour { diffuse_illuminance: Some(Illuminance::new::<lux>(10_000.0)), direct_illuminance: Some(Illuminance::new::<lux>(20_000.0)), ..stated(&sun, interval()?, DIFFUSE, 400.0)? };
    let (_, sky) = matrix(&Hours::try_new(sun, vec![hour])?, Sky { model: cie(5)?, spectrum: Spectrum::Visible, light, .. }, |_, _| Some(0))?;
    assert_abs_diff_eq!(horizontal_received(&sky)?[0], expected, epsilon = 1.0e-3);
    Ok(())
}

#[test]
fn cie_diffuse_needs_no_direct_measurement_but_global_does() -> Result<(), Failure> {
    let sun = golden()?;
    let hour = Hour { interval: interval()?, diffuse_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(DIFFUSE)), .. };
    let hours = Hours::try_new(sun, vec![hour])?;
    let (_, sky) = matrix(&hours, Sky { model: cie(5)?, light: Light::Diffuse, .. }, |_, _| Some(0))?;
    assert_abs_diff_eq!(horizontal_received(&sky)?[0], DIFFUSE, epsilon = 1.0e-9);
    assert_matches!(matrix(&hours, Sky { model: cie(5)?, .. }, |_, _| Some(0)), Err(WeatherError::Refused { refusals }) if refusals == nev![Refusal::Hour { index: 0, defect: Defect::Incomplete }]);
    Ok(())
}

#[test]
fn groups_are_sorted_and_weighted_by_elapsed_time_instead_of_sample_count() -> Result<(), Failure> {
    let sun = golden()?;
    let start = interval()?.start;
    let stamp = |minutes: i64| start.checked_add(SignedDuration::from_mins(minutes));
    let records = vec![
        stated(&sun, Range { start, end: stamp(10)? }, 300.0, 0.0)?,
        stated(&sun, Range { start: stamp(10)?, end: stamp(30)? }, 90.0, 0.0)?,
        Hour { interval: Range { start: stamp(30)?, end: stamp(40)? }, .. },
        stated(&sun, Range { start: stamp(40)?, end: stamp(60)? }, 150.0, 0.0)?,
    ];
    let hours = Hours::try_new(sun, records)?;
    let (groups, sky) = matrix(&hours, Sky { model: cie(5)?, .. }, |time, _| match time.minute() {
        0 | 40 => Some(2),
        10 => Some(1),
        _ => None,
    })?;
    assert_eq!(groups, [(1, Time::new::<second>(1200.0)), (2, Time::new::<second>(1800.0))]);
    let expected = [90.0, 200.0];
    assert_abs_diff_eq!(horizontal_received(&sky)?.as_slice(), expected.as_slice(), epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::default(None, None, 0.2)]
#[case::record(None, Some(0.25), 0.25)]
#[case::override_record(Some(0.7), Some(0.25), 0.7)]
#[case::override_default(Some(0.7), None, 0.7)]
fn lambertian_ground_uses_explicit_reflectance_before_record_albedo(#[case] reflectance: Option<f64>, #[case] albedo: Option<f64>, #[case] expected: f64) -> Result<(), Failure> {
    let sun = golden()?;
    let hour = Hour { albedo: albedo.map(Ratio::new::<ratio>), ..stated(&sun, interval()?, DIFFUSE, 400.0)? };
    let global = hour.global_irradiance.ok_or(Failure::Missing("fixture GHI"))?.get::<watt_per_square_meter>();
    let (_, sky) = matrix(&Hours::try_new(sun, vec![hour])?, Sky { model: cie(5)?, reflectance: reflectance.map(Ratio::new::<ratio>), .. }, |_, _| Some(0))?;
    let radiance: &Array2<f64> = sky.as_ref();
    assert_abs_diff_eq!(radiance[(0, 0)], expected * global / PI, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn nighttime_beam_is_not_distributed_to_sky_or_sensor() -> Result<(), Failure> {
    let sun = golden()?;
    let day = interval()?;
    let half_day = SignedDuration::from_hours(12);
    let night = Range { start: day.start.checked_sub(half_day)?, end: day.end.checked_sub(half_day)? };
    let hour = stated(&sun, night, 0.0, 400.0)?;
    assert_eq!(hour.global_irradiance, Some(HeatFluxDensity::new::<watt_per_square_meter>(0.0)));
    let (_, sky) = matrix(&Hours::try_new(sun, vec![hour])?, Sky { .. }, |_, _| Some(0))?;
    let beams: &[(usize, UnitVector3<f64>, f64)] = sky.as_ref();
    assert!(beams.is_empty(), "sun below the horizon must emit no beam tuple");
    let radiance: &Array2<f64> = sky.as_ref();
    assert_eq!(radiance, &Array2::<f64>::zeros((146, 1)));
    assert_abs_diff_eq!(horizontal_received(&sky)?[0], 0.0, epsilon = 1.0e-9);
    Ok(())
}
