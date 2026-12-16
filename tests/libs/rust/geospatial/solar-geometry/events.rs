use core::assert_matches;
use core::num::NonZero;
use core::range::Range;

use approx::assert_abs_diff_eq;
use gauss_quad::GaussLegendre;
use jiff::SignedDuration;
use jiff::civil::date;
use jiff::tz::{Offset, TimeZone};
use nalgebra::UnitQuaternion;
use nonempty_collections::nev;
use rasm_site::{Elevation, Place, Position};
use rasm_solar_geometry::{Input, Operation, Refraction, SolarError, Sun, events, path, position, sampled, windows};
use rstest::rstest;
use solar_positioning::{HorizonState, RefractionCorrection};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::meter;
use uom::si::time::second;

use crate::position::golden;
use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tromso() -> Result<(Sun, TimeZone), Failure> {
    let zone = TimeZone::fixed(Offset::from_hours(2)?);
    let place = Place { position: Position::try_new(Angle::new::<degree>(69.6492), Angle::new::<degree>(18.9553))?, elevation: Elevation::try_new(Length::new::<meter>(10.0))?, zone: zone.clone() };
    Ok((Sun::new(place, Some(Refraction::Standard), None)?, zone))
}

#[rstest]
#[case::sunrise_and_sunset(0.0)]
#[case::high_sun(40.0)]
fn sun_windows_open_and_close_where_the_sun_crosses_their_elevation(#[case] elevation: f64) -> Result<(), Failure> {
    let stated = Refraction::Stated(RefractionCorrection::new(820.0, 11.0)?);
    let (sun, zone) = golden(Some(stated), Some(SignedDuration::from_secs(67)))?;
    let day = Range { start: date(2003, 10, 17).at(0, 0, 0, 0).to_zoned_datetime(zone.clone())?.timestamp(), end: date(2003, 10, 18).at(0, 0, 0, 0).to_zoned_datetime(zone)?.timestamp() };
    let found = windows(&sun, day, Angle::new::<degree>(elevation))?;
    let [window] = found.as_array::<1>().ok_or(Failure::Missing(Missing::SingleDaylightWindow))?;
    let (_, start_pos) = position(&sun, window.start)?;
    let (_, end_pos) = position(&sun, window.end)?;
    assert_abs_diff_eq!(start_pos.elevation_angle(), elevation, epsilon = 1.0e-3);
    assert_abs_diff_eq!(end_pos.elevation_angle(), elevation, epsilon = 1.0e-3);
    let middle = window.start.checked_add(window.end.duration_since(window.start) / 2)?;
    assert!(position(&sun, middle)?.1.elevation_angle() > elevation, "sun stands above {elevation} degrees inside window");
    let day_events = events(&sun, day, Angle::new::<degree>(elevation))?;
    assert_eq!((day_events.state_at_start, day_events.rises.len(), day_events.sets.len(), day_events.transits.len()), (HorizonState::Below, 1, 1, 1), "mid-latitude single-day event counts");
    Ok(())
}

#[rstest]
#[case::polar_day(2024, 6, 21, HorizonState::Above, 1, 86_400.0)]
#[case::polar_night(2024, 12, 21, HorizonState::Below, 0, 0.0)]
fn polar_extremes_produce_zero_crossings_and_exact_daylight_share(
    #[case] year: i16,
    #[case] month: i8,
    #[case] day_num: i8,
    #[case] expected_state: HorizonState,
    #[case] expected_windows: usize,
    #[case] expected_seconds: f64,
) -> Result<(), Failure> {
    let (sun, zone) = tromso()?;
    let start = date(year, month, day_num).at(0, 0, 0, 0).to_zoned_datetime(zone)?.timestamp();
    let interval = Range { start, end: start.checked_add(SignedDuration::from_hours(24))? };
    let found_events = events(&sun, interval, Angle::new::<degree>(0.0))?;
    assert_eq!(found_events.state_at_start, expected_state, "polar state at start");
    assert_eq!((found_events.rises.len(), found_events.sets.len(), found_events.transits.len()), (0, 0, 1), "no rise/set crossings with one transit");
    let found_windows = windows(&sun, interval, Angle::new::<degree>(0.0))?;
    assert_eq!(found_windows.len(), expected_windows, "window count");
    let total: f64 = found_windows.iter().map(|window| window.end.duration_since(window.start).as_secs_f64()).sum();
    assert_abs_diff_eq!(total, expected_seconds, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn multi_day_and_inverted_intervals_count_transits_and_windows_accurately() -> Result<(), Failure> {
    let (sun, zone) = golden(Some(Refraction::Standard), None)?;
    let start = date(2003, 10, 17).at(0, 0, 0, 0).to_zoned_datetime(zone.clone())?.timestamp();
    let three_days = Range { start, end: date(2003, 10, 20).at(0, 0, 0, 0).to_zoned_datetime(zone)?.timestamp() };
    let found_events = events(&sun, three_days, Angle::new::<degree>(0.0))?;
    assert_eq!((found_events.rises.len(), found_events.sets.len(), found_events.transits.len()), (3, 3, 3), "three consecutive days produce 3 rises, sets, and transits");
    assert_eq!(windows(&sun, three_days, Angle::new::<degree>(0.0))?.len(), 3, "three daylight windows");
    let inverted = Range { start: three_days.end, end: three_days.start };
    assert_matches!(windows(&sun, inverted, Angle::new::<degree>(0.0)), Err(SolarError::Positioning { operation: Operation::Search(_), .. }), "inverted interval is refused");
    Ok(())
}

#[test]
fn sampled_and_path_integrate_exact_daylight_duration() -> Result<(), Failure> {
    let (sun, zone) = golden(Some(Refraction::Standard), None)?;
    let start = date(2003, 10, 17).at(0, 0, 0, 0).to_zoned_datetime(zone.clone())?.timestamp();
    let end = date(2003, 10, 18).at(0, 0, 0, 0).to_zoned_datetime(zone)?.timestamp();
    let day = Range { start, end };
    let daylight: f64 = windows(&sun, day, Angle::new::<degree>(0.0))?.iter().map(|window| window.end.duration_since(window.start).as_secs_f64()).sum();
    let rule = GaussLegendre::new(const { NonZero::new(4).unwrap() });
    assert!(sampled(&sun, [], &rule)?.is_empty(), "empty cells produce no samples");
    let night = Range { start, end: start.checked_add(SignedDuration::from_hours(3))? };
    assert!(sampled(&sun, [night], &rule)?.is_empty(), "pre-dawn cell has no daylight samples");
    let hourly = (0..24)
        .map(|hour| -> Result<_, Failure> { Ok(Range { start: start.checked_add(SignedDuration::from_hours(hour))?, end: start.checked_add(SignedDuration::from_hours(hour + 1))? }) })
        .collect::<Result<Vec<_>, _>>()?;
    let samples = sampled(&sun, hourly, &rule)?;
    let sampled_total: f64 = samples.iter().map(|(_, _, _, duration)| duration.get::<second>()).sum();
    assert_abs_diff_eq!(sampled_total, daylight, epsilon = 1.0e-6);
    let steps = path(&sun, UnitQuaternion::identity(), day, SignedDuration::from_hours(1))?;
    let path_total: f64 = steps.iter().map(|(_, duration)| duration.get::<second>()).sum();
    assert_abs_diff_eq!(path_total, daylight, epsilon = 1.0e-6);
    assert!(steps.iter().all(|(direction, _)| direction.z >= -1.0e-3), "every daylight path sample stands above horizon");
    Ok(())
}

#[test]
fn sampled_refuses_each_reversed_interval_in_a_daylight_batch() -> Result<(), Failure> {
    let (sun, zone) = golden(Some(Refraction::Standard), None)?;
    let start = date(2003, 10, 17).at(12, 0, 0, 0).to_zoned_datetime(zone)?.timestamp();
    let end = start.checked_add(SignedDuration::from_hours(1))?;
    let interval = Range { start, end };
    let reversed = Range { start: start.checked_add(SignedDuration::from_mins(45))?, end: start.checked_add(SignedDuration::from_mins(15))? };
    let rule = GaussLegendre::new(NonZero::<usize>::MIN);
    assert_matches!(sampled(&sun, [interval, reversed, reversed], &rule), Err(SolarError::Refused { inputs }) if inputs == nev![Input::Duration(1), Input::Duration(2)]);
    Ok(())
}

#[test]
fn sampled_omits_zero_duration_cells_without_renumbering_later_cells() -> Result<(), Failure> {
    let (sun, zone) = golden(Some(Refraction::Standard), None)?;
    let start = date(2003, 10, 17).at(12, 0, 0, 0).to_zoned_datetime(zone)?.timestamp();
    let midpoint = start.checked_add(SignedDuration::from_mins(30))?;
    let end = start.checked_add(SignedDuration::from_hours(1))?;
    let rule = GaussLegendre::new(NonZero::<usize>::MIN);
    let result = sampled(&sun, [Range { start: midpoint, end: midpoint }, Range { start, end }], &rule)?;
    assert_matches!(result.as_slice(), [(1, _, _, duration)] if (duration.get::<second>() - 3600.0).abs() < 1.0e-9);
    Ok(())
}

#[rstest]
#[case::zero_step(SignedDuration::ZERO)]
#[case::negative_step(SignedDuration::from_secs(-60))]
fn path_refuses_non_positive_step(#[case] step: SignedDuration) -> Result<(), Failure> {
    let (sun, zone) = golden(Some(Refraction::Standard), None)?;
    let start = date(2003, 10, 17).at(0, 0, 0, 0).to_zoned_datetime(zone)?.timestamp();
    let day = Range { start, end: start.checked_add(SignedDuration::from_hours(1))? };
    let outcome = path(&sun, UnitQuaternion::identity(), day, step);
    assert_matches!(outcome, Err(SolarError::Refused { inputs }) if inputs == nev![Input::Step(step)], "step {step}");
    Ok(())
}
