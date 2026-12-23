use core::assert_matches;
use core::f64::consts::PI;
use core::range::Range;

use approx::assert_abs_diff_eq;
use jiff::civil::{Time, date, time};
use jiff::tz::{Offset, TimeZone};
use jiff::{SignedDuration, Timestamp};
use nalgebra::{UnitQuaternion, Vector3};
use proptest::property_test;
use rasm_site::solar::{Operation, Refraction, Sun, at, direction, lapsed};
use rasm_site::{Elevation, Place, Position, SiteError};
use rstest::rstest;
use solar_positioning::RefractionCorrection;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length, ThermodynamicTemperature};
use uom::si::length::meter;
use uom::si::ratio::ratio;
use uom::si::thermodynamic_temperature::{degree_celsius, kelvin};

use super::{nrel_sun, nrel_time};
use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const SHARE_INTERVAL: Range<Timestamp> = {
    const START: i64 = 1_700_000_000;
    Range { start: Timestamp::constant(START, 0), end: Timestamp::constant(START + 100, 0) }
};

const SPA_TIME: Time = time(12, 30, 30, 0);

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SOLAR_POSITION]

#[test]
fn position_matches_nrel_spa_reference() -> Result<(), Failure> {
    let stated = Refraction::Stated(RefractionCorrection::new(820.0, 11.0)?);
    let sun = nrel_sun(Some(stated), Some(SignedDuration::from_secs(67)))?;
    let (_, found) = sun.position(nrel_time(SPA_TIME)?)?;
    assert_abs_diff_eq!(found.azimuth(), 194.340_241, epsilon = 1.0e-6);
    assert_abs_diff_eq!(found.zenith_angle(), 50.111_622, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn southern_hemisphere_summer_noon_places_sun_north() -> Result<(), Failure> {
    let offset = Offset::constant(10);
    let place =
        Place { position: Position::try_new(Angle::new::<degree>(-33.8688), Angle::new::<degree>(151.2093))?, elevation: Elevation::try_new(Length::default())?, zone: TimeZone::fixed(offset) };
    let sun = Sun::new(place, Some(Refraction::Standard), None)?;
    let noon = offset.to_timestamp(date(2024, 12, 21).at(12, 0, 0, 0))?;
    let (_, found) = sun.position(noon)?;
    assert!(found.azimuth() < 20.0 || found.azimuth() > 340.0, "Sydney solstice solar noon lies due north: {}", found.azimuth());
    assert!(found.elevation_angle() > 75.0, "Sydney summer solstice noon reaches high altitude: {}", found.elevation_angle());
    Ok(())
}

#[rstest]
#[case::dead_sea(-430.0, 290.945, 1.052_044)]
#[case::sea_level(0.0, 288.15, 1.0)]
#[case::mid_troposphere(5_000.0, 255.65, 0.533_135)]
#[case::tropopause(11_000.0, 216.65, 0.223_361)]
fn lapsed_matches_standard_atmosphere(#[case] rise: f64, #[case] expected_kelvin: f64, #[case] expected_ratio: f64) {
    let (temperature, pressure) = lapsed(ThermodynamicTemperature::new::<degree_celsius>(15.0), Length::new::<meter>(rise));
    assert_abs_diff_eq!(temperature.get::<kelvin>(), expected_kelvin, epsilon = 1.0e-9);
    assert_abs_diff_eq!(pressure.get::<ratio>(), expected_ratio, epsilon = 1.0e-6);
}

#[test]
fn refraction_and_auto_delta_t_preserve_physical_ordering() -> Result<(), Failure> {
    let standard = nrel_sun(Some(Refraction::Standard), None)?;
    let unrefracted = nrel_sun(None, Some(SignedDuration::from_secs(67)))?;
    let instant = nrel_time(SPA_TIME)?;
    let (_, with_refraction) = standard.position(instant)?;
    let (_, without_refraction) = unrefracted.position(instant)?;
    assert_abs_diff_eq!(with_refraction.azimuth(), 194.340_241, epsilon = 1.0e-2);
    assert!(with_refraction.zenith_angle() < without_refraction.zenith_angle(), "atmospheric refraction raises apparent sun altitude");
    Ok(())
}

#[test]
fn standard_refraction_refuses_extreme_altitude_below_absolute_zero() -> Result<(), Failure> {
    let place = Place { position: Position::try_new(Angle::new::<degree>(0.0), Angle::new::<degree>(0.0))?, elevation: Elevation::try_new(Length::new::<meter>(50_000.0))?, zone: TimeZone::UTC };
    let outcome = Sun::new(place, Some(Refraction::Standard), None);
    assert_matches!(outcome, Err(SiteError::Positioning { operation: Operation::Atmosphere(_), .. }), "extreme altitude lapses below 0 K and is refused");
    Ok(())
}

// --- [DIRECTION_VECTORS]

#[property_test]
fn direction_respects_arbitrary_north_orientation_and_spherical_geometry(
    #[strategy = -360.0_f64..=720.0] azimuth_deg: f64,
    #[strategy = -90.0_f64..=90.0] altitude_deg: f64,
    #[strategy = proptest::array::uniform3(-PI..PI)] turn: [f64; 3],
) {
    let north = UnitQuaternion::from_scaled_axis(Vector3::from(turn));
    let found = direction(Angle::new::<degree>(azimuth_deg), Angle::new::<degree>(altitude_deg), north);
    let (az_sin, az_cos) = azimuth_deg.to_radians().sin_cos();
    let (alt_sin, alt_cos) = altitude_deg.to_radians().sin_cos();
    let expected = north * Vector3::new(alt_cos * az_sin, alt_cos * az_cos, alt_sin);
    proptest::prop_assert!((found.into_inner().norm() - 1.0).abs() < 1.0e-12, "unit length");
    proptest::prop_assert!((found.into_inner() - expected).norm() < 1.0e-12, "rotated direction matches spherical projection");
}

#[rstest]
#[case::north(0.0, 0.0, Vector3::y())]
#[case::east(90.0, 0.0, Vector3::x())]
#[case::south(180.0, 0.0, -Vector3::y())]
#[case::west(270.0, 0.0, -Vector3::x())]
#[case::zenith(0.0, 90.0, Vector3::z())]
#[case::nadir(0.0, -90.0, -Vector3::z())]
fn direction_turns_clockwise_from_north(#[case] azimuth: f64, #[case] altitude: f64, #[case] expected: Vector3<f64>) {
    let found = direction(Angle::new::<degree>(azimuth), Angle::new::<degree>(altitude), UnitQuaternion::identity());
    assert_abs_diff_eq!((found.into_inner() - expected).norm(), 0.0, epsilon = 1.0e-12);
}

// --- [INTERVAL_INTERPOLATION]

#[rstest]
#[case::start(0.0, 0)]
#[case::midpoint(0.5, 50)]
#[case::end(1.0, 100)]
#[case::before_start(-0.5, -50)]
fn at_interpolates_interval_share(#[case] share: f64, #[case] expected_seconds: i64) -> Result<(), Failure> {
    assert_eq!(at(SHARE_INTERVAL, share)?, SHARE_INTERVAL.start.checked_add(SignedDuration::from_secs(expected_seconds))?, "share {share}");
    Ok(())
}

#[rstest]
#[case::nan(f64::NAN)]
#[case::infinite(f64::INFINITY)]
fn at_refuses_non_finite_share(#[case] share: f64) {
    assert_matches!(at(SHARE_INTERVAL, share), Err(SiteError::Time(_)), "non-finite share {share}");
}
