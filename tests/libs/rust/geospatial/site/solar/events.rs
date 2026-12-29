use core::assert_matches;
use core::num::NonZero;
use core::range::Range;

use approx::assert_abs_diff_eq;
use gauss_quad::GaussLegendre;
use itertools::Itertools as _;
use jiff::civil::{Date, Time, date, time};
use jiff::tz::{Offset, TimeZone};
use jiff::{SignedDuration, ToSpan as _};
use nalgebra::UnitQuaternion;
use nonempty_collections::nev;
use rasm_site::solar::events::{events, path, samples, windows};
use rasm_site::solar::{Input, Operation, Refraction, Sun};
use rasm_site::{Elevation, Place, Position, SiteError};
use rstest::rstest;
use solar_positioning::{HorizonState, RefractionCorrection};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::meter;
use uom::si::time::second;

use super::{nrel_sun, nrel_time};
use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DAYLIGHT_WINDOWS]

#[rstest]
#[case::sunrise_and_sunset(0.0)]
#[case::high_sun(40.0)]
fn sun_windows_open_and_close_where_the_sun_crosses_their_elevation(#[case] elevation: f64) -> Result<(), Failure> {
    let stated = Refraction::Stated(RefractionCorrection::new(820.0, 11.0)?);
    let sun = nrel_sun(Some(stated), Some(SignedDuration::from_secs(67)))?;
    let start = nrel_time(Time::midnight())?;
    let day = Range { start, end: start.checked_add(24.hours())? };
    let target = Angle::new::<degree>(elevation);
    let found = windows(&sun, day, target)?;
    let [window] = found.as_array::<1>().ok_or(core::panic::Location::caller())?;
    let (_, start_pos) = sun.position(window.start)?;
    let (_, end_pos) = sun.position(window.end)?;
    assert_abs_diff_eq!(start_pos.elevation_angle(), elevation, epsilon = 1.0e-3);
    assert_abs_diff_eq!(end_pos.elevation_angle(), elevation, epsilon = 1.0e-3);
    let middle = window.start.checked_add(window.end.duration_since(window.start) / 2)?;
    assert!(sun.position(middle)?.1.elevation_angle() > elevation, "sun stands above {elevation} degrees inside window");
    let day_events = events(&sun, day, target)?;
    assert_eq!((day_events.state_at_start, day_events.rises.len(), day_events.sets.len(), day_events.transits.len()), (HorizonState::Below, 1, 1, 1), "mid-latitude single-day event counts");
    Ok(())
}

#[test]
fn multi_day_and_inverted_intervals_count_transits_and_windows_accurately() -> Result<(), Failure> {
    let sun = nrel_sun(Some(Refraction::Standard), None)?;
    let start = nrel_time(Time::midnight())?;
    let three_days = Range { start, end: start.checked_add(72.hours())? };
    let found_events = events(&sun, three_days, Angle::default())?;
    assert_eq!((found_events.rises.len(), found_events.sets.len(), found_events.transits.len()), (3, 3, 3), "three consecutive days produce 3 rises, sets, and transits");
    assert_eq!(windows(&sun, three_days, Angle::default())?.len(), 3, "three daylight windows");
    let inverted = Range { start: three_days.end, end: three_days.start };
    assert_matches!(windows(&sun, inverted, Angle::default()), Err(SiteError::Positioning { operation: Operation::Search(_), .. }), "inverted interval is refused");
    Ok(())
}

#[rstest]
#[case::polar_day(date(2024, 6, 21), HorizonState::Above, 1, 86_400.0)]
#[case::polar_night(date(2024, 12, 21), HorizonState::Below, 0, 0.0)]
fn polar_extremes_produce_zero_crossings_and_exact_daylight_share(
    #[case] day: Date,
    #[case] expected_state: HorizonState,
    #[case] expected_windows: usize,
    #[case] expected_seconds: f64,
) -> Result<(), Failure> {
    let offset = Offset::constant(2);
    let place =
        Place { position: Position::try_new(Angle::new::<degree>(69.6492), Angle::new::<degree>(18.9553))?, elevation: Elevation::try_new(Length::new::<meter>(10.0))?, zone: TimeZone::fixed(offset) };
    let sun = Sun::new(place, Some(Refraction::Standard), None)?;
    let start = offset.to_timestamp(day.to_datetime(Time::midnight()))?;
    let interval = Range { start, end: start.checked_add(24.hours())? };
    let found_events = events(&sun, interval, Angle::default())?;
    assert_eq!(found_events.state_at_start, expected_state, "polar state at start");
    assert_eq!((found_events.rises.len(), found_events.sets.len(), found_events.transits.len()), (0, 0, 1), "no rise/set crossings with one transit");
    let found_windows = windows(&sun, interval, Angle::default())?;
    assert_eq!(found_windows.len(), expected_windows, "window count");
    let total: f64 = found_windows.iter().map(|window| window.end.duration_since(window.start).as_secs_f64()).sum();
    assert_abs_diff_eq!(total, expected_seconds, epsilon = 1.0e-6);
    Ok(())
}

// --- [DAYLIGHT_SAMPLING]

#[test]
fn samples_and_path_integrate_exact_daylight_duration() -> Result<(), Failure> {
    let sun = nrel_sun(Some(Refraction::Standard), None)?;
    let start = nrel_time(Time::midnight())?;
    let day = Range { start, end: start.checked_add(24.hours())? };
    let daylight: f64 = windows(&sun, day, Angle::default())?.iter().map(|window| window.end.duration_since(window.start).as_secs_f64()).sum();
    let rule = GaussLegendre::new(const { NonZero::new(4).unwrap() });
    assert!(samples(&sun, [], &rule)?.next().is_none(), "empty cells produce no samples");
    let night = Range { start, end: start.checked_add(3.hours())? };
    assert!(samples(&sun, [night], &rule)?.next().is_none(), "pre-dawn cell has no daylight samples");
    let hourly = start.series(1.hour()).take_while(|&at| at <= day.end).array_windows::<2>().map(|[start, end]| Range { start, end });
    let sampled_total = samples(&sun, hourly, &rule)?.map_ok(|(_, _, _, duration)| duration.get::<second>()).sum::<Result<f64, _>>()?;
    assert_abs_diff_eq!(sampled_total, daylight, epsilon = 1.0e-6);
    let steps = path(&sun, UnitQuaternion::identity(), day, SignedDuration::from_hours(1), &GaussLegendre::new(NonZero::<usize>::MIN))?;
    let path_total: f64 = steps.iter().map(|(_, duration)| duration.get::<second>()).sum();
    assert_abs_diff_eq!(path_total, daylight, epsilon = 1.0e-6);
    assert!(steps.iter().all(|(direction, _)| direction.z >= -1.0e-3), "every daylight path sample stands above horizon");
    Ok(())
}

#[test]
fn samples_omit_zero_duration_cells_without_renumbering_later_cells() -> Result<(), Failure> {
    let sun = nrel_sun(Some(Refraction::Standard), None)?;
    let start = nrel_time(time(12, 0, 0, 0))?;
    let midpoint = start.checked_add(30.minutes())?;
    let end = start.checked_add(1.hour())?;
    let rule = GaussLegendre::new(NonZero::<usize>::MIN);
    let result = samples(&sun, [Range { start: midpoint, end: midpoint }, Range { start, end }], &rule)?.collect::<Result<Vec<_>, _>>()?;
    assert_matches!(result.as_slice(), [(1, _, _, duration)] if (duration.get::<second>() - 3600.0).abs() < 1.0e-9);
    Ok(())
}

#[test]
fn samples_refuse_each_reversed_interval_in_a_daylight_batch() -> Result<(), Failure> {
    let sun = nrel_sun(Some(Refraction::Standard), None)?;
    let start = nrel_time(time(12, 0, 0, 0))?;
    let interval = Range { start, end: start.checked_add(1.hour())? };
    let reversed = Range { start: start.checked_add(45.minutes())?, end: start.checked_add(15.minutes())? };
    let rule = GaussLegendre::new(NonZero::<usize>::MIN);
    assert_matches!(samples(&sun, [interval, reversed, reversed], &rule).err(), Some(SiteError::SolarInputs { inputs }) if inputs == nev![Input::Duration(1), Input::Duration(2)]);
    Ok(())
}

#[rstest]
#[case::zero_step(SignedDuration::ZERO)]
#[case::negative_step(SignedDuration::from_secs(-60))]
fn path_refuses_non_positive_step(#[case] step: SignedDuration) -> Result<(), Failure> {
    let sun = nrel_sun(Some(Refraction::Standard), None)?;
    let start = nrel_time(Time::midnight())?;
    let day = Range { start, end: start.checked_add(1.hour())? };
    let outcome = path(&sun, UnitQuaternion::identity(), day, step, &GaussLegendre::new(NonZero::<usize>::MIN));
    assert_matches!(outcome, Err(SiteError::SolarInputs { inputs }) if inputs == nev![Input::Step(step)], "step {step}");
    Ok(())
}
