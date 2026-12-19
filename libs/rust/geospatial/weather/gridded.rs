use core::iter;
use core::range::Range;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io;

use grib::codetables::grib2::Table4_4;
use grib::def::grib2::table::StatisticalProcessType;
use grib::def::grib2::template::param_set::{DateTime, EnsembleForecast, Statistical, StatisticalProcess, TimeRange};
use grib::def::grib2::template::{Template3_0, Template3_1, Template3_10, Template3_20, Template3_30, Template3_40, Template3_41, Template4_0, Template4_1, Template4_8, Template4_11};
use grib::def::grib2::{GridDefinitionTemplate, ProductDefinitionTemplate};
use grib::{Grib2Read, Grib2SubmessageDecoder, GridDefinition, SubMessage};
use itertools::Itertools as _;
use jiff::tz::Offset;
use jiff::{SignedDuration, Span, Timestamp, civil};
use nalgebra::{Rotation2, Vector2};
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

use self::grids::{geographic, projected, rotated};
use crate::series::{averaged, length};
use crate::{Hour, Hours, Malformed, Record, Refusal, WeatherError, bearing, heading};

mod grids;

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
struct Cell<C> {
    corners: [C; 4],
    weights: [f64; 4],
    rotation: Option<Rotation2<f64>>,
}

impl<C> Cell<C> {
    fn new(corners: [C; 4], [row, column]: [f64; 2], rotation: Option<Rotation2<f64>>) -> Self {
        Self { corners, weights: [(1.0 - row) * (1.0 - column), (1.0 - row) * column, row * (1.0 - column), row * column], rotation }
    }

    fn sample(&self, values: &[f64], field: Field) -> Vector2<f64>
    where C: Copy + Into<usize> {
        let samples = iter::zip(self.corners, self.weights).filter(|&(_, weight)| weight > 0.0).map(|(corner, weight)| (values[corner.into()], weight));
        let scalar = || {
            let mut active = samples.clone();
            let origin = active.next().map_or(0.0, |(value, _)| value);
            active.fold(origin, |sum, (value, weight)| (value - origin).mul_add(weight, sum))
        };
        match field {
            Field::WindDirection => samples.map(|(degrees, weight)| heading(Angle::new::<degree>(degrees)) * weight).sum(),
            Field::Eastward | Field::Northward => {
                let axis = Vector2::ith(usize::from(field == Field::Northward), 1.0);
                self.rotation.map_or(axis, |rotation| rotation * axis) * scalar()
            }
            Field::DryBulb
            | Field::DewPoint
            | Field::RelativeHumidity
            | Field::Pressure
            | Field::Infrared
            | Field::GlobalIrradiance
            | Field::DirectHorizontal
            | Field::WindSpeed
            | Field::TotalSkyCover
            | Field::Visibility
            | Field::PrecipitableWater
            | Field::SnowDepth
            | Field::Albedo
            | Field::Precipitation
            | Field::PrecipitationRate
            | Field::Orography => Vector2::new(scalar(), 0.0),
        }
    }
}

struct SamplingGrid {
    sites: Vec<Option<Cell<usize>>>,
    indices: Vec<usize>,
}

#[derive(Clone, Copy)]
struct Reading {
    site: usize,
    member: Option<u8>,
    field: Field,
    interval: Range<Timestamp>,
    value: Option<Vector2<f64>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read<R, I>(places: &[Place], files: I) -> Result<Vec<Sampled>, WeatherError>
where
    R: io::Read + io::Seek,
    I: IntoIterator<Item = R>,
{
    fn indexed<R>(message: &SubMessage<'_, R>, locations: &[(f64, f64)]) -> Result<SamplingGrid, Malformed>
    where R: Grib2Read {
        const GRID_RELATIVE: u8 = 0b0000_1000;
        let section = message.section3()?;
        let sites = match &section.payload.template {
            GridDefinitionTemplate::_3_0(Template3_0 { lat_lon, .. }) => geographic(lat_lon, None, locations),
            GridDefinitionTemplate::_3_40(Template3_40 { gaussian, .. }) => geographic(gaussian, None, locations),
            GridDefinitionTemplate::_3_1(Template3_1 { lat_lon, rotation, .. }) => geographic(lat_lon, Some(rotated(&lat_lon.grid, rotation)?), locations),
            GridDefinitionTemplate::_3_41(Template3_41 { gaussian, rotation, .. }) => geographic(gaussian, Some(rotated(&gaussian.grid, rotation)?), locations),
            GridDefinitionTemplate::_3_10(Template3_10 { resolution_and_component_flags, .. })
            | GridDefinitionTemplate::_3_20(Template3_20 { resolution_and_component_flags, .. })
            | GridDefinitionTemplate::_3_30(Template3_30 { resolution_and_component_flags, .. }) =>
                projected(message.grid_shape()?, &section.payload.template, resolution_and_component_flags.0 & GRID_RELATIVE != 0, locations),
            _ => Err(Malformed::Grid),
        }?;
        let wanted = sites.iter().flatten().flat_map(|cell| cell.corners).collect::<HashSet<_>>();
        let (indices, corners): (Vec<_>, HashMap<_, _>) = message
            .ij()?
            .enumerate()
            .filter_map(|(index, (column, row))| wanted.contains(&(row, column)).then_some((index, (row, column))))
            .take(wanted.len())
            .enumerate()
            .map(|(slot, (index, corner))| (index, (corner, slot)))
            .unzip();
        let slot = |corner| corners.get(&corner).copied().ok_or(Malformed::Grid);
        let indexed_cells = |cell: Cell<(usize, usize)>| -> Result<_, Malformed> { Ok(Cell { corners: cell.corners.try_map(slot)?, ..cell }) };
        let sites = sites.into_iter().map(|site| site.map(indexed_cells).transpose()).collect::<Result<_, _>>()?;
        Ok(SamplingGrid { sites, indices })
    }

    fn sampled<R>(cache: &mut Option<(GridDefinition, SamplingGrid)>, locations: &[(f64, f64)], message: SubMessage<'_, R>) -> Result<Vec<Reading>, Malformed>
    where R: Grib2Read {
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
        let perturbation = |EnsembleForecast { perturbation_num, .. }: EnsembleForecast| Some(perturbation_num);
        let product = message.prod_def();
        let parameter = (message.indicator().discipline, product.parameter_category(), product.parameter_number());
        let surfaces = product.fixed_surfaces().filter(|_| matches!(product.prod_tmpl_num(), 0 | 1 | 8 | 11));
        let supported = PARAMETERS.into_iter().find_map(|(category, number, surface_type, height, field)| {
            (parameter == (METEOROLOGY, Some(category), Some(number))
                && surfaces.as_ref().is_some_and(|(surface, _)| surface.surface_type == surface_type && height.is_none_or(|metres| (surface.value() - metres).abs() < RESOLUTION)))
            .then_some(field)
        });
        let timing = supported.map(|_| message.section4()).transpose()?.and_then(|section| match section.payload.template {
            ProductDefinitionTemplate::_4_0(Template4_0 { forecast_time, .. }) => Some((forecast_time, None, None)),
            ProductDefinitionTemplate::_4_1(Template4_1 { forecast_time, emsemble_forecast, .. }) => Some((forecast_time, None, perturbation(emsemble_forecast))),
            ProductDefinitionTemplate::_4_8(Template4_8 { forecast_time, time_interval, .. }) => Some((forecast_time, Some(time_interval), None)),
            ProductDefinitionTemplate::_4_11(Template4_11 { forecast_time, emsemble_forecast, time_interval, .. }) => Some((forecast_time, Some(time_interval), perturbation(emsemble_forecast))),
            _ => None,
        });
        let over = |field: Field, start: Timestamp, statistical: Option<Statistical>| -> Result<_, Malformed> {
            let scale = match parameter {
                GEOPOTENTIAL => Acceleration::new::<standard_gravity>(1.0).get::<meter_per_second_squared>().recip(),
                _ => 1.0,
            };
            statistical.map_or(Ok(Some((start, scale))), |Statistical { end_of_overall_time_interval, time_ranges, .. }| {
                let end = stamped(&end_of_overall_time_interval, Span::new())?;
                Ok(match &time_ranges {
                    [StatisticalProcess { statistical_process_type: AVERAGE, .. }] if end > start && field == Field::Orography => Some((end, scale)),
                    [StatisticalProcess { statistical_process_type: AVERAGE, .. }] if end > start => Some((end, scale * end.duration_since(start).as_secs_f64())),
                    [StatisticalProcess { statistical_process_type: ACCUMULATION, .. }] if end > start && field != Field::Orography && field != Field::WindDirection => Some((end, scale)),
                    _ => None,
                })
            })
        };
        let resolved = supported
            .zip(timing)
            .map(|(field, (forecast_time, statistical, member))| -> Result<_, Malformed> {
                let start = span(&forecast_time.time).and_then(|offset| stamped(&message.section1()?.payload.ref_time, offset))?;
                Ok(over(field, start, statistical)?.map(|(end, scale)| (field, member, Range { start, end }, scale)))
            })
            .transpose()?
            .flatten();
        resolved.map_or_else(
            || Ok(Vec::new()),
            |(field, member, interval, scale)| {
                let definition = message.grid_def();
                let grid = match cache {
                    Some((previous, grid)) if previous == definition => grid,
                    unmatched => &mut unmatched.insert((definition.clone(), indexed(&message, locations)?)).1,
                };
                let decoder = Grib2SubmessageDecoder::from(message)?;
                let values = grid
                    .indices
                    .iter()
                    .scan((decoder.dispatch()?, 0), |(samples, next), &index| {
                        let value = samples.nth(index - *next);
                        *next = index + 1;
                        Some(value.map(f64::from))
                    })
                    .collect::<Option<Vec<_>>>()
                    .ok_or(Malformed::Grid)?;
                grid.sites
                    .iter()
                    .enumerate()
                    .map(|(site, cell)| {
                        let cell = cell.ok_or(Malformed::Outside)?;
                        let value = scale * cell.sample(&values, field);
                        Ok(Reading { site, member, field, interval, value: value.iter().all(|component| component.is_finite()).then_some(value) })
                    })
                    .collect()
            },
        )
    }

    fn series(place: &Place, readings: Vec<Reading>) -> Result<Hours, WeatherError> {
        let rates = |mut totals: Vec<Reading>| {
            totals.sort_by_key(|reading| (reading.interval.start, reading.interval.end));
            let incremental = |[previous, reading]: [Reading; 2]| {
                let interval = Range { start: previous.interval.end, ..reading.interval };
                let value = previous.value.zip(reading.value).map(|(before, after)| (after - before) / length(interval).as_secs_f64());
                Reading { interval, value, ..reading }
            };
            totals
                .chunk_by(|earlier, later| earlier.interval.start == later.interval.start)
                .flat_map(|run| {
                    let first = run[0];
                    let origin = Reading { interval: Range { start: first.interval.start, end: first.interval.start }, value: Some(Vector2::zeros()), ..first };
                    iter::chain([origin], run.iter().copied()).dedup_by(|earlier, later| earlier.interval.end == later.interval.end).array_windows::<2>().map(incremental)
                })
                .sorted_by_key(|step| (step.interval.start, step.interval.end))
                .dedup_by(|kept, next| next.interval.start < kept.interval.end)
                .collect_vec()
        };
        let (instants, totals): (Vec<_>, Vec<_>) = readings.into_iter().partition(|reading| reading.interval.is_empty());
        let steps = totals.into_iter().into_group_map_by(|reading| reading.field).into_iter().map(|(field, totals)| (field, rates(totals))).collect::<HashMap<_, _>>();
        let ends = iter::chain(&instants, steps.values().flatten()).map(|reading| reading.interval.end).sorted_unstable().dedup().collect_vec();
        let at = instants.iter().rev().map(|reading| ((reading.interval.end, reading.field), reading.value)).collect::<HashMap<_, _>>();
        let coordinate = |axis: usize| move |value: Vector2<f64>| value[axis];
        let instantaneous = |end, field, axis| at.get(&(end, field)).copied().flatten().map(coordinate(axis));
        let lead = match *ends {
            [] => None,
            [first, ..] => Some(match steps.values().flatten().map(|step| step.interval.start).filter(|&start| start < first).min() {
                Some(start) => start,
                None => first.checked_sub(ends.get(1).ok_or_else(|| nev![Refusal::Instant(first)])?.duration_since(first))?,
            }),
        };
        let hour = |interval: Range<Timestamp>| {
            let elapsed = length(interval);
            let mean = |field: Field, axis| averaged(steps.get(&field).map_or_default(Vec::as_slice), interval, |step| step.interval, SignedDuration::ZERO, |step| step.value.map(coordinate(axis)));
            let reading = |field, axis| mean(field, axis).or_else(|| instantaneous(interval.end, field, axis));
            let value = |field| reading(field, 0);
            let [dry_bulb, dew_point] = [Field::DryBulb, Field::DewPoint].map(|field| value(field).map(ThermodynamicTemperature::new::<kelvin>));
            let [infrared, global_irradiance, beam] =
                [Field::Infrared, Field::GlobalIrradiance, Field::DirectHorizontal].map(|field| value(field).map(|flux| HeatFluxDensity::new::<watt_per_square_meter>(flux.max(0.0))));
            let component = |field| reading(field, 0).zip(reading(field, 1)).map(|(east, north)| Vector2::new(east, north));
            let wind = component(Field::Eastward).zip(component(Field::Northward)).map(|(eastward, northward)| -(eastward + northward));
            let precipitation = mean(Field::Precipitation, 0).or_else(|| value(Field::PrecipitationRate)).map(|rate| Length::new::<millimeter>((rate * elapsed.as_secs_f64()).max(0.0)));
            Hour {
                interval,
                dry_bulb,
                dew_point,
                relative_humidity: value(Field::RelativeHumidity).map(|humidity| Ratio::new::<percent>(humidity).min(Ratio::new::<percent>(100.0))),
                pressure: value(Field::Pressure).map(Pressure::new::<pascal>),
                infrared,
                global_irradiance,
                diffuse_irradiance: global_irradiance.zip(beam).map(|(global, beam)| (global - beam).max(HeatFluxDensity::ZERO)),
                wind_direction: component(Field::WindDirection).filter(|toward| toward.norm() > f64::EPSILON).or(wind).map(bearing),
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
    let mut cache = None;
    let mut readings = Vec::new();
    let mut malformed = Vec::new();
    files.into_iter().enumerate().try_for_each(|(file, input)| -> Result<(), WeatherError> {
        let grid = grib::from_reader(input)?;
        grid.submessages().enumerate().map(|(message, (_, submessage))| (Record::Message { file, message }, sampled(&mut cache, locations, submessage))).for_each(|(record, sampled)| match sampled {
            Ok(sampled) => readings.extend(sampled),
            Err(source) => malformed.push((record, source)),
        });
        Ok(())
    })?;
    nonempty_collections::NEVec::try_from_vec(malformed).map_or(Ok(()), |records| Err(WeatherError::from(records)))?;
    let mut readings = readings.into_iter().into_group_map_by(|reading| reading.site);
    places
        .iter()
        .enumerate()
        .map(|(site, place)| {
            let readings = readings.remove(&site).unwrap_or_default();
            let surface = readings.iter().filter(|reading| reading.field == Field::Orography).find_map(|reading| reading.value).map(|value| Length::new::<meter>(value.x));
            let members = readings
                .into_iter()
                .filter(|reading| reading.field != Field::Orography)
                .into_group_map_by(|reading| reading.member)
                .into_iter()
                .map(|(member, readings)| series(place, readings).map(|hours| (member, hours)))
                .collect::<Result<_, _>>()?;
            Ok(Sampled { surface, members })
        })
        .collect()
}
