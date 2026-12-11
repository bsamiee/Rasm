use core::assert_matches;
use std::io::Cursor;

use approx::assert_abs_diff_eq;
use jiff::Timestamp;
use jiff::tz::TimeZone;
use rasm_site::{Elevation, ElevationError, Place, Position, SiteError};
use rasm_weather::gridded::{Sampled, read};
use rasm_weather::{Hour, Hours, Refusal, WeatherError};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::{meter, millimeter};
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;
use uom::si::velocity::meter_per_second;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Geographic {
    LatLon,
    Gaussian,
}

#[derive(Clone, Copy)]
enum Conformal {
    Lambert,
    Polar,
}

#[derive(Debug, Clone, Copy)]
enum Missing {
    DeterministicForecast,
    Precipitation,
    Site,
    Temperature,
    ThreeForecastHours,
    TwoForecastHours,
    WindBearing,
    WindSpeed,
}

// --- [MODELS] --------------------------------------------------------------------------

struct Grid {
    points: u32,
    template: u16,
    payload: Vec<u8>,
}

#[derive(Clone, Copy)]
enum Forecast {
    Instant(u8),
    Statistic { start: u8, end: u8, process: u8 },
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Weather(#[from] WeatherError),
    #[error(transparent)]
    Site(#[from] SiteError),
    #[error(transparent)]
    Elevation(#[from] ElevationError),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error(transparent)]
    Integer(#[from] core::num::TryFromIntError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn signed(value: i32) -> [u8; 4] { (value.unsigned_abs() | (u32::from(value.is_negative()) << 31)).to_be_bytes() }

fn earth() -> Vec<u8> { [vec![6], vec![255; 15]].concat() }

fn geographic(kind: Geographic, rotation: Option<f32>, relative: bool) -> Grid {
    let (latitude, spacing, template) = match kind {
        Geographic::LatLon => (10_000_000, 20_000_000_u32, 0),
        Geographic::Gaussian => (35_264_390, 1, 40),
    };
    let flags = 0b0011_0000 | (u8::from(relative) << 3);
    let payload = [
        earth(),
        4_u32.to_be_bytes().to_vec(),
        2_u32.to_be_bytes().to_vec(),
        0_u32.to_be_bytes().to_vec(),
        u32::MAX.to_be_bytes().to_vec(),
        signed(-latitude).to_vec(),
        0_u32.to_be_bytes().to_vec(),
        vec![flags],
        signed(latitude).to_vec(),
        270_000_000_u32.to_be_bytes().to_vec(),
        90_000_000_u32.to_be_bytes().to_vec(),
        spacing.to_be_bytes().to_vec(),
        vec![0b0100_0000],
        rotation.map_or_else(Vec::new, |angle| [signed(0).to_vec(), 0_u32.to_be_bytes().to_vec(), angle.to_be_bytes().to_vec()].concat()),
    ]
    .concat();
    Grid { points: 8, template: template + u16::from(rotation.is_some()), payload }
}

fn projected(kind: Conformal, relative: bool) -> Grid {
    let (template, extension) = match kind {
        Conformal::Lambert => (30, [signed(30_000_000).repeat(2), signed(-90_000_000).to_vec(), 0_u32.to_be_bytes().to_vec()].concat()),
        Conformal::Polar => (20, Vec::new()),
    };
    let payload = [
        earth(),
        2_u32.to_be_bytes().to_vec(),
        2_u32.to_be_bytes().to_vec(),
        signed(60_000_000).to_vec(),
        30_000_000_u32.to_be_bytes().to_vec(),
        vec![0b0011_0000 | (u8::from(relative) << 3)],
        signed(30_000_000).to_vec(),
        0_u32.to_be_bytes().to_vec(),
        100_000_000_u32.to_be_bytes().repeat(2),
        vec![0, 0b0100_0000],
        extension,
    ]
    .concat();
    Grid { points: 4, template, payload }
}

fn message(grid: &Grid, [category, number, level]: [u8; 3], forecast: Forecast, member: Option<u8>, reference: f32, increments: &[u8]) -> Result<Vec<u8>, Failure> {
    let section = |section_number: u8, payload: Vec<u8>| -> Result<Vec<u8>, Failure> { Ok([u32::try_from(payload.len() + 5)?.to_be_bytes().to_vec(), vec![section_number], payload].concat()) };
    let date = |hour: u8| [2024_u16.to_be_bytes().to_vec(), vec![1, 1, hour, 0, 0]].concat();
    let (lead, statistical) = match forecast {
        Forecast::Instant(lead) => (lead, Vec::new()),
        Forecast::Statistic { start, end, process } => (start, [date(end), vec![1, 0, 0, 0, 0, process, 2, 1], u32::from(end - start).to_be_bytes().to_vec(), vec![255, 0, 0, 0, 0]].concat()),
    };
    let template = match (statistical.is_empty(), member) {
        (true, None) => 0_u16,
        (true, Some(_)) => 1,
        (false, None) => 8,
        (false, Some(_)) => 11,
    };
    let ensemble = member.map_or_else(Vec::new, |perturbation| vec![3, perturbation, 2]);
    let surface = if level == 0 { 1 } else { 103 };
    let payload = [
        section(1, [vec![0, 7, 0, 0, 35, 0, 1], date(0), vec![0, 1]].concat())?,
        section(3, [vec![0], grid.points.to_be_bytes().to_vec(), vec![0, 0], grid.template.to_be_bytes().to_vec(), grid.payload.clone()].concat())?,
        section(
            4,
            [
                vec![0, 0],
                template.to_be_bytes().to_vec(),
                vec![category, number, 2, 0, 1, 0, 0, 0, 1],
                u32::from(lead).to_be_bytes().to_vec(),
                vec![surface, 0],
                u32::from(level).to_be_bytes().to_vec(),
                vec![255; 6],
                ensemble,
                statistical,
            ]
            .concat(),
        )?,
        section(5, [grid.points.to_be_bytes().to_vec(), vec![0, 0], reference.to_be_bytes().to_vec(), vec![0, 0, 0, 0, if increments.is_empty() { 0 } else { 8 }, 0]].concat())?,
        section(6, vec![255])?,
        section(7, increments.to_vec())?,
        b"7777".to_vec(),
    ]
    .concat();
    Ok([b"GRIB\0\0\0\x02".to_vec(), u64::try_from(payload.len() + 16)?.to_be_bytes().to_vec(), payload].concat())
}

fn sample(latitude: f64, longitude: f64, messages: Vec<Vec<u8>>) -> Result<Sampled, Failure> {
    let place = Place { position: Position::try_new(Angle::new::<degree>(latitude), Angle::new::<degree>(longitude))?, elevation: Elevation::try_new(Length::new::<meter>(0.0))?, zone: TimeZone::UTC };
    read(&[place], [Cursor::new(messages.into_iter().flatten().collect::<Vec<_>>())])?.into_iter().next().ok_or(Failure::Missing(Missing::Site))
}

fn sampled(latitude: f64, longitude: f64, messages: Vec<Vec<u8>>) -> Result<Hours, Failure> {
    sample(latitude, longitude, messages)?.members.into_iter().find_map(|(member, hours)| member.is_none().then_some(hours)).ok_or(Failure::Missing(Missing::DeterministicForecast))
}

#[rstest]
#[case::ordinary_cell(45.0, 279.5)]
#[case::cyclic_seam(-45.0, 278.0)]
fn geographic_cells_interpolate_across_the_closing_meridian(#[case] longitude: f64, #[case] expected: f64) -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages = [1, 2].into_iter().map(|lead| message(&grid, [0, 0, 2], Forecast::Instant(lead), None, 270.0, &[0, 9, 18, 6, 10, 19, 28, 16])).collect::<Result<_, _>>()?;
    let hours = sampled(0.0, longitude, messages)?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array::<2>().ok_or(Failure::Missing(Missing::TwoForecastHours))?;
    assert_abs_diff_eq!(first.dry_bulb.ok_or(Failure::Missing(Missing::Temperature))?.get::<kelvin>(), expected, epsilon = 1.0e-10);
    assert_abs_diff_eq!(later.dry_bulb.ok_or(Failure::Missing(Missing::Temperature))?.get::<kelvin>(), expected, epsilon = 1.0e-10);
    Ok(())
}

#[rstest]
#[case::rotated_latlon(Geographic::LatLon, false, 216.869_897_645_844)]
#[case::rotated_gaussian_earth(Geographic::Gaussian, false, 216.869_897_645_844)]
#[case::rotated_latlon_grid(Geographic::LatLon, true, 306.869_897_645_844)]
#[case::rotated_gaussian_grid(Geographic::Gaussian, true, 306.869_897_645_844)]
fn rotated_grid_samples_in_native_coordinates_and_respects_vector_basis(#[case] kind: Geographic, #[case] relative: bool, #[case] expected_bearing: f64) -> Result<(), Failure> {
    let grid = geographic(kind, Some(30.0), relative);
    let messages = [1, 2]
        .into_iter()
        .flat_map(|lead| {
            [
                message(&grid, [0, 0, 2], Forecast::Instant(lead), None, 270.0, &[0, 9, 18, 6, 10, 19, 28, 16]),
                message(&grid, [2, 2, 10], Forecast::Instant(lead), None, 3.0, &[]),
                message(&grid, [2, 3, 10], Forecast::Instant(lead), None, 4.0, &[]),
            ]
        })
        .collect::<Result<_, _>>()?;
    let hours = sampled(0.0, 90.0, messages)?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array::<2>().ok_or(Failure::Missing(Missing::TwoForecastHours))?;
    assert_abs_diff_eq!(first.dry_bulb.ok_or(Failure::Missing(Missing::Temperature))?.get::<kelvin>(), 287.0, epsilon = 1.0e-10);
    let bearing = later.wind_direction.ok_or(Failure::Missing(Missing::WindBearing))?.get::<degree>();
    assert_abs_diff_eq!((bearing - expected_bearing + 180.0).rem_euclid(360.0) - 180.0, 0.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(later.wind_speed.ok_or(Failure::Missing(Missing::WindSpeed))?.get::<meter_per_second>(), 5.0, epsilon = 1.0e-10);
    Ok(())
}

#[rstest]
#[case::lambert_grid_relative(Conformal::Lambert, true, 231.869_897_645_844)]
#[case::polar_grid_relative(Conformal::Polar, true, 246.869_897_645_844)]
#[case::lambert_earth_relative(Conformal::Lambert, false, 216.869_897_645_844)]
#[case::polar_earth_relative(Conformal::Polar, false, 216.869_897_645_844)]
fn conformal_grids_rotate_winds_by_meridian_convergence(#[case] kind: Conformal, #[case] relative: bool, #[case] expected: f64) -> Result<(), Failure> {
    let grid = projected(kind, relative);
    let messages = [1, 2]
        .into_iter()
        .flat_map(|lead| [message(&grid, [2, 2, 10], Forecast::Instant(lead), None, 3.0, &[]), message(&grid, [2, 3, 10], Forecast::Instant(lead), None, 4.0, &[])])
        .collect::<Result<_, _>>()?;
    let hours = sampled(60.0, 30.0, messages)?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array::<2>().ok_or(Failure::Missing(Missing::TwoForecastHours))?;
    assert_abs_diff_eq!(first.wind_speed.ok_or(Failure::Missing(Missing::WindSpeed))?.get::<meter_per_second>(), 5.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(later.wind_direction.ok_or(Failure::Missing(Missing::WindBearing))?.get::<degree>(), expected, epsilon = 1.0e-6);
    Ok(())
}

#[rstest]
#[case::precipitation_rate(7)]
#[case::total_precipitation_rate(52)]
fn instantaneous_precipitation_rate_integrates_over_each_forecast_hour(#[case] parameter: u8) -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages = [1, 2].into_iter().map(|lead| message(&grid, [1, parameter, 0], Forecast::Instant(lead), None, f32::from(lead) / 512.0, &[])).collect::<Result<_, _>>()?;
    let hours = sampled(0.0, 45.0, messages)?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array::<2>().ok_or(Failure::Missing(Missing::TwoForecastHours))?;
    assert_abs_diff_eq!(first.precipitation.ok_or(Failure::Missing(Missing::Precipitation))?.get::<millimeter>(), 3600.0 / 512.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(later.precipitation.ok_or(Failure::Missing(Missing::Precipitation))?.get::<millimeter>(), 7200.0 / 512.0, epsilon = 1.0e-10);
    assert_eq!(later.precipitation_period.map(|period| period.get::<second>()), Some(3600.0));
    Ok(())
}

#[test]
fn accumulated_totals_differentiate_from_a_common_start() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages =
        [(1, 2.0), (2, 7.0), (3, 9.0)].into_iter().map(|(end, total)| message(&grid, [1, 8, 0], Forecast::Statistic { start: 0, end, process: 1 }, None, total, &[])).collect::<Result<_, _>>()?;
    let hours = sampled(0.0, 45.0, messages)?;
    let found = AsRef::<[Hour]>::as_ref(&hours).iter().map(|hour| hour.precipitation.map(|depth| depth.get::<millimeter>())).collect::<Vec<_>>();
    assert_eq!(found, [Some(2.0), Some(5.0), Some(2.0)]);
    Ok(())
}

#[test]
fn cumulative_average_rate_recovers_the_incremental_average() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages = [(1, 1.0 / 512.0), (2, 3.0 / 1024.0)]
        .into_iter()
        .map(|(end, rate)| message(&grid, [1, 52, 0], Forecast::Statistic { start: 0, end, process: 0 }, None, rate, &[]))
        .collect::<Result<_, _>>()?;
    let hours = sampled(0.0, 45.0, messages)?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array::<2>().ok_or(Failure::Missing(Missing::TwoForecastHours))?;
    assert_abs_diff_eq!(first.precipitation.ok_or(Failure::Missing(Missing::Precipitation))?.get::<millimeter>(), 3600.0 / 512.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(later.precipitation.ok_or(Failure::Missing(Missing::Precipitation))?.get::<millimeter>(), 7200.0 / 512.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn instantaneous_precipitation_amount_is_not_a_rate() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages = [1, 2].into_iter().map(|lead| message(&grid, [1, 8, 0], Forecast::Instant(lead), None, f32::from(lead), &[])).collect::<Result<_, _>>()?;
    let hours = sampled(0.0, 45.0, messages)?;
    let found = AsRef::<[Hour]>::as_ref(&hours).iter().map(|hour| (hour.precipitation, hour.precipitation_period)).collect::<Vec<_>>();
    assert_eq!(found, [(None, None), (None, None)]);
    Ok(())
}

#[test]
fn mercator_interpolates_the_symmetric_projected_cell_between_other_grids() -> Result<(), Failure> {
    let regular = geographic(Geographic::LatLon, None, false);
    let projected = Grid {
        points: 4,
        template: 10,
        payload: [
            earth(),
            2_u32.to_be_bytes().to_vec(),
            2_u32.to_be_bytes().to_vec(),
            signed(-10_000_000).to_vec(),
            0_u32.to_be_bytes().to_vec(),
            vec![0b0011_0000],
            signed(0).to_vec(),
            signed(10_000_000).to_vec(),
            20_000_000_u32.to_be_bytes().to_vec(),
            vec![0b0100_0000],
            0_u32.to_be_bytes().to_vec(),
            2_223_978_469_u32.to_be_bytes().to_vec(),
            2_235_356_266_u32.to_be_bytes().to_vec(),
        ]
        .concat(),
    };
    let messages = vec![
        message(&regular, [0, 0, 2], Forecast::Instant(1), None, 280.0, &[])?,
        message(&projected, [0, 0, 2], Forecast::Instant(2), None, 270.0, &[0, 10, 20, 30])?,
        message(&regular, [0, 0, 2], Forecast::Instant(3), None, 290.0, &[])?,
    ];
    let hours = sampled(0.0, 10.0, messages)?;
    let [earlier, midpoint, later] = AsRef::<[Hour]>::as_ref(&hours).as_array::<3>().ok_or(Failure::Missing(Missing::ThreeForecastHours))?;
    assert_eq!(earlier.dry_bulb.map(|value| value.get::<kelvin>()), Some(280.0));
    assert_abs_diff_eq!(midpoint.dry_bulb.ok_or(Failure::Missing(Missing::Temperature))?.get::<kelvin>(), 285.0, epsilon = 1.0e-10);
    assert_eq!(later.dry_bulb.map(|value| value.get::<kelvin>()), Some(290.0));
    Ok(())
}

#[test]
fn ensemble_members_keep_instant_fields_and_accumulation_runs_separate() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages = [(1, 1, 280.0, 1.0), (2, 1, 300.0, 5.0), (1, 2, 281.0, 4.0), (2, 2, 302.0, 7.0)]
        .into_iter()
        .flat_map(|(member, lead, temperature, total)| {
            [
                message(&grid, [0, 0, 2], Forecast::Instant(lead), Some(member), temperature, &[]),
                message(&grid, [1, 8, 0], Forecast::Statistic { start: 0, end: lead, process: 1 }, Some(member), total, &[]),
            ]
        })
        .collect::<Result<_, _>>()?;
    let found = sample(0.0, 45.0, messages)?
        .members
        .into_iter()
        .map(|(member, hours)| {
            (
                member,
                AsRef::<[Hour]>::as_ref(&hours).iter().map(|hour| (hour.dry_bulb.map(|value| value.get::<kelvin>()), hour.precipitation.map(|value| value.get::<millimeter>()))).collect::<Vec<_>>(),
            )
        })
        .collect::<Vec<_>>();
    assert_eq!(found, [(Some(1), vec![(Some(280.0), Some(1.0)), (Some(281.0), Some(3.0))]), (Some(2), vec![(Some(300.0), Some(5.0)), (Some(302.0), Some(2.0))])]);
    Ok(())
}

#[test]
fn lone_instant_without_interval_cannot_determine_hour_duration() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let expected: Timestamp = "2024-01-01T01:00:00Z".parse()?;
    let found = sample(0.0, 45.0, vec![message(&grid, [0, 0, 2], Forecast::Instant(1), None, 280.0, &[])?]);
    assert_matches!(found, Err(Failure::Weather(WeatherError::Refused { refusals })) if refusals.iter().eq([&Refusal::Instant(expected)]));
    Ok(())
}
