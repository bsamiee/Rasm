use core::cell::OnceCell;
use core::range::Range;
use core::{convert, iter, mem};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io;

use grib::codetables::grib2::Table4_4;
use grib::def::grib2::table::{ScanningMode, StatisticalProcessType};
use grib::def::grib2::template::param_set::{DateTime, EarthShape, EnsembleForecast, Grid, Rotation, Statistical, StatisticalProcess, TimeRange};
use grib::def::grib2::template::{Template3_0, Template3_1, Template3_10, Template3_20, Template3_30, Template3_40, Template3_41, Template4_0, Template4_1, Template4_8, Template4_11};
use grib::def::grib2::{GridDefinitionTemplate, ProductDefinitionTemplate};
use grib::projection::{self, Lcc, LccParams, Merc, MercParams, Project, Stere, StereParams};
use grib::{Grib2Read, Grib2SubmessageDecoder, GridPointIndex, LatLons, SubMessage};
use itertools::{Either, Itertools as _};
use jiff::tz::Offset;
use jiff::{SignedDuration, Span, Timestamp, civil};
use nalgebra::{Rotation2, Rotation3, Vector2, Vector3};
use ndarray::{aview1, aview2};
use ndarray_interp::InterpolateError;
use ndarray_interp::interp2d::Interp2D;
use nonempty_collections::nev;
use rasm_site::Place;
use uom::ConstZero as _;
use uom::si::acceleration::{meter_per_second_squared, standard_gravity};
use uom::si::angle::degree;
use uom::si::f64::{Acceleration, Angle, HeatFluxDensity, Length, Pressure, Ratio, ThermodynamicTemperature, Time, Velocity};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::length::{meter, millimeter};
use uom::si::pressure::pascal;
use uom::si::ratio::percent;
use uom::si::thermodynamic_temperature::kelvin;
use uom::si::time::second;
use uom::si::velocity::meter_per_second;
use validated::Validated;

use crate::{Hour, Hours, Malformed, Record, Refusal, WeatherError, averaged, bearing, heading, length};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
enum Field {
    DryBulb,
    DewPoint,
    RelativeHumidity,
    Pressure,
    Infrared,
    GlobalIrradiance,
    DirectHorizontal,
    WindDirection,
    WindSpeed,
    Eastward,
    Northward,
    TotalSkyCover,
    Visibility,
    PrecipitableWater,
    SnowDepth,
    Albedo,
    Precipitation,
    PrecipitationRate,
    Orography,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const RESOLUTION: f64 = 1.0e-6;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Sampled {
    pub surface: Option<Length>,
    pub members: BTreeMap<Option<u8>, Hours>,
}

#[derive(Clone, Copy)]
struct Product {
    field: Field,
    member: Option<u8>,
    interval: Range<Timestamp>,
    weight: f64,
}

#[derive(Clone, Copy)]
struct Cell {
    corners: [(usize, usize); 4],
    axes: [[f64; 2]; 2],
    at: (f64, f64),
    rotation: Option<Rotation2<f64>>,
}

struct SamplingGrid {
    sites: Vec<Option<Cell>>,
    indices: Vec<(usize, (usize, usize))>,
}

#[derive(Clone, Copy)]
struct Reading {
    site: usize,
    member: Option<u8>,
    field: Field,
    interval: Range<Timestamp>,
    value: Option<f64>,
    rotation: Option<Rotation2<f64>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read<R, I>(places: &[Place], files: I) -> Result<Vec<Sampled>, WeatherError>
where
    R: io::Read + io::Seek,
    I: IntoIterator<Item = R>,
{
    fn sampled<R>(cache: &OnceCell<SamplingGrid>, locations: &[(f64, f64)], message: SubMessage<'_, R>) -> Result<Vec<Reading>, Malformed>
    where R: Grib2Read {
        let product = || -> Result<Option<Product>, Malformed> {
            const METEOROLOGY: u8 = 0;
            const AVERAGE: StatisticalProcessType = StatisticalProcessType(0);
            const ACCUMULATION: StatisticalProcessType = StatisticalProcessType(1);
            const GEOPOTENTIAL: (u8, Option<u8>, Option<u8>) = (METEOROLOGY, Some(3), Some(4));
            const PARAMETERS: [(u8, u8, u8, Option<f64>, Field); 24] = {
                const GROUND: u8 = 1;
                const ATMOSPHERE: u8 = 10;
                const HEIGHT: u8 = 103;
                [
                    (0, 0, HEIGHT, Some(2.0), Field::DryBulb),
                    (0, 6, HEIGHT, Some(2.0), Field::DewPoint),
                    (1, 1, HEIGHT, Some(2.0), Field::RelativeHumidity),
                    (3, 0, GROUND, None, Field::Pressure),
                    (3, 4, GROUND, None, Field::Orography),
                    (3, 5, GROUND, None, Field::Orography),
                    (5, 3, GROUND, None, Field::Infrared),
                    (4, 7, GROUND, None, Field::GlobalIrradiance),
                    (4, 13, GROUND, None, Field::DirectHorizontal),
                    (2, 0, HEIGHT, Some(10.0), Field::WindDirection),
                    (2, 1, HEIGHT, Some(10.0), Field::WindSpeed),
                    (2, 2, HEIGHT, Some(10.0), Field::Eastward),
                    (2, 3, HEIGHT, Some(10.0), Field::Northward),
                    (6, 1, GROUND, None, Field::TotalSkyCover),
                    (6, 1, ATMOSPHERE, None, Field::TotalSkyCover),
                    (19, 0, GROUND, None, Field::Visibility),
                    (1, 3, ATMOSPHERE, None, Field::PrecipitableWater),
                    (1, 64, GROUND, None, Field::PrecipitableWater),
                    (1, 64, ATMOSPHERE, None, Field::PrecipitableWater),
                    (1, 11, GROUND, None, Field::SnowDepth),
                    (19, 1, GROUND, None, Field::Albedo),
                    (1, 7, GROUND, None, Field::PrecipitationRate),
                    (1, 8, GROUND, None, Field::Precipitation),
                    (1, 52, GROUND, None, Field::PrecipitationRate),
                ]
            };
            fn stamped(time: &DateTime, after: Span) -> Result<Timestamp, Malformed> {
                match (i16::try_from(time.year), i8::try_from(time.month), i8::try_from(time.day), i8::try_from(time.hour), i8::try_from(time.minute), i8::try_from(time.second)) {
                    (Ok(year), Ok(month), Ok(day), Ok(hour), Ok(minute), Ok(seconds)) =>
                        Ok(Offset::UTC.to_timestamp(civil::DateTime::new(year, month, day, hour, minute, seconds, 0)?.checked_add(after)?)?),
                    _ => Err(Malformed::Undated),
                }
            }
            let span = |time: &TimeRange<i32>| -> Result<Span, Malformed> {
                let length = i64::from(time.len);
                match Table4_4::try_from(time.unit.0).ok() {
                    Some(Table4_4::Second) => Some(Span::new().try_seconds(length)),
                    Some(Table4_4::Minute) => Some(Span::new().try_minutes(length)),
                    Some(Table4_4::Hour) => Some(Span::new().try_hours(length)),
                    Some(Table4_4::ThreeHours) => Some(Span::new().try_hours(length * 3)),
                    Some(Table4_4::SixHours) => Some(Span::new().try_hours(length * 6)),
                    Some(Table4_4::TwelveHours) => Some(Span::new().try_hours(length * 12)),
                    Some(Table4_4::Day) => Some(Span::new().try_days(length)),
                    Some(Table4_4::Month) => Some(Span::new().try_months(length)),
                    Some(Table4_4::Year) => Some(Span::new().try_years(length)),
                    Some(Table4_4::Decade) => Some(Span::new().try_years(length * 10)),
                    Some(Table4_4::Normal) => Some(Span::new().try_years(length * 30)),
                    Some(Table4_4::Century) => Some(Span::new().try_years(length * 100)),
                    Some(_) | None => None,
                }
                .transpose()?
                .ok_or(Malformed::Undated)
            };
            let definition = message.prod_def();
            let parameter = (message.indicator().discipline, definition.parameter_category(), definition.parameter_number());
            let surfaces = definition.fixed_surfaces().filter(|_| matches!(definition.prod_tmpl_num(), 0 | 1 | 8 | 11));
            PARAMETERS
                .into_iter()
                .find_map(|(category, number, surface_type, height, field)| {
                    (parameter == (METEOROLOGY, Some(category), Some(number))
                        && surfaces.as_ref().is_some_and(|(surface, _)| surface.surface_type == surface_type && height.is_none_or(|metres| (surface.value() - metres).abs() < RESOLUTION)))
                    .then_some(field)
                })
                .map_or(Ok(None), |field| -> Result<Option<Product>, Malformed> {
                    let member = |EnsembleForecast { perturbation_num, .. }: EnsembleForecast| Some(perturbation_num);
                    match message.section4()?.payload.template {
                        ProductDefinitionTemplate::_4_0(Template4_0 { forecast_time, .. }) => Some((forecast_time, None, None)),
                        ProductDefinitionTemplate::_4_1(Template4_1 { forecast_time, emsemble_forecast, .. }) => Some((forecast_time, None, member(emsemble_forecast))),
                        ProductDefinitionTemplate::_4_8(Template4_8 { forecast_time, time_interval, .. }) => Some((forecast_time, Some(time_interval), None)),
                        ProductDefinitionTemplate::_4_11(Template4_11 { forecast_time, emsemble_forecast, time_interval, .. }) => Some((forecast_time, Some(time_interval), member(emsemble_forecast))),
                        _ => None,
                    }
                    .map_or(Ok(None), |(forecast_time, statistical, member)| -> Result<Option<Product>, Malformed> {
                        let valid = span(&forecast_time.time).and_then(|offset| stamped(&message.section1()?.payload.ref_time, offset))?;
                        let statistic = statistical
                            .map(|Statistical { end_of_overall_time_interval, time_ranges, .. }| {
                                stamped(&end_of_overall_time_interval, Span::new())
                                    .map(|end| (end, <[StatisticalProcess; 1]>::try_from(time_ranges).ok().map(|[process]| process.statistical_process_type)))
                            })
                            .transpose()?;
                        Ok(match statistic {
                            None => Some(Product {
                                field,
                                member,
                                interval: Range { start: valid, end: valid },
                                weight: if parameter == GEOPOTENTIAL { Acceleration::new::<standard_gravity>(1.0).get::<meter_per_second_squared>().recip() } else { 1.0 },
                            }),
                            Some((end, Some(AVERAGE))) if end > valid => Some(Product { field, member, interval: Range { start: valid, end }, weight: end.duration_since(valid).as_secs_f64() }),
                            Some((end, Some(ACCUMULATION))) if end > valid => Some(Product { field, member, interval: Range { start: valid, end }, weight: 1.0 }),
                            Some((_, Some(_) | None)) => None,
                        })
                    })
                })
        };

        product()?.map_or_else(
            || Ok(Vec::new()),
            |product| {
                let grid = cache.get_or_try_init(|| -> Result<_, Malformed> {
                    const GRID_RELATIVE: u8 = 0b0000_1000;
                    let rotated = |grid: &Grid, rotation: &Rotation| -> Result<(Rotation3<f64>, bool), Malformed> {
                        let unit = match (grid.initial_production_domain_basic_angle, grid.basic_angle_subdivisions) {
                            (0, _) => Some(RESOLUTION),
                            (_, 0 | u32::MAX) => None,
                            (basic, subdivisions) => Some(f64::from(basic) / f64::from(subdivisions)),
                        }
                        .ok_or(Malformed::Grid)?;
                        let latitude = f64::from(rotation.south_pole_lat).mul_add(unit, 90.0).to_radians();
                        let longitude = (f64::from(rotation.south_pole_lon) * unit).to_radians();
                        let around_pole = |angle| Rotation3::from_axis_angle(&Vector3::z_axis(), angle);
                        let basis = around_pole(longitude) * Rotation3::from_axis_angle(&Vector3::y_axis(), -latitude) * around_pole(-f64::from(rotation.rot_angle).to_radians());
                        Ok((basis, grid.resolution_and_component_flags.0 & GRID_RELATIVE != 0))
                    };
                    let section = message.section3()?;
                    let sites = match &section.payload.template {
                        GridDefinitionTemplate::_3_0(Template3_0 { lat_lon, .. }) => geographic(lat_lon, None, locations),
                        GridDefinitionTemplate::_3_40(Template3_40 { gaussian, .. }) => geographic(gaussian, None, locations),
                        GridDefinitionTemplate::_3_1(Template3_1 { lat_lon, rotation, .. }) => geographic(lat_lon, Some(rotated(&lat_lon.grid, rotation)?), locations),
                        GridDefinitionTemplate::_3_41(Template3_41 { gaussian, rotation, .. }) => geographic(gaussian, Some(rotated(&gaussian.grid, rotation)?), locations),
                        GridDefinitionTemplate::_3_10(Template3_10 { resolution_and_component_flags, .. })
                        | GridDefinitionTemplate::_3_20(Template3_20 { resolution_and_component_flags, .. })
                        | GridDefinitionTemplate::_3_30(Template3_30 { resolution_and_component_flags, .. }) =>
                            try bikeshed Result<Vec<Option<Cell>>, Malformed> {
                                const ANGLE: f64 = 1.0e-6;
                                const SPACING: f64 = 1.0e-3;
                                let (ni, nj) = message.grid_shape()?;
                                (ni >= 2 && nj >= 2).ok_or(Malformed::Grid)?;
                                let ellipsoid = |shape: &EarthShape| shape.radii().map(|(major, minor)| projection::Ellipsoid::from_a_and_b(major, minor)).ok_or(Malformed::Grid);
                                let spacing = |scanning: &ScanningMode, dx: u32, dy: u32| {
                                    [(dx, scanning.scans_positively_for_i()), (dy, scanning.scans_positively_for_j())]
                                        .map(|(step, positive)| f64::from(step) * SPACING * if positive { 1.0 } else { -1.0 })
                                };
                                let radians = |longitude: f64, latitude: f64| (longitude.to_radians(), latitude.to_radians());
                                let chosen: Option<(Box<dyn Project>, (f64, f64), [f64; 2])> = match &section.payload.template {
                                    GridDefinitionTemplate::_3_30(Template3_30 { earth_shape, first_point_lat, first_point_lon, lad, lov, dx, dy, scanning_mode, latin1, latin2, .. }) => Some((
                                        Box::new(
                                            Lcc::new(&LccParams {
                                                ellipsoid: ellipsoid(earth_shape)?,
                                                lat_0: f64::from(*lad) * ANGLE,
                                                lon_0: f64::from(*lov) * ANGLE,
                                                lat_1: f64::from(*latin1) * ANGLE,
                                                lat_2: f64::from(*latin2) * ANGLE,
                                            })
                                            .map_err(Malformed::Projection)?,
                                        ),
                                        radians(f64::from(*first_point_lon) * ANGLE, f64::from(*first_point_lat) * ANGLE),
                                        spacing(scanning_mode, *dx, *dy),
                                    )),
                                    GridDefinitionTemplate::_3_20(Template3_20 { earth_shape, first_point_lat, first_point_lon, lad, lov, dx, dy, projection_centre, scanning_mode, .. })
                                        if !projection_centre.is_bipolar() =>
                                        Some((
                                            Box::new(
                                                Stere::new(&StereParams {
                                                    ellipsoid: ellipsoid(earth_shape)?,
                                                    lat_ts: f64::from(*lad) * ANGLE,
                                                    lat_0: if projection_centre.contains_north_pole_on_projection_plane() { 90.0 } else { -90.0 },
                                                    lon_0: f64::from(*lov) * ANGLE,
                                                    k_0: 1.0,
                                                })
                                                .map_err(Malformed::Projection)?,
                                            ),
                                            radians(f64::from(*first_point_lon) * ANGLE, f64::from(*first_point_lat) * ANGLE),
                                            spacing(scanning_mode, *dx, *dy),
                                        )),
                                    GridDefinitionTemplate::_3_10(Template3_10 {
                                        earth_shape,
                                        first_point_lat,
                                        first_point_lon,
                                        lad,
                                        last_point_lat,
                                        last_point_lon,
                                        scanning_mode,
                                        orientation: 0,
                                        ..
                                    }) => {
                                        let full = Angle::FULL_TURN.get::<degree>();
                                        let [west, east] = [first_point_lon, last_point_lon].map(|&longitude| f64::from(longitude) * ANGLE);
                                        let (west, east) = match (scanning_mode.scans_positively_for_i(), east - west) {
                                            (true, gap) if gap < 0.0 => (west, east + full),
                                            (false, gap) if gap > 0.0 => (west + full, east),
                                            (true | false, _) => (west, east),
                                        };
                                        let projection = Merc::new(&MercParams { ellipsoid: ellipsoid(earth_shape)?, lat_ts: f64::from(*lad) * ANGLE, lon_0: west.midpoint(east) })
                                            .map_err(Malformed::Projection)?;
                                        let [start, end] = [(west, *first_point_lat), (east, *last_point_lat)]
                                            .try_map(|(longitude, latitude)| projection.project(&radians(longitude, f64::from(latitude) * ANGLE), false).map_err(Malformed::Projection))?;
                                        let increments = [(end.0 - start.0, ni), (end.1 - start.1, nj)].map(|(span, count)| span / (count - 1) as f64);
                                        Some((Box::new(projection), radians(west, f64::from(*first_point_lat) * ANGLE), increments))
                                    }
                                    _ => None,
                                };
                                let (projection, first, [dx, dy]) = chosen.ok_or(Malformed::Grid)?;
                                let forward = |point: (f64, f64)| projection.project(&point, false).map_err(Malformed::Projection);
                                let origin = forward(first)?;
                                let cell = |at: f64, count: usize| {
                                    (0.0..=(count - 1) as f64).contains(&at).then(|| {
                                        let lower = at.floor().to_int_saturating::<usize>().min(count - 2);
                                        (lower, at - lower as f64)
                                    })
                                };
                                locations
                                    .iter()
                                    .map(|&(latitude, longitude)| -> Result<_, Malformed> {
                                        let site = radians(longitude, latitude);
                                        let (x, y) = forward(site)?;
                                        let rotation = (resolution_and_component_flags.0 & GRID_RELATIVE != 0)
                                            .then(|| {
                                                let [(south_x, south_y), (north_x, north_y)] = [0.0, 1.0_f64.to_radians()].try_map(|meridian_latitude| forward((site.0, meridian_latitude)))?;
                                                Ok::<_, Malformed>(Rotation2::rotation_between(&Vector2::new(north_x - south_x, north_y - south_y), &Vector2::y()))
                                            })
                                            .transpose()?;
                                        Ok(cell((y - origin.1) / dy, nj).zip(cell((x - origin.0) / dx, ni)).map(|((south, row_at), (west, column_at))| {
                                            let (upper, right) = (south + 1, west + 1);
                                            Cell { corners: [(south, west), (south, right), (upper, west), (upper, right)], axes: [[0.0, 1.0], [0.0, 1.0]], at: (row_at, column_at), rotation }
                                        }))
                                    })
                                    .collect::<Result<Vec<_>, _>>()?
                            },
                        _ => Err(Malformed::Grid),
                    }?;
                    let wanted = sites.iter().flatten().flat_map(|cell| cell.corners).collect::<HashSet<_>>();
                    let indices = message.ij()?.enumerate().filter_map(|(index, (column, row))| wanted.contains(&(row, column)).then_some((index, (row, column)))).collect_vec();
                    Ok(SamplingGrid { sites, indices })
                })?;
                let values = {
                    let decoder = Grib2SubmessageDecoder::from(message)?;
                    grid.indices
                        .iter()
                        .scan((decoder.dispatch()?, 0), |(samples, next), &(index, corner)| {
                            let value = samples.nth(index - *next);
                            *next = index + 1;
                            Some(value.map(|value| (corner, f64::from(value))))
                        })
                        .flatten()
                        .collect::<HashMap<_, _>>()
                };
                grid.sites
                    .iter()
                    .enumerate()
                    .map(|(site, cell)| {
                        let Cell { corners, axes: [row_axis, column_axis], at: (row_at, column_at), rotation } = cell.ok_or(Malformed::Outside)?;
                        let [south_west, south_east, north_west, north_east] = corners.try_map(|corner| values.get(&corner).copied().ok_or(Malformed::Grid))?;
                        let lattice = [[south_west, south_east], [north_west, north_east]];
                        let interpolated = |samples: &[[f64; 2]; 2]| -> Result<f64, Malformed> {
                            Interp2D::builder(aview2(samples))
                                .x(aview1(&row_axis))
                                .y(aview1(&column_axis))
                                .build()
                                .map_err(Malformed::Lattice)?
                                .interp_scalar(row_at, column_at)
                                .map_err(|InterpolateError::OutOfBounds(_)| Malformed::Outside)
                        };
                        let value = match product.field {
                            Field::WindDirection => {
                                let lattice = lattice.map(|row| row.map(|degrees| heading(Angle::new::<degree>(degrees))));
                                let [east, north] = [|toward: Vector2<f64>| toward.x, |toward: Vector2<f64>| toward.y].map(|component| interpolated(&lattice.map(|row| row.map(component))));
                                bearing(Vector2::new(east?, north?)).get::<degree>()
                            }
                            Field::DryBulb
                            | Field::DewPoint
                            | Field::RelativeHumidity
                            | Field::Pressure
                            | Field::Infrared
                            | Field::GlobalIrradiance
                            | Field::DirectHorizontal
                            | Field::WindSpeed
                            | Field::Eastward
                            | Field::Northward
                            | Field::TotalSkyCover
                            | Field::Visibility
                            | Field::PrecipitableWater
                            | Field::SnowDepth
                            | Field::Albedo
                            | Field::Precipitation
                            | Field::PrecipitationRate
                            | Field::Orography => interpolated(&lattice)?,
                        };
                        Ok(Reading { site, member: product.member, field: product.field, interval: product.interval, value: value.is_finite().then_some(value * product.weight), rotation })
                    })
                    .collect()
            },
        )
    }

    fn series(place: &Place, instants: &[Reading], steps: &HashMap<Field, Vec<Reading>>) -> Result<Hours, WeatherError> {
        let ends = iter::chain(instants, steps.values().flatten()).map(|reading| reading.interval.end).sorted_unstable().dedup().collect_vec();
        let rotation = iter::chain(instants, steps.values().flatten()).find(|reading| reading.field == Field::Eastward).and_then(|reading| reading.rotation);
        let at = instants.iter().into_group_map_by(|reading| reading.interval.end);
        let lead = match *ends {
            [] => None,
            [first, ..] => {
                let back = ends.get(1).map(|&next| first.checked_sub(next.duration_since(first))).transpose()?;
                Some(steps.values().flatten().map(|step| step.interval.start).filter(|&start| start < first).min().or(back).ok_or_else(|| nev![Refusal::Instant(first)])?)
            }
        };
        let hour = |interval: Range<Timestamp>| {
            let elapsed = length(interval);
            let mean = |field: Field| steps.get(&field).and_then(|run| averaged(run, interval, |step| step.interval, SignedDuration::ZERO, |step| step.value.map(|value| (value, 1.0))));
            let value = |field: Field| mean(field).or_else(|| at.get(&interval.end).and_then(|readings| readings.iter().find(|reading| reading.field == field)).and_then(|reading| reading.value));
            let [dry_bulb, dew_point] = [Field::DryBulb, Field::DewPoint].map(|field| value(field).map(ThermodynamicTemperature::new::<kelvin>));
            let [infrared, global_irradiance, beam] =
                [Field::Infrared, Field::GlobalIrradiance, Field::DirectHorizontal].map(|field| value(field).map(|flux| HeatFluxDensity::new::<watt_per_square_meter>(flux.max(0.0))));
            let wind = value(Field::Eastward).zip(value(Field::Northward)).map(|(eastward, northward)| -(rotation.unwrap_or_else(Rotation2::identity) * Vector2::new(eastward, northward)));
            let precipitation = mean(Field::Precipitation).or_else(|| value(Field::PrecipitationRate)).map(|rate| Length::new::<millimeter>((rate * elapsed.as_secs_f64()).max(0.0)));
            Hour {
                interval,
                dry_bulb,
                dew_point,
                relative_humidity: value(Field::RelativeHumidity).map(|humidity| Ratio::new::<percent>(humidity).min(Ratio::new::<percent>(100.0))),
                pressure: value(Field::Pressure).map(Pressure::new::<pascal>),
                infrared,
                global_irradiance,
                diffuse_irradiance: global_irradiance.zip(beam).map(|(global, beam)| (global - beam).max(HeatFluxDensity::ZERO)),
                wind_direction: value(Field::WindDirection).map(Angle::new::<degree>).or_else(|| wind.map(bearing)),
                wind_speed: value(Field::WindSpeed).or_else(|| wind.as_ref().map(Vector2::norm)).map(Velocity::new::<meter_per_second>),
                total_sky_cover: value(Field::TotalSkyCover).map(Ratio::new::<percent>),
                visibility: value(Field::Visibility).map(Length::new::<meter>),
                precipitable_water: value(Field::PrecipitableWater).map(|depth| Length::new::<millimeter>(depth.max(0.0))),
                snow_depth: value(Field::SnowDepth).map(|depth| Length::new::<meter>(depth.max(0.0))),
                albedo: value(Field::Albedo).map(Ratio::new::<percent>),
                precipitation,
                precipitation_period: precipitation.map(|_| Time::new::<second>(elapsed.as_secs_f64())),
                ..
            }
        };
        let records = iter::chain(lead, ends.iter().copied()).array_windows::<2>().map(|[start, end]| hour(Range { start, end })).collect_vec();
        Hours::try_new(place.clone(), records)
    }

    let locations = &places.iter().map(|place| (place.position.latitude().get::<degree>(), place.position.longitude().get::<degree>())).collect_vec();
    let parsed = files.into_iter().map(grib::from_reader).collect::<Result<Vec<_>, _>>()?;
    let readings = parsed
        .iter()
        .enumerate()
        .flat_map(|(file, grib)| grib.submessages().enumerate().map(move |(message, (_, submessage))| (Record::Message { file, message }, submessage)))
        .scan((None, OnceCell::new()), |(previous, cache), (record, message)| {
            let section = message.3.body.body.as_ref();
            drop((mem::replace(previous, section) != section).then(|| cache.take()));
            Some(sampled(cache, locations, message).map_err(|malformed| (record, malformed)))
        })
        .collect::<Validated<Vec<_>, _>>()
        .ok()?
        .into_iter()
        .flatten()
        .collect_vec();
    let orography = readings.iter().filter(|reading| reading.field == Field::Orography).map(|reading| (reading.site, reading.value)).into_grouping_map().reduce(|kept, _, next| kept.or(next));
    let (instants, totals): (Vec<_>, Vec<_>) = readings.into_iter().filter(|reading| reading.field != Field::Orography).partition(|reading| reading.interval.is_empty());
    let steps = totals
        .into_iter()
        .sorted_by_key(|reading| (reading.site, reading.member, reading.field, reading.interval.start, reading.interval.end))
        .collect_vec()
        .chunk_by(|earlier, later| (earlier.site, earlier.member, earlier.field, earlier.interval.start) == (later.site, later.member, later.field, later.interval.start))
        .flat_map(|accumulation| {
            let first = accumulation[0];
            let origin = Reading { interval: Range { start: first.interval.start, end: first.interval.start }, value: Some(0.0), ..first };
            iter::once(origin).chain(accumulation.iter().copied()).dedup_by(|earlier, later| earlier.interval.end == later.interval.end).array_windows::<2>().map(|[previous, reading]| {
                let interval = Range { start: previous.interval.end, ..reading.interval };
                Reading { interval, value: previous.value.zip(reading.value).map(|(before, after)| (after - before) / length(interval).as_secs_f64()), ..reading }
            })
        })
        .into_group_map_by(|step| (step.site, step.member, step.field))
        .into_iter()
        .map(|((site, member, field), run)| {
            (
                (site, member),
                Either::Right((field, run.into_iter().sorted_by_key(|step| (step.interval.start, step.interval.end)).dedup_by(|kept, next| next.interval.start < kept.interval.end).collect_vec())),
            )
        });
    let members = instants
        .into_iter()
        .map(|reading| ((reading.site, reading.member), Either::Left(reading)))
        .chain(steps)
        .into_group_map()
        .into_iter()
        .map(|(key, entries)| (key, entries.into_iter().partition_map::<Vec<_>, HashMap<_, _>, _, _, _>(convert::identity)))
        .collect_vec();
    places
        .iter()
        .enumerate()
        .map(|(site, place)| {
            let members = members
                .iter()
                .filter(|&&((owner, _), _)| owner == site)
                .map(|((_, member), (stamps, intervals))| series(place, stamps, intervals).map(|hours| (*member, hours)))
                .collect::<Result<BTreeMap<_, _>, _>>()?;
            Ok(Sampled { surface: orography.get(&site).copied().flatten().map(Length::new::<meter>), members })
        })
        .collect()
}

fn geographic<G>(grid: &G, basis: Option<(Rotation3<f64>, bool)>, locations: &[(f64, f64)]) -> Result<Vec<Option<Cell>>, Malformed>
where G: GridPointIndex + LatLons {
    let full = Angle::FULL_TURN.get::<degree>();
    let (ni, nj) = grid.grid_shape();
    (ni >= 2 && nj >= 2).ok_or(Malformed::Grid)?;
    let sign: f64 = if grid.scanning_mode().scans_positively_for_i() { 1.0 } else { -1.0 };
    let (mut latitudes, mut meridians): (Vec<_>, Vec<_>) = Validated::from(grid.ij())
        .map2(Validated::from(grid.latlons()), Iterator::zip)
        .ok()
        .map_err(Malformed::Decode)?
        .flat_map(|((column, row), (latitude, longitude))| iter::chain((column == 0).then_some(Either::Left((row, latitude))), (row == 0).then_some(Either::Right((column, longitude)))))
        .partition_map(convert::identity);
    let &(_, origin) = meridians.iter().find(|&&(column, _)| column == 0).ok_or(Malformed::Grid)?;
    latitudes.sort_by(|south, north| south.1.total_cmp(&north.1));
    meridians.iter_mut().for_each(|(_, longitude)| *longitude = sign.mul_add((sign * (*longitude - origin)).rem_euclid(full), origin));
    meridians.sort_by(|west, east| west.1.total_cmp(&east.1));
    meridians.dedup_by(|east, west| east.1 - west.1 < RESOLUTION);
    let closing = meridians.first().zip(meridians.get(1)).zip(meridians.last()).and_then(|((&(column, first), &(_, next)), &(_, last))| {
        let step = next - first;
        ((first + full - last - step).abs() < step / 2.0).then_some((column, first + full))
    });
    meridians.extend(closing);
    let bracket =
        |axis: &[(usize, f64)], at: f64| axis.get(axis.partition_point(|&(_, node)| node < at).saturating_sub(1).min(axis.len().saturating_sub(2))..).and_then(<[_]>::first_chunk::<2>).copied();
    locations
        .iter()
        .map(|&(latitude, longitude)| {
            let (latitude, longitude, rotation) = basis.map_or((latitude, longitude, None), |(basis, relative)| {
                let [(sin_latitude, cos_latitude), (sin_longitude, cos_longitude)] = [latitude, longitude].map(|angle| angle.to_radians().sin_cos());
                let radial = Vector3::new(cos_latitude * cos_longitude, cos_latitude * sin_longitude, sin_latitude);
                let native = basis.inverse_transform_vector(&radial);
                let native_latitude = native.z.atan2(native.x.hypot(native.y));
                let native_longitude = native.y.atan2(native.x);
                let rotation = relative.then(|| {
                    let (sine, cosine) = native_longitude.sin_cos();
                    let grid_east = basis * Vector3::new(-sine, cosine, 0.0);
                    let true_east = Vector3::new(-sin_longitude, cos_longitude, 0.0);
                    let true_north = Vector3::new(-sin_latitude * cos_longitude, -sin_latitude * sin_longitude, cos_latitude);
                    Rotation2::new(grid_east.dot(&true_north).atan2(grid_east.dot(&true_east)))
                });
                (native_latitude.to_degrees(), native_longitude.to_degrees(), rotation)
            });
            let longitude = meridians.first().map_or(longitude, |&(_, first)| first + (longitude - first).rem_euclid(full));
            let ([south, north], [west, east]) = bracket(&latitudes, latitude).zip(bracket(&meridians, longitude)).ok_or(Malformed::Grid)?;
            Ok(Some(Cell { corners: [(south.0, west.0), (south.0, east.0), (north.0, west.0), (north.0, east.0)], axes: [[south.1, north.1], [west.1, east.1]], at: (latitude, longitude), rotation }))
        })
        .collect()
}
