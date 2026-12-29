use core::assert_matches;
use core::panic::Location;
use core::range::Range;
use std::io::Cursor;

use approx::assert_abs_diff_eq;
use jiff::Timestamp;
use rasm_weather::gridded::{Sampled, Sampler};
use rasm_weather::{Hour, Hours, Refusal, WeatherError};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::Length;
use uom::si::length::{meter, millimeter};
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;
use uom::si::velocity::meter_per_second;

use crate::errors::Failure;
use crate::fixtures::place;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sampled<'message>(latitude: f64, longitude: f64, messages: impl IntoIterator<Item = Message<'message>>) -> Result<Hours, Failure> {
    sample(latitude, longitude, messages)?.members.remove(&None).ok_or(Failure::Missing(Location::caller()))
}

fn sample<'message>(latitude: f64, longitude: f64, messages: impl IntoIterator<Item = Message<'message>>) -> Result<Sampled, Failure> {
    let mut wire = Vec::new();
    messages.into_iter().try_for_each(|message| write_message(message, &mut wire))?;
    Sampler::new(&[place(latitude, longitude, 0.0)?], Length::new::<meter>(2.0), Length::new::<meter>(10.0)).read([Cursor::new(wire)])?.into_iter().next().ok_or(Failure::Missing(Location::caller()))
}

fn signed(value: i32) -> [u8; 4] { (value.unsigned_abs() | (u32::from(value.is_negative()) << 31)).to_be_bytes() }

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [GRIDS]

#[derive(Clone, Copy)]
enum Conformal {
    Lambert,
    Polar,
}

#[derive(Clone, Copy)]
enum Geographic {
    LatLon,
    Gaussian,
}

struct Grid {
    points: u32,
    template: u16,
    payload: Vec<u8>,
}

const EARTH: [u8; 16] = [6, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255];

fn geographic(kind: Geographic, rotation: Option<f32>, relative: bool) -> Grid {
    let (latitude, spacing, template) = match kind {
        Geographic::LatLon => (10_000_000, 20_000_000_u32, 0),
        Geographic::Gaussian => (35_264_390, 1, 40),
    };
    let flags = 0b0011_0000 | (u8::from(relative) << 3);
    let rotated_pole = rotation.map(|angle| [signed(0), 0_u32.to_be_bytes(), angle.to_be_bytes()]);
    let payload: &[&[u8]] = &[
        &EARTH,
        &4_u32.to_be_bytes(),
        &2_u32.to_be_bytes(),
        &0_u32.to_be_bytes(),
        &u32::MAX.to_be_bytes(),
        &signed(-latitude),
        &0_u32.to_be_bytes(),
        &[flags],
        &signed(latitude),
        &270_000_000_u32.to_be_bytes(),
        &90_000_000_u32.to_be_bytes(),
        &spacing.to_be_bytes(),
        &[0b0100_0000],
        rotated_pole.as_slice().as_flattened().as_flattened(),
    ];
    Grid { points: 8, template: template + u16::from(rotation.is_some()), payload: payload.concat() }
}

fn projected(kind: Conformal, relative: bool) -> Grid {
    let (template, parallels) = match kind {
        Conformal::Lambert => (30, Some([signed(30_000_000), signed(30_000_000), signed(-90_000_000), 0_u32.to_be_bytes()])),
        Conformal::Polar => (20, None),
    };
    let spacing = 100_000_000_u32.to_be_bytes();
    let payload: &[&[u8]] = &[
        &EARTH,
        &2_u32.to_be_bytes(),
        &2_u32.to_be_bytes(),
        &signed(60_000_000),
        &30_000_000_u32.to_be_bytes(),
        &[0b0011_0000 | (u8::from(relative) << 3)],
        &signed(30_000_000),
        &0_u32.to_be_bytes(),
        &spacing,
        &spacing,
        &[0, 0b0100_0000],
        parallels.as_slice().as_flattened().as_flattened(),
    ];
    Grid { points: 4, template, payload: payload.concat() }
}

// --- [FORECAST_MESSAGES]

#[derive(Clone, Copy)]
enum Field {
    Temperature,
    EastwardWind,
    NorthwardWind,
    Precipitation,
    PrecipitationRate,
    TotalPrecipitationRate,
}

#[derive(Clone, Copy)]
enum Forecast {
    Instant(u8),
    Average(Range<u8>),
    Accumulation(Range<u8>),
}

struct Message<'message> {
    grid: &'message Grid,
    field: Field,
    forecast: Forecast,
    reference: f32,
    member: Option<u8> = None,
    increments: &'message [u8] = &[],
}

fn successive_instants<'message, const N: usize>(grid: &'message Grid, fields: [(Field, f32, &'message [u8]); N]) -> impl Iterator<Item = Message<'message>> {
    [1, 2].into_iter().flat_map(move |lead| fields.map(|(field, reference, increments)| Message { grid, field, forecast: Forecast::Instant(lead), reference, increments, .. }))
}

fn write_message(Message { grid, field, forecast, member, reference, increments }: Message<'_>, wire: &mut Vec<u8>) -> Result<(), Failure> {
    let [category, parameter, level] = match field {
        Field::Temperature => [0, 0, 2],
        Field::EastwardWind => [2, 2, 10],
        Field::NorthwardWind => [2, 3, 10],
        Field::Precipitation => [1, 8, 0],
        Field::PrecipitationRate => [1, 7, 0],
        Field::TotalPrecipitationRate => [1, 52, 0],
    };
    let [high, low] = 2024_u16.to_be_bytes();
    let date = |hour| [high, low, 1, 1, hour, 0, 0];
    let (lead, interval) = match forecast {
        Forecast::Instant(lead) => (lead, None),
        Forecast::Average(Range { start, end }) => (start, Some((end, 0))),
        Forecast::Accumulation(Range { start, end }) => (start, Some((end, 1))),
    };
    let valid_time = interval.map(|(end, _)| date(end));
    let processing = interval.map(|(_, process)| [1, 0, 0, 0, 0, process, 2, 1]);
    let duration = interval.map(|(end, _)| u32::from(end - lead).to_be_bytes());
    let missing_increment = interval.map(|_| [255, 0, 0, 0, 0]);
    let template = match (interval, member) {
        (None, None) => 0_u16,
        (None, Some(_)) => 1,
        (Some(_), None) => 8,
        (Some(_), Some(_)) => 11,
    };
    let ensemble = member.map(|perturbation| [3, perturbation, 2]);
    let surface = match level {
        0 => 1,
        _ => 103,
    };

    let points = grid.points.to_be_bytes();
    let sections: [(u8, &[&[u8]]); _] = [
        (1, &[&[0, 7, 0, 0, 35, 0, 1], &date(0), &[0, 1]]),
        (3, &[&[0], &points, &[0, 0], &grid.template.to_be_bytes(), &grid.payload]),
        (4, &[
            &[0, 0],
            &template.to_be_bytes(),
            &[category, parameter, 2, 0, 1, 0, 0, 0, 1],
            &u32::from(lead).to_be_bytes(),
            &[surface, 0],
            &u32::from(level).to_be_bytes(),
            &[255; 6],
            ensemble.as_slice().as_flattened(),
            valid_time.as_slice().as_flattened(),
            processing.as_slice().as_flattened(),
            duration.as_slice().as_flattened(),
            missing_increment.as_slice().as_flattened(),
        ]),
        (5, &[&points, &[0, 0], &reference.to_be_bytes(), &[0, 0, 0, 0, 8 * u8::from(!increments.is_empty()), 0]]),
        (6, &[&[255]]),
        (7, &[increments]),
    ];
    let sections = sections.map(|(number, fields)| (number, fields, 5 + fields.iter().map(|bytes| bytes.len()).sum::<usize>()));

    let (indicator, end) = (b"GRIB\0\0\0\x02", b"7777");
    let message_length = indicator.len() + size_of::<u64>() + sections.iter().map(|(_, _, length)| length).sum::<usize>() + end.len();
    wire.reserve(message_length);
    wire.extend_from_slice(indicator);
    wire.extend_from_slice(&u64::try_from(message_length)?.to_be_bytes());
    sections.into_iter().try_for_each(|(number, fields, length)| -> Result<(), Failure> {
        wire.extend_from_slice(&u32::try_from(length)?.to_be_bytes());
        wire.push(number);
        fields.iter().for_each(|bytes| wire.extend_from_slice(bytes));
        Ok(())
    })?;
    wire.extend_from_slice(end);
    Ok(())
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SPATIAL_SAMPLING]

#[rstest]
#[case::ordinary_cell(45.0, 279.5)]
#[case::cyclic_seam(-45.0, 278.0)]
fn geographic_cells_interpolate_across_the_closing_meridian(#[case] longitude: f64, #[case] expected: f64) -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let hours = sampled(0.0, longitude, successive_instants(&grid, [(Field::Temperature, 270.0, &[0, 9, 18, 6, 10, 19, 28, 16])]))?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array().ok_or(Location::caller())?;
    assert_abs_diff_eq!(first.dry_bulb.ok_or(Location::caller())?.get::<kelvin>(), expected, epsilon = 1.0e-10);
    assert_abs_diff_eq!(later.dry_bulb.ok_or(Location::caller())?.get::<kelvin>(), expected, epsilon = 1.0e-10);
    Ok(())
}

#[rstest]
#[case::rotated_latlon(Geographic::LatLon, false, 216.869_897_645_844)]
#[case::rotated_gaussian_earth(Geographic::Gaussian, false, 216.869_897_645_844)]
#[case::rotated_latlon_grid(Geographic::LatLon, true, 306.869_897_645_844)]
#[case::rotated_gaussian_grid(Geographic::Gaussian, true, 306.869_897_645_844)]
fn rotated_grid_samples_in_native_coordinates_and_respects_vector_basis(#[case] kind: Geographic, #[case] relative: bool, #[case] expected_bearing: f64) -> Result<(), Failure> {
    let grid = geographic(kind, Some(30.0), relative);
    let fields = [(Field::Temperature, 270.0, &[0, 9, 18, 6, 10, 19, 28, 16][..]), (Field::EastwardWind, 3.0, &[]), (Field::NorthwardWind, 4.0, &[])];
    let hours = sampled(0.0, 90.0, successive_instants(&grid, fields))?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array().ok_or(Location::caller())?;
    assert_abs_diff_eq!(first.dry_bulb.ok_or(Location::caller())?.get::<kelvin>(), 287.0, epsilon = 1.0e-10);
    let bearing = later.wind_direction.ok_or(Location::caller())?.get::<degree>();
    assert_abs_diff_eq!((bearing - expected_bearing + 180.0).rem_euclid(360.0) - 180.0, 0.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(later.wind_speed.ok_or(Location::caller())?.get::<meter_per_second>(), 5.0, epsilon = 1.0e-10);
    Ok(())
}

#[rstest]
#[case::lambert_grid_relative(Conformal::Lambert, true, 231.869_897_645_844)]
#[case::polar_grid_relative(Conformal::Polar, true, 246.869_897_645_844)]
#[case::lambert_earth_relative(Conformal::Lambert, false, 216.869_897_645_844)]
#[case::polar_earth_relative(Conformal::Polar, false, 216.869_897_645_844)]
fn conformal_grids_rotate_winds_by_meridian_convergence(#[case] kind: Conformal, #[case] relative: bool, #[case] expected: f64) -> Result<(), Failure> {
    let grid = projected(kind, relative);
    let hours = sampled(60.0, 30.0, successive_instants(&grid, [(Field::EastwardWind, 3.0, &[]), (Field::NorthwardWind, 4.0, &[])]))?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array().ok_or(Location::caller())?;
    assert_abs_diff_eq!(first.wind_speed.ok_or(Location::caller())?.get::<meter_per_second>(), 5.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(later.wind_direction.ok_or(Location::caller())?.get::<degree>(), expected, epsilon = 1.0e-6);
    Ok(())
}

#[test]
fn mercator_interpolates_the_symmetric_projected_cell_between_other_grids() -> Result<(), Failure> {
    let regular = geographic(Geographic::LatLon, None, false);
    let projected = Grid {
        points: 4,
        template: 10,
        payload: [
            EARTH.as_slice(),
            &2_u32.to_be_bytes(),
            &2_u32.to_be_bytes(),
            &signed(-10_000_000),
            &0_u32.to_be_bytes(),
            &[0b0011_0000],
            &signed(0),
            &signed(10_000_000),
            &20_000_000_u32.to_be_bytes(),
            &[0b0100_0000],
            &0_u32.to_be_bytes(),
            &2_223_978_469_u32.to_be_bytes(),
            &2_235_356_266_u32.to_be_bytes(),
        ]
        .concat(),
    };
    let cells = [(&regular, 1, 280.0, &[][..]), (&projected, 2, 270.0, &[0, 10, 20, 30]), (&regular, 3, 290.0, &[])];
    let messages = cells.map(|(grid, lead, reference, increments)| Message { grid, field: Field::Temperature, forecast: Forecast::Instant(lead), reference, increments, .. });
    let hours = sampled(0.0, 10.0, messages)?;
    let [earlier, midpoint, later] = AsRef::<[Hour]>::as_ref(&hours).as_array().ok_or(Location::caller())?;
    assert_eq!(earlier.dry_bulb.map(|value| value.get::<kelvin>()), Some(280.0));
    assert_abs_diff_eq!(midpoint.dry_bulb.ok_or(Location::caller())?.get::<kelvin>(), 285.0, epsilon = 1.0e-10);
    assert_eq!(later.dry_bulb.map(|value| value.get::<kelvin>()), Some(290.0));
    Ok(())
}

// --- [FORECAST_INTERVALS]

#[test]
fn lone_instant_without_interval_cannot_determine_hour_duration() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let expected: Timestamp = "2024-01-01T01:00:00Z".parse()?;
    let found = sample(0.0, 45.0, [Message { grid: &grid, field: Field::Temperature, forecast: Forecast::Instant(1), reference: 280.0, .. }]);
    assert_matches!(found, Err(Failure::Weather(WeatherError::Refused { refusals })) if refusals.iter().eq([&Refusal::Instant(expected)]));
    Ok(())
}

#[rstest]
#[case::precipitation_rate(Field::PrecipitationRate)]
#[case::total_precipitation_rate(Field::TotalPrecipitationRate)]
fn instantaneous_precipitation_rate_integrates_over_each_forecast_hour(#[case] field: Field) -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages = [1, 2].map(|lead| Message { grid: &grid, field, forecast: Forecast::Instant(lead), reference: f32::from(lead) / 512.0, .. });
    let hours = sampled(0.0, 45.0, messages)?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array().ok_or(Location::caller())?;
    assert_abs_diff_eq!(first.precipitation.ok_or(Location::caller())?.get::<millimeter>(), 3600.0 / 512.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(later.precipitation.ok_or(Location::caller())?.get::<millimeter>(), 7200.0 / 512.0, epsilon = 1.0e-10);
    assert_eq!(later.precipitation_period.map(|period| period.get::<second>()), Some(3600.0));
    Ok(())
}

#[test]
fn instantaneous_precipitation_amount_is_not_a_rate() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages = [1, 2].map(|lead| Message { grid: &grid, field: Field::Precipitation, forecast: Forecast::Instant(lead), reference: f32::from(lead), .. });
    let hours = sampled(0.0, 45.0, messages)?;
    let found = AsRef::<[Hour]>::as_ref(&hours).iter().map(|hour| (hour.precipitation, hour.precipitation_period)).collect::<Vec<_>>();
    assert_eq!(found, [(None, None), (None, None)]);
    Ok(())
}

#[test]
fn cumulative_average_rate_recovers_the_incremental_average() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages = [(1, 1.0 / 512.0), (2, 3.0 / 1024.0)].map(|(end, reference)| Message {
        grid: &grid,
        field: Field::TotalPrecipitationRate,
        forecast: Forecast::Average(Range { start: 0, end }),
        reference,
        ..
    });
    let hours = sampled(0.0, 45.0, messages)?;
    let [first, later] = AsRef::<[Hour]>::as_ref(&hours).as_array().ok_or(Location::caller())?;
    assert_abs_diff_eq!(first.precipitation.ok_or(Location::caller())?.get::<millimeter>(), 3600.0 / 512.0, epsilon = 1.0e-10);
    assert_abs_diff_eq!(later.precipitation.ok_or(Location::caller())?.get::<millimeter>(), 7200.0 / 512.0, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn accumulated_totals_differentiate_from_a_common_start() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages =
        [(1, 2.0), (2, 7.0), (3, 9.0)].map(|(end, reference)| Message { grid: &grid, field: Field::Precipitation, forecast: Forecast::Accumulation(Range { start: 0, end }), reference, .. });
    let hours = sampled(0.0, 45.0, messages)?;
    let found = AsRef::<[Hour]>::as_ref(&hours).iter().map(|hour| hour.precipitation.map(|depth| depth.get::<millimeter>())).collect::<Vec<_>>();
    assert_eq!(found, [Some(2.0), Some(5.0), Some(2.0)]);
    Ok(())
}

// --- [ENSEMBLE_MEMBERS]

#[test]
fn ensemble_members_keep_instant_fields_and_accumulation_runs_separate() -> Result<(), Failure> {
    let grid = geographic(Geographic::LatLon, None, false);
    let messages = [(1, 1, 280.0, 1.0), (2, 1, 300.0, 5.0), (1, 2, 281.0, 4.0), (2, 2, 302.0, 7.0)].into_iter().flat_map(|(member, lead, temperature, total)| {
        [Message { grid: &grid, field: Field::Temperature, forecast: Forecast::Instant(lead), reference: temperature, member: Some(member), .. }, Message {
            grid: &grid,
            field: Field::Precipitation,
            forecast: Forecast::Accumulation(Range { start: 0, end: lead }),
            reference: total,
            member: Some(member),
            ..
        }]
    });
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
